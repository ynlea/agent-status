package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const commandSelectCols = `id, machine_id, app, type, payload_json, status,
       COALESCE(stage, ''), COALESCE(stage_message, ''), COALESCE(progress, 0),
       error_message, COALESCE(result_json, ''),
       created_at, updated_at, started_at, finished_at, lease_until`

func (s *SQLiteStore) EnqueueCommand(machineID string, req apitypes.EnqueueCommandRequest) (apitypes.MachineCommand, error) {
	if err := validateEnqueue(machineID, req); err != nil {
		return apitypes.MachineCommand{}, err
	}
	req.App = apitypes.CommandAppMonitor

	now := time.Now().UTC()
	_ = s.ExpireCommands(now)

	if req.Type == apitypes.CommandTypeSelfUpdate {
		row := s.db.QueryRow(`
SELECT `+commandSelectCols+`
FROM machine_commands
WHERE machine_id=? AND type=? AND status IN (?, ?)
ORDER BY created_at DESC
LIMIT 1`,
			machineID, apitypes.CommandTypeSelfUpdate,
			apitypes.CommandStatusQueued, apitypes.CommandStatusRunning,
		)
		if existing, err := scanCommandFull(row); err == nil {
			return existing, ErrUpgradeInProgress
		}
	}

	upd := now
	cmd := apitypes.MachineCommand{
		ID:        newCommandID(),
		MachineID: machineID,
		App:       req.App,
		Type:      req.Type,
		Payload:   req.Payload,
		Status:    apitypes.CommandStatusQueued,
		CreatedAt: now,
		UpdatedAt: &upd,
	}
	if req.Type == apitypes.CommandTypeSelfUpdate {
		cmd.Stage = apitypes.CommandStageQueued
		cmd.StageMessage = "排队等待设备接收"
	}
	raw, err := json.Marshal(cmd.Payload)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	nowStr := now.Format(time.RFC3339Nano)
	_, err = s.db.Exec(`
INSERT INTO machine_commands(
  id, machine_id, app, type, payload_json, status, stage, stage_message, progress, error_message, created_at, updated_at
) VALUES(?,?,?,?,?,?,?,?,0,'',?,?)`,
		cmd.ID, cmd.MachineID, cmd.App, cmd.Type, string(raw), cmd.Status, cmd.Stage, cmd.StageMessage, nowStr, nowStr)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	return cmd, nil
}

func (s *SQLiteStore) PullCommands(machineID string, limit int) ([]apitypes.MachineCommand, error) {
	if strings.TrimSpace(machineID) == "" {
		return nil, fmt.Errorf("machine_id required")
	}
	// Serial queue: at most one leased/running command per machine.
	limit = 1
	now := time.Now().UTC()
	_ = s.ExpireCommands(now)

	tx, err := s.db.Begin()
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback() }()

	// Serial: refuse while a non-expired running command exists.
	var running int
	if err := tx.QueryRow(`
SELECT COUNT(1) FROM machine_commands
WHERE machine_id=? AND status=?`, machineID, apitypes.CommandStatusRunning).Scan(&running); err != nil {
		return nil, err
	}
	if running > 0 {
		if err := tx.Commit(); err != nil {
			return nil, err
		}
		return []apitypes.MachineCommand{}, nil
	}

	rows, err := tx.Query(`
SELECT `+commandSelectCols+`
FROM machine_commands
WHERE machine_id=? AND status=?
ORDER BY created_at ASC
LIMIT ?`, machineID, apitypes.CommandStatusQueued, limit)
	if err != nil {
		return nil, err
	}
	var pending []apitypes.MachineCommand
	for rows.Next() {
		cmd, err := scanCommandFull(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		pending = append(pending, cmd)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}

	nowStr := now.Format(time.RFC3339Nano)
	out := make([]apitypes.MachineCommand, 0, len(pending))
	for _, cmd := range pending {
		leaseSec := CommandLeaseSec
		if cmd.Type == apitypes.CommandTypeSelfUpdate {
			leaseSec = SelfUpdateLeaseSec
			cmd.Stage = apitypes.CommandStageQueued
			cmd.StageMessage = "设备已接收升级指令"
		}
		leaseUntil := now.Add(time.Duration(leaseSec) * time.Second)
		_, err := tx.Exec(`
UPDATE machine_commands
SET status=?, stage=?, stage_message=?, started_at=?, updated_at=?, lease_until=?
WHERE id=? AND status=?`,
			apitypes.CommandStatusRunning,
			cmd.Stage,
			cmd.StageMessage,
			nowStr,
			nowStr,
			leaseUntil.Format(time.RFC3339Nano),
			cmd.ID,
			apitypes.CommandStatusQueued,
		)
		if err != nil {
			return nil, err
		}
		cmd.Status = apitypes.CommandStatusRunning
		st := now
		lu := leaseUntil
		upd := now
		cmd.StartedAt = &st
		cmd.LeaseUntil = &lu
		cmd.UpdatedAt = &upd
		out = append(out, cmd)
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return out, nil
}

func (s *SQLiteStore) UpdateCommandProgress(id string, req apitypes.CommandProgressRequest) (apitypes.MachineCommand, error) {
	if strings.TrimSpace(id) == "" {
		return apitypes.MachineCommand{}, fmt.Errorf("command id required")
	}
	if strings.TrimSpace(req.MachineID) == "" {
		return apitypes.MachineCommand{}, fmt.Errorf("machine_id required")
	}
	stage := strings.TrimSpace(req.Stage)
	if !apitypes.ValidCommandProgressStage(stage) {
		return apitypes.MachineCommand{}, fmt.Errorf("invalid progress stage: %s", stage)
	}

	now := time.Now().UTC()
	_ = s.ExpireCommands(now)

	tx, err := s.db.Begin()
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	defer func() { _ = tx.Rollback() }()

	cmd, err := loadCommandTx(tx, id)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	if cmd.MachineID != req.MachineID {
		return apitypes.MachineCommand{}, fmt.Errorf("machine_id mismatch")
	}
	if apitypes.CommandTerminal(cmd.Status) {
		return cmd, nil
	}

	nowStr := now.Format(time.RFC3339Nano)
	started := cmd.StartedAt
	if cmd.Status == apitypes.CommandStatusQueued {
		cmd.Status = apitypes.CommandStatusRunning
		st := now
		started = &st
	}
	cmd.StartedAt = started
	cmd.Stage = stage
	if msg := truncateStageMessage(req.StageMessage); msg != "" {
		cmd.StageMessage = msg
	}
	cmd.Progress = clampProgress(req.Progress)
	if strings.TrimSpace(req.ResultJSON) != "" {
		cmd.ResultJSON = truncateResultJSON(req.ResultJSON)
	}
	lu := now.Add(time.Duration(clampExtendSec(stage, req.ExtendSec)) * time.Second)
	upd := now
	cmd.LeaseUntil = &lu
	cmd.UpdatedAt = &upd

	startedStr := nowStr
	if cmd.StartedAt != nil {
		startedStr = cmd.StartedAt.Format(time.RFC3339Nano)
	}
	_, err = tx.Exec(`
UPDATE machine_commands
SET status=?, stage=?, stage_message=?, progress=?, result_json=?, started_at=?, updated_at=?, lease_until=?
WHERE id=?`,
		cmd.Status, cmd.Stage, cmd.StageMessage, cmd.Progress, cmd.ResultJSON,
		startedStr, nowStr, lu.Format(time.RFC3339Nano), id,
	)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	if err := tx.Commit(); err != nil {
		return apitypes.MachineCommand{}, err
	}
	return cmd, nil
}

func (s *SQLiteStore) CompleteCommand(id string, req apitypes.CommandResultRequest) (apitypes.MachineCommand, error) {
	status, err := sanitizeResultStatus(req.Status)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	if strings.TrimSpace(id) == "" {
		return apitypes.MachineCommand{}, fmt.Errorf("command id required")
	}
	if strings.TrimSpace(req.MachineID) == "" {
		return apitypes.MachineCommand{}, fmt.Errorf("machine_id required")
	}

	now := time.Now().UTC()
	_ = s.ExpireCommands(now)

	tx, err := s.db.Begin()
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	defer func() { _ = tx.Rollback() }()

	cmd, err := loadCommandTx(tx, id)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	if cmd.MachineID != req.MachineID {
		return apitypes.MachineCommand{}, fmt.Errorf("machine_id mismatch")
	}
	if apitypes.CommandTerminal(cmd.Status) {
		return cmd, nil
	}
	if cmd.Status != apitypes.CommandStatusRunning && cmd.Status != apitypes.CommandStatusQueued {
		return apitypes.MachineCommand{}, fmt.Errorf("command not completable in status %s", cmd.Status)
	}

	errMsg := strings.TrimSpace(req.ErrorMessage)
	if len(errMsg) > 500 {
		errMsg = errMsg[:500]
	}
	resJSON := cmd.ResultJSON
	if strings.TrimSpace(req.ResultJSON) != "" {
		resJSON = truncateResultJSON(req.ResultJSON)
	}
	nowStr := now.Format(time.RFC3339Nano)

	if shouldDeferSelfUpdateToOnline(cmd, req, resJSON) {
		lu := now.Add(time.Duration(SelfUpdateAwaitingOnlineSec) * time.Second)
		cmd.Status = apitypes.CommandStatusRunning
		cmd.Stage = apitypes.CommandStageAwaitingOnline
		cmd.StageMessage = "文件已替换，等待新版本上线"
		cmd.Progress = 100
		cmd.ResultJSON = resJSON
		upd := now
		cmd.UpdatedAt = &upd
		cmd.LeaseUntil = &lu
		_, err = tx.Exec(`
UPDATE machine_commands
SET status=?, stage=?, stage_message=?, progress=?, result_json=?, updated_at=?, lease_until=?
WHERE id=?`,
			cmd.Status, cmd.Stage, cmd.StageMessage, cmd.Progress, cmd.ResultJSON,
			nowStr, lu.Format(time.RFC3339Nano), id,
		)
		if err != nil {
			return apitypes.MachineCommand{}, err
		}
		if err := tx.Commit(); err != nil {
			return apitypes.MachineCommand{}, err
		}
		return cmd, nil
	}

	switch status {
	case apitypes.CommandStatusSucceeded:
		if cmd.Type == apitypes.CommandTypeSelfUpdate {
			cmd.Stage = apitypes.CommandStageCompleted
			cmd.Progress = 100
			if msg := truncateStageMessage(req.StageMessage); msg != "" {
				cmd.StageMessage = msg
			} else {
				cmd.StageMessage = "升级完成"
			}
		}
	case apitypes.CommandStatusRolledBack:
		cmd.Stage = apitypes.CommandStageRolledBack
		if msg := truncateStageMessage(req.StageMessage); msg != "" {
			cmd.StageMessage = msg
		} else {
			cmd.StageMessage = "新版本启动异常，已自动回滚至旧版本"
		}
	case apitypes.CommandStatusFailed:
		if st := strings.TrimSpace(req.Stage); st != "" {
			cmd.Stage = st
		} else if cmd.Stage == "" && cmd.Type == apitypes.CommandTypeSelfUpdate {
			cmd.Stage = apitypes.CommandStageFailed
		}
		if msg := truncateStageMessage(req.StageMessage); msg != "" {
			cmd.StageMessage = msg
		} else if errMsg != "" && cmd.Type == apitypes.CommandTypeSelfUpdate {
			cmd.StageMessage = truncateStageMessage(errMsg)
		}
	}

	_, err = tx.Exec(`
UPDATE machine_commands
SET status=?, stage=?, stage_message=?, progress=?, error_message=?, result_json=?, finished_at=?, updated_at=?, lease_until=NULL
WHERE id=?`,
		status, cmd.Stage, cmd.StageMessage, cmd.Progress, errMsg, resJSON, nowStr, nowStr, id)
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	if err := tx.Commit(); err != nil {
		return apitypes.MachineCommand{}, err
	}

	cmd.Status = status
	cmd.ErrorMessage = errMsg
	cmd.ResultJSON = resJSON
	ft := now
	upd := now
	cmd.FinishedAt = &ft
	cmd.UpdatedAt = &upd
	cmd.LeaseUntil = nil
	return cmd, nil
}

func (s *SQLiteStore) ConfirmSelfUpdateOnline(machineID, version, binarySHA string, now time.Time) (*apitypes.MachineCommand, bool) {
	if strings.TrimSpace(machineID) == "" {
		return nil, false
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	_ = s.ExpireCommands(now)

	tx, err := s.db.Begin()
	if err != nil {
		return nil, false
	}
	defer func() { _ = tx.Rollback() }()

	row := tx.QueryRow(`
SELECT `+commandSelectCols+`
FROM machine_commands
WHERE machine_id=? AND type=? AND status=? AND stage IN (?, ?)
ORDER BY created_at DESC
LIMIT 1`,
		machineID, apitypes.CommandTypeSelfUpdate, apitypes.CommandStatusRunning,
		apitypes.CommandStageAwaitingOnline, apitypes.CommandStageRestarting,
	)
	cmd, err := scanCommandFull(row)
	if err != nil {
		return nil, false
	}
	if !matchesSelfUpdateTarget(cmd, version, binarySHA) {
		return nil, false
	}

	cmd.Status = apitypes.CommandStatusSucceeded
	cmd.Stage = apitypes.CommandStageCompleted
	cmd.Progress = 100
	ver := strings.TrimSpace(version)
	if ver != "" {
		cmd.StageMessage = fmt.Sprintf("新版本 %s 已上线", ver)
	} else {
		cmd.StageMessage = "新版本已上线"
	}
	nowStr := now.Format(time.RFC3339Nano)
	_, err = tx.Exec(`
UPDATE machine_commands
SET status=?, stage=?, stage_message=?, progress=?, finished_at=?, updated_at=?, lease_until=NULL
WHERE id=? AND status=?`,
		cmd.Status, cmd.Stage, cmd.StageMessage, cmd.Progress, nowStr, nowStr,
		cmd.ID, apitypes.CommandStatusRunning,
	)
	if err != nil {
		return nil, false
	}
	if err := tx.Commit(); err != nil {
		return nil, false
	}
	ft := now
	upd := now
	cmd.FinishedAt = &ft
	cmd.UpdatedAt = &upd
	cmd.LeaseUntil = nil
	return &cmd, true
}

func (s *SQLiteStore) GetCommand(id string) (apitypes.MachineCommand, error) {
	_ = s.ExpireCommands(time.Now().UTC())
	row := s.db.QueryRow(`
SELECT `+commandSelectCols+`
FROM machine_commands WHERE id=?`, id)
	cmd, err := scanCommandFull(row)
	if err == sql.ErrNoRows {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	if err != nil {
		return apitypes.MachineCommand{}, err
	}
	return cmd, nil
}

func (s *SQLiteStore) ListCommands(q apitypes.CommandListQuery) []apitypes.MachineCommand {
	now := time.Now().UTC()
	_ = s.ExpireCommands(now)

	limit := q.Limit
	if limit <= 0 {
		limit = 50
	}
	if limit > 200 {
		limit = 200
	}
	var (
		clauses []string
		args    []interface{}
	)
	if strings.TrimSpace(q.MachineID) != "" {
		clauses = append(clauses, "machine_id=?")
		args = append(args, strings.TrimSpace(q.MachineID))
	}
	if strings.TrimSpace(q.Type) != "" {
		clauses = append(clauses, "type=?")
		args = append(args, strings.TrimSpace(q.Type))
	}
	if q.ActiveOnly {
		clauses = append(clauses, "status IN (?, ?)")
		args = append(args, apitypes.CommandStatusQueued, apitypes.CommandStatusRunning)
	} else if q.RecentSec > 0 {
		cutStr := now.Add(-time.Duration(q.RecentSec) * time.Second).Format(time.RFC3339Nano)
		clauses = append(clauses, "(status IN (?, ?) OR COALESCE(finished_at, updated_at, created_at) >= ?)")
		args = append(args, apitypes.CommandStatusQueued, apitypes.CommandStatusRunning, cutStr)
	}
	sqlStr := "SELECT " + commandSelectCols + " FROM machine_commands"
	if len(clauses) > 0 {
		sqlStr += " WHERE " + strings.Join(clauses, " AND ")
	}
	sqlStr += " ORDER BY created_at DESC LIMIT ?"
	args = append(args, limit)

	rows, err := s.db.Query(sqlStr, args...)
	if err != nil {
		return []apitypes.MachineCommand{}
	}
	defer rows.Close()
	out := make([]apitypes.MachineCommand, 0)
	for rows.Next() {
		cmd, err := scanCommandFull(rows)
		if err != nil {
			continue
		}
		out = append(out, cmd)
	}
	return out
}

func (s *SQLiteStore) ExpireCommands(now time.Time) int {
	return len(s.ExpireCommandsReturning(now))
}

func (s *SQLiteStore) ExpireCommandsReturning(now time.Time) []apitypes.MachineCommand {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	tx, err := s.db.Begin()
	if err != nil {
		return nil
	}
	defer func() { _ = tx.Rollback() }()

	rows, err := tx.Query(`
SELECT `+commandSelectCols+`
FROM machine_commands
WHERE status IN (?, ?)`, apitypes.CommandStatusQueued, apitypes.CommandStatusRunning)
	if err != nil {
		return nil
	}
	var candidates []apitypes.MachineCommand
	for rows.Next() {
		cmd, err := scanCommandFull(rows)
		if err != nil {
			continue
		}
		candidates = append(candidates, cmd)
	}
	rows.Close()

	queuedCut := now.Add(-time.Duration(CommandQueuedTimeoutSec) * time.Second)
	nowStr := now.Format(time.RFC3339Nano)
	var expired []apitypes.MachineCommand

	for _, cmd := range candidates {
		var reason string
		switch cmd.Status {
		case apitypes.CommandStatusQueued:
			if cmd.CreatedAt.Before(queuedCut) {
				reason = "queued timeout"
			}
		case apitypes.CommandStatusRunning:
			if ok, r := runningTimedOut(cmd, now); ok {
				reason = r
			}
		}
		if reason == "" {
			continue
		}
		stageMsg := cmd.StageMessage
		if cmd.Type == apitypes.CommandTypeSelfUpdate {
			if reason == "queued timeout" {
				stageMsg = "等待设备响应超时"
			} else {
				stageMsg = reason
			}
		}
		res, err := tx.Exec(`
UPDATE machine_commands
SET status=?, stage_message=?, error_message=?, finished_at=?, updated_at=?, lease_until=NULL
WHERE id=? AND status=?`,
			apitypes.CommandStatusTimedOut, stageMsg, reason, nowStr, nowStr, cmd.ID, cmd.Status,
		)
		if err != nil {
			continue
		}
		if c, _ := res.RowsAffected(); c > 0 {
			cmd.Status = apitypes.CommandStatusTimedOut
			cmd.ErrorMessage = reason
			cmd.StageMessage = stageMsg
			ft := now
			upd := now
			cmd.FinishedAt = &ft
			cmd.UpdatedAt = &upd
			cmd.LeaseUntil = nil
			expired = append(expired, cmd)
		}
	}
	if err := tx.Commit(); err != nil {
		return nil
	}
	return expired
}

type rowScanner interface {
	Scan(dest ...interface{}) error
}

func loadCommandTx(tx *sql.Tx, id string) (apitypes.MachineCommand, error) {
	row := tx.QueryRow(`
SELECT `+commandSelectCols+`
FROM machine_commands WHERE id=?`, id)
	cmd, err := scanCommandFull(row)
	if err == sql.ErrNoRows {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	return cmd, err
}

func scanCommandFull(row rowScanner) (apitypes.MachineCommand, error) {
	var (
		cmd                                                     apitypes.MachineCommand
		payload, status, stage, stageMsg, errMsg, resJSON, created string
		progress                                                int
		updated, started, finished, lease                       sql.NullString
	)
	if err := row.Scan(
		&cmd.ID, &cmd.MachineID, &cmd.App, &cmd.Type, &payload, &status,
		&stage, &stageMsg, &progress,
		&errMsg, &resJSON,
		&created, &updated, &started, &finished, &lease,
	); err != nil {
		return cmd, err
	}
	_ = json.Unmarshal([]byte(payload), &cmd.Payload)
	cmd.Status = status
	cmd.Stage = stage
	cmd.StageMessage = stageMsg
	cmd.Progress = progress
	cmd.ErrorMessage = errMsg
	cmd.ResultJSON = resJSON
	if t, err := time.Parse(time.RFC3339Nano, created); err == nil {
		cmd.CreatedAt = t
	}
	if updated.Valid {
		if t, err := time.Parse(time.RFC3339Nano, updated.String); err == nil {
			cmd.UpdatedAt = &t
		}
	}
	if started.Valid {
		if t, err := time.Parse(time.RFC3339Nano, started.String); err == nil {
			cmd.StartedAt = &t
		}
	}
	if finished.Valid {
		if t, err := time.Parse(time.RFC3339Nano, finished.String); err == nil {
			cmd.FinishedAt = &t
		}
	}
	if lease.Valid {
		if t, err := time.Parse(time.RFC3339Nano, lease.String); err == nil {
			cmd.LeaseUntil = &t
		}
	}
	return cmd, nil
}
