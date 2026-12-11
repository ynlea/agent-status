package store

import (
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type quotaStoreKey struct {
	MachineID  string
	Agent      string
	AccountKey string
}

// ApplyQuotaReport 内存版额度快照持久化，与 SQLiteStore 行为保持一致。
func (m *Memory) ApplyQuotaReport(req apitypes.QuotaReportRequest) int {
	if strings.TrimSpace(req.MachineID) == "" {
		return 0
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	}

	prevMac, hasMac := m.machines[req.MachineID]
	machineName := strings.TrimSpace(req.MachineName)
	if hasMac && m.nameLocked[req.MachineID] && prevMac.MachineName != "" {
		machineName = prevMac.MachineName
	} else if machineName == "" && hasMac {
		machineName = prevMac.MachineName
	}
	if machineName == "" {
		machineName = req.MachineID
	}
	plat := strings.TrimSpace(req.Platform)
	if plat == "" && hasMac {
		plat = prevMac.Platform
	}
	if plat == "" {
		plat = "linux"
	}
	m.machines[req.MachineID] = apitypes.Machine{
		MachineID:   req.MachineID,
		MachineName: machineName,
		Platform:    plat,
		Version:     prevMac.Version,
		Online:      true,
		LastSeenAt:  now,
	}

	keep := make(map[quotaStoreKey]struct{}, len(req.Snapshots))
	updated := 0
	for _, snap := range req.Snapshots {
		agent := strings.ToLower(strings.TrimSpace(snap.Agent))
		if agent == "" {
			continue
		}
		accKey := normalizeQuotaAccountKey(snap.AccountKey)
		k := quotaStoreKey{MachineID: req.MachineID, Agent: agent, AccountKey: accKey}
		keep[k] = struct{}{}

		status := strings.TrimSpace(snap.Status)
		if !apitypes.ValidQuotaStatus(status) {
			status = apitypes.QuotaStatusOK
		}
		captured := snap.CapturedAt
		if captured.IsZero() {
			captured = now
		}

		buckets := append([]apitypes.QuotaBucket(nil), snap.Buckets...)
		accountLabel := strings.TrimSpace(snap.AccountLabel)
		planTier := strings.TrimSpace(snap.PlanTier)
		source := strings.TrimSpace(snap.Source)

		if len(buckets) == 0 && status != apitypes.QuotaStatusOK {
			old, ok := m.quotas[k]
			if !ok && accKey != "default" {
				old, ok = m.quotas[quotaStoreKey{MachineID: req.MachineID, Agent: agent, AccountKey: "default"}]
			}
			if ok {
				if len(old.Buckets) > 0 {
					buckets = append([]apitypes.QuotaBucket(nil), old.Buckets...)
					if !old.CapturedAt.IsZero() {
						captured = old.CapturedAt
					}
				}
				if accountLabel == "" {
					accountLabel = old.AccountLabel
				}
				if planTier == "" {
					planTier = old.PlanTier
				}
				if source == "" {
					source = old.Source
				}
			}
		}
		if buckets == nil {
			buckets = []apitypes.QuotaBucket{}
		}

		m.quotas[k] = apitypes.AgentQuotaSnapshot{
			MachineID:     req.MachineID,
			MachineName:   machineName,
			MachineOnline: true,
			Agent:         agent,
			AccountKey:    accKey,
			AccountLabel:  accountLabel,
			PlanTier:      planTier,
			Source:        source,
			Status:        status,
			ErrorReason:   strings.TrimSpace(snap.ErrorReason),
			Buckets:       buckets,
			CapturedAt:    captured.UTC(),
			UpdatedAt:     now.UTC(),
		}
		if accKey != "default" {
			delete(m.quotas, quotaStoreKey{MachineID: req.MachineID, Agent: agent, AccountKey: "default"})
		}
		updated++
	}

	if req.FullSnapshot {
		for k := range m.quotas {
			if k.MachineID == req.MachineID {
				if _, ok := keep[k]; !ok {
					delete(m.quotas, k)
				}
			}
		}
	}

	if req.Diagnostics != nil {
		cp := make([]apitypes.QuotaDiagnostic, len(req.Diagnostics))
		copy(cp, req.Diagnostics)
		m.quotaDiags[req.MachineID] = cp
	}

	return updated
}

// ListQuotas 返回按设备/代理过滤后的订阅额度快照及诊断信息。
func (m *Memory) ListQuotas(q apitypes.QuotaQuery) apitypes.QuotaListResponse {
	m.mu.RLock()
	defer m.mu.RUnlock()

	resp := apitypes.QuotaListResponse{
		Quotas:      []apitypes.AgentQuotaSnapshot{},
		Diagnostics: map[string][]apitypes.QuotaDiagnostic{},
	}

	midFilter := strings.TrimSpace(q.MachineID)
	agFilter := strings.ToLower(strings.TrimSpace(q.Agent))

	for _, item := range m.quotas {
		if midFilter != "" && item.MachineID != midFilter {
			continue
		}
		if agFilter != "" && item.Agent != agFilter {
			continue
		}
		cp := item
		if mac, ok := m.machines[item.MachineID]; ok {
			if mac.MachineName != "" {
				cp.MachineName = mac.MachineName
			}
			cp.MachineOnline = mac.Online
		}
		cp.Buckets = append([]apitypes.QuotaBucket(nil), item.Buckets...)
		resp.Quotas = append(resp.Quotas, cp)
	}

	sort.Slice(resp.Quotas, func(i, j int) bool {
		if resp.Quotas[i].Agent != resp.Quotas[j].Agent {
			return resp.Quotas[i].Agent < resp.Quotas[j].Agent
		}
		if resp.Quotas[i].MachineName != resp.Quotas[j].MachineName {
			return resp.Quotas[i].MachineName < resp.Quotas[j].MachineName
		}
		return resp.Quotas[i].AccountKey < resp.Quotas[j].AccountKey
	})

	for mid, diags := range m.quotaDiags {
		if midFilter != "" && mid != midFilter {
			continue
		}
		var out []apitypes.QuotaDiagnostic
		for _, d := range diags {
			if agFilter != "" && !strings.EqualFold(d.Agent, agFilter) {
				continue
			}
			out = append(out, d)
		}
		if out == nil {
			out = []apitypes.QuotaDiagnostic{}
		}
		resp.Diagnostics[mid] = out
	}
	return resp
}
