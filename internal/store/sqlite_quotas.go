package store

import (
	"database/sql"
	"encoding/json"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func (s *SQLiteStore) initQuotaSchema() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS agent_quotas (
  machine_id    TEXT NOT NULL,
  agent         TEXT NOT NULL,
  account_key   TEXT NOT NULL,
  machine_name  TEXT NOT NULL DEFAULT '',
  account_label TEXT NOT NULL DEFAULT '',
  plan_tier     TEXT NOT NULL DEFAULT '',
  source        TEXT NOT NULL DEFAULT '',
  status        TEXT NOT NULL DEFAULT 'ok',
  error_reason  TEXT NOT NULL DEFAULT '',
  buckets_json  TEXT NOT NULL DEFAULT '[]',
  captured_at   TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  PRIMARY KEY (machine_id, agent, account_key)
);
CREATE INDEX IF NOT EXISTS idx_agent_quotas_agent ON agent_quotas(agent);
CREATE TABLE IF NOT EXISTS machine_quota_diagnostics (
  machine_id       TEXT PRIMARY KEY,
  diagnostics_json TEXT NOT NULL DEFAULT '[]',
  updated_at       TEXT NOT NULL
);
`)
	return err
}

func normalizeQuotaAccountKey(raw string) string {
	k := strings.TrimSpace(raw)
	if k == "" {
		return "default"
	}
	return k
}

// ApplyQuotaReport 持久化某台机器上报的订阅额度快照与探测诊断。
func (s *SQLiteStore) ApplyQuotaReport(req apitypes.QuotaReportRequest) int {
	if strings.TrimSpace(req.MachineID) == "" {
		return 0
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	}
	nowStr := now.UTC().Format(time.RFC3339Nano)

	tx, err := s.db.Begin()
	if err != nil {
		return 0
	}
	defer func() {
		if tx != nil {
			_ = tx.Rollback()
		}
	}()

	// 优先沿用服务端已锁定或已知的设备名称，并更新设备最近活跃时间。
	machineName := strings.TrimSpace(req.MachineName)
	var prevName string
	var nameLocked int
	if err := tx.QueryRow(`SELECT machine_name, name_locked FROM machines WHERE machine_id=?`, req.MachineID).Scan(&prevName, &nameLocked); err == nil {
		if nameLocked == 1 && prevName != "" {
			machineName = prevName
		} else if machineName == "" {
			machineName = prevName
		}
		_, _ = tx.Exec(`UPDATE machines SET last_seen_at=?, online=1 WHERE machine_id=?`, nowStr, req.MachineID)
	} else {
		if machineName == "" {
			machineName = req.MachineID
		}
		plat := strings.TrimSpace(req.Platform)
		if plat == "" {
			plat = "linux"
		}
		_, _ = tx.Exec(`
INSERT INTO machines(machine_id, machine_name, platform, online, last_seen_at)
VALUES(?, ?, ?, 1, ?)
ON CONFLICT(machine_id) DO UPDATE SET last_seen_at=excluded.last_seen_at, online=1
`, req.MachineID, machineName, plat, nowStr)
	}

	type quotaKey struct {
		agent      string
		accountKey string
	}
	keep := make(map[quotaKey]struct{}, len(req.Snapshots))
	updated := 0

	for _, snap := range req.Snapshots {
		agent := strings.ToLower(strings.TrimSpace(snap.Agent))
		if agent == "" {
			continue
		}
		accKey := normalizeQuotaAccountKey(snap.AccountKey)
		keep[quotaKey{agent: agent, accountKey: accKey}] = struct{}{}

		status := strings.TrimSpace(snap.Status)
		if !apitypes.ValidQuotaStatus(status) {
			status = apitypes.QuotaStatusOK
		}
		captured := snap.CapturedAt
		if captured.IsZero() {
			captured = now
		}

		// 当本次刷新因限流/过期/错误未拿到新桶时，保留该账号上次成功的限额桶数据，仅更新状态提示。
		buckets := snap.Buckets
		accountLabel := strings.TrimSpace(snap.AccountLabel)
		planTier := strings.TrimSpace(snap.PlanTier)
		source := strings.TrimSpace(snap.Source)
		if len(buckets) == 0 && status != apitypes.QuotaStatusOK {
			var prevBucketsJSON, prevLabel, prevPlan, prevSource, prevCaptured string
			qerr := tx.QueryRow(`
SELECT buckets_json, account_label, plan_tier, source, captured_at
FROM agent_quotas
WHERE machine_id=? AND agent=? AND account_key=?
`, req.MachineID, agent, accKey).Scan(&prevBucketsJSON, &prevLabel, &prevPlan, &prevSource, &prevCaptured)
			if qerr != nil && accKey != "default" {
				// 监测端升级识别到真实账号键后，若首次就遇到限流/过期，尝试沿用旧 default 行的桶数据。
				qerr = tx.QueryRow(`
SELECT buckets_json, account_label, plan_tier, source, captured_at
FROM agent_quotas
WHERE machine_id=? AND agent=? AND account_key='default'
`, req.MachineID, agent).Scan(&prevBucketsJSON, &prevLabel, &prevPlan, &prevSource, &prevCaptured)
			}
			if qerr == nil {
				var prevBuckets []apitypes.QuotaBucket
				if json.Unmarshal([]byte(prevBucketsJSON), &prevBuckets) == nil && len(prevBuckets) > 0 {
					buckets = prevBuckets
					if parsed, perr := time.Parse(time.RFC3339Nano, prevCaptured); perr == nil && !parsed.IsZero() {
						captured = parsed
					}
				}
				if accountLabel == "" {
					accountLabel = prevLabel
				}
				if planTier == "" {
					planTier = prevPlan
				}
				if source == "" {
					source = prevSource
				}
			}
		}

		if buckets == nil {
			buckets = []apitypes.QuotaBucket{}
		}
		bJSON, err := json.Marshal(buckets)
		if err != nil {
			continue
		}
		_, err = tx.Exec(`
INSERT INTO agent_quotas(
  machine_id, agent, account_key, machine_name, account_label,
  plan_tier, source, status, error_reason, buckets_json, captured_at, updated_at
) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(machine_id, agent, account_key) DO UPDATE SET
  machine_name=excluded.machine_name,
  account_label=excluded.account_label,
  plan_tier=excluded.plan_tier,
  source=excluded.source,
  status=excluded.status,
  error_reason=excluded.error_reason,
  buckets_json=excluded.buckets_json,
  captured_at=excluded.captured_at,
  updated_at=excluded.updated_at
`, req.MachineID, agent, accKey, machineName, accountLabel,
			planTier, source, status, strings.TrimSpace(snap.ErrorReason),
			string(bJSON), captured.UTC().Format(time.RFC3339Nano), nowStr)
		if err == nil {
			// 一旦该设备的此代理已解析出明确账号键，立即清理旧的 default 占位行，避免单代理刷新时短暂并存重复卡。
			if accKey != "default" {
				_, _ = tx.Exec(`DELETE FROM agent_quotas WHERE machine_id=? AND agent=? AND account_key='default'`, req.MachineID, agent)
			}
			updated++
		}
	}

	if req.FullSnapshot {
		rows, qerr := tx.Query(`SELECT agent, account_key FROM agent_quotas WHERE machine_id=?`, req.MachineID)
		if qerr == nil {
			var toDelete []quotaKey
			for rows.Next() {
				var a, ak string
				if rows.Scan(&a, &ak) == nil {
					k := quotaKey{agent: a, accountKey: ak}
					if _, ok := keep[k]; !ok {
						toDelete = append(toDelete, k)
					}
				}
			}
			_ = rows.Close()
			for _, k := range toDelete {
				_, _ = tx.Exec(`DELETE FROM agent_quotas WHERE machine_id=? AND agent=? AND account_key=?`,
					req.MachineID, k.agent, k.accountKey)
			}
		}
	}

	if req.Diagnostics != nil {
		if dJSON, derr := json.Marshal(req.Diagnostics); derr == nil {
			_, _ = tx.Exec(`
INSERT INTO machine_quota_diagnostics(machine_id, diagnostics_json, updated_at)
VALUES(?, ?, ?)
ON CONFLICT(machine_id) DO UPDATE SET
  diagnostics_json=excluded.diagnostics_json,
  updated_at=excluded.updated_at
`, req.MachineID, string(dJSON), nowStr)
		}
	}

	if err := tx.Commit(); err != nil {
		return 0
	}
	tx = nil
	return updated
}

// ListQuotas 按设备或代理过滤返回订阅额度快照及设备探测诊断。
func (s *SQLiteStore) ListQuotas(q apitypes.QuotaQuery) apitypes.QuotaListResponse {
	resp := apitypes.QuotaListResponse{
		Quotas:      []apitypes.AgentQuotaSnapshot{},
		Diagnostics: map[string][]apitypes.QuotaDiagnostic{},
	}

	where := []string{"1=1"}
	args := []interface{}{}
	if mid := strings.TrimSpace(q.MachineID); mid != "" {
		where = append(where, "q.machine_id = ?")
		args = append(args, mid)
	}
	if ag := strings.ToLower(strings.TrimSpace(q.Agent)); ag != "" {
		where = append(where, "q.agent = ?")
		args = append(args, ag)
	}

	query := `
SELECT q.machine_id,
       COALESCE(NULLIF(m.machine_name, ''), q.machine_name, q.machine_id),
       COALESCE(m.online, 0),
       q.agent, q.account_key, q.account_label, q.plan_tier, q.source,
       q.status, q.error_reason, q.buckets_json, q.captured_at, q.updated_at
FROM agent_quotas q
LEFT JOIN machines m ON m.machine_id = q.machine_id
WHERE ` + strings.Join(where, " AND ") + `
ORDER BY q.agent ASC, COALESCE(NULLIF(m.machine_name, ''), q.machine_name, q.machine_id) ASC, q.account_key ASC
`
	rows, err := s.rdb().Query(query, args...)
	if err == nil {
		defer rows.Close()
		for rows.Next() {
			var item apitypes.AgentQuotaSnapshot
			var online int
			var bucketsJSON, capStr, updStr string
			if err := rows.Scan(
				&item.MachineID, &item.MachineName, &online,
				&item.Agent, &item.AccountKey, &item.AccountLabel, &item.PlanTier, &item.Source,
				&item.Status, &item.ErrorReason, &bucketsJSON, &capStr, &updStr,
			); err != nil {
				continue
			}
			item.MachineOnline = online == 1
			if err := json.Unmarshal([]byte(bucketsJSON), &item.Buckets); err != nil || item.Buckets == nil {
				item.Buckets = []apitypes.QuotaBucket{}
			}
			if t, err := time.Parse(time.RFC3339Nano, capStr); err == nil {
				item.CapturedAt = t
			}
			if t, err := time.Parse(time.RFC3339Nano, updStr); err == nil {
				item.UpdatedAt = t
			}
			resp.Quotas = append(resp.Quotas, item)
		}
	}

	var diagRows *sql.Rows
	if mid := strings.TrimSpace(q.MachineID); mid != "" {
		diagRows, err = s.rdb().Query(`SELECT machine_id, diagnostics_json FROM machine_quota_diagnostics WHERE machine_id=?`, mid)
	} else {
		diagRows, err = s.rdb().Query(`SELECT machine_id, diagnostics_json FROM machine_quota_diagnostics ORDER BY machine_id ASC`)
	}
	if err == nil && diagRows != nil {
		defer diagRows.Close()
		for diagRows.Next() {
			var mid, raw string
			if diagRows.Scan(&mid, &raw) != nil {
				continue
			}
			var diags []apitypes.QuotaDiagnostic
			if json.Unmarshal([]byte(raw), &diags) == nil {
				if ag := strings.ToLower(strings.TrimSpace(q.Agent)); ag != "" {
					filtered := make([]apitypes.QuotaDiagnostic, 0, len(diags))
					for _, d := range diags {
						if strings.EqualFold(d.Agent, ag) {
							filtered = append(filtered, d)
						}
					}
					diags = filtered
				}
				resp.Diagnostics[mid] = diags
			}
		}
	}

	return resp
}
