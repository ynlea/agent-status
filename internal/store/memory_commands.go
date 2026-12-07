package store

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func (m *Memory) ensureCommandMaps() {
	if m.commands == nil {
		m.commands = make(map[string]apitypes.MachineCommand)
	}
}

func (m *Memory) EnqueueCommand(machineID string, req apitypes.EnqueueCommandRequest) (apitypes.MachineCommand, error) {
	if err := validateEnqueue(machineID, req); err != nil {
		return apitypes.MachineCommand{}, err
	}
	req.App = apitypes.CommandAppMonitor

	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	now := time.Now().UTC()

	if req.Type == apitypes.CommandTypeSelfUpdate {
		for id, existing := range m.commands {
			if existing.MachineID == machineID &&
				existing.Type == apitypes.CommandTypeSelfUpdate &&
				!apitypes.CommandTerminal(existing.Status) {
				if expired, reason := commandTimedOut(existing, now); expired {
					existing.Status = apitypes.CommandStatusTimedOut
					existing.ErrorMessage = reason
					if reason == "queued timeout" {
						existing.StageMessage = "等待设备响应超时"
					} else {
						existing.StageMessage = reason
					}
					ft := now
					upd := now
					existing.FinishedAt = &ft
					existing.UpdatedAt = &upd
					existing.LeaseUntil = nil
					m.commands[id] = existing
					continue
				}
				return existing, ErrUpgradeInProgress
			}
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
	m.commands[cmd.ID] = cmd
	return cmd, nil
}

func (m *Memory) PullCommands(machineID string, limit int) ([]apitypes.MachineCommand, error) {
	if strings.TrimSpace(machineID) == "" {
		return nil, fmt.Errorf("machine_id required")
	}
	// Serial queue: at most one leased/running command per machine.
	limit = 1
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	now := time.Now().UTC()
	m.expireCommandsLocked(now)

	for _, c := range m.commands {
		if c.MachineID == machineID && c.Status == apitypes.CommandStatusRunning {
			return []apitypes.MachineCommand{}, nil
		}
	}

	var queued []apitypes.MachineCommand
	for _, c := range m.commands {
		if c.MachineID == machineID && c.Status == apitypes.CommandStatusQueued {
			queued = append(queued, c)
		}
	}
	sort.Slice(queued, func(i, j int) bool {
		return queued[i].CreatedAt.Before(queued[j].CreatedAt)
	})
	if len(queued) > limit {
		queued = queued[:limit]
	}

	out := make([]apitypes.MachineCommand, 0, len(queued))
	for _, cmd := range queued {
		leaseSec := CommandLeaseSec
		if cmd.Type == apitypes.CommandTypeSelfUpdate {
			leaseSec = SelfUpdateLeaseSec
			cmd.Stage = apitypes.CommandStageQueued
			cmd.StageMessage = "设备已接收升级指令"
		}
		leaseUntil := now.Add(time.Duration(leaseSec) * time.Second)
		cmd.Status = apitypes.CommandStatusRunning
		st := now
		lu := leaseUntil
		upd := now
		cmd.StartedAt = &st
		cmd.LeaseUntil = &lu
		cmd.UpdatedAt = &upd
		m.commands[cmd.ID] = cmd
		out = append(out, cmd)
	}
	return out, nil
}

func (m *Memory) UpdateCommandProgress(id string, req apitypes.CommandProgressRequest) (apitypes.MachineCommand, error) {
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

	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	now := time.Now().UTC()
	m.expireCommandsLocked(now)

	cmd, ok := m.commands[id]
	if !ok {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	if cmd.MachineID != req.MachineID {
		return apitypes.MachineCommand{}, fmt.Errorf("machine_id mismatch")
	}
	if apitypes.CommandTerminal(cmd.Status) {
		return cmd, nil
	}
	if cmd.Status == apitypes.CommandStatusQueued {
		cmd.Status = apitypes.CommandStatusRunning
		st := now
		cmd.StartedAt = &st
	}
	cmd.Stage = stage
	if msg := truncateStageMessage(req.StageMessage); msg != "" {
		cmd.StageMessage = msg
	}
	cmd.Progress = clampProgress(req.Progress)
	if strings.TrimSpace(req.ResultJSON) != "" {
		cmd.ResultJSON = truncateResultJSON(req.ResultJSON)
	}
	upd := now
	lu := now.Add(time.Duration(clampExtendSec(stage, req.ExtendSec)) * time.Second)
	cmd.UpdatedAt = &upd
	cmd.LeaseUntil = &lu
	m.commands[id] = cmd
	return cmd, nil
}

func (m *Memory) CompleteCommand(id string, req apitypes.CommandResultRequest) (apitypes.MachineCommand, error) {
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

	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	now := time.Now().UTC()
	m.expireCommandsLocked(now)
	cmd, ok := m.commands[id]
	if !ok {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	if cmd.MachineID != req.MachineID {
		return apitypes.MachineCommand{}, fmt.Errorf("machine_id mismatch")
	}
	if apitypes.CommandTerminal(cmd.Status) {
		return cmd, nil
	}
	errMsg := truncateErrorMessage(req.ErrorMessage)
	resJSON := cmd.ResultJSON
	if strings.TrimSpace(req.ResultJSON) != "" {
		resJSON = truncateResultJSON(req.ResultJSON)
	}

	if shouldDeferSelfUpdateToOnline(cmd, req, resJSON) {
		cmd.Status = apitypes.CommandStatusRunning
		cmd.Stage = apitypes.CommandStageAwaitingOnline
		cmd.StageMessage = "文件已替换，等待新版本上线"
		cmd.Progress = 100
		cmd.ResultJSON = resJSON
		upd := now
		lu := now.Add(time.Duration(SelfUpdateAwaitingOnlineSec) * time.Second)
		cmd.UpdatedAt = &upd
		cmd.LeaseUntil = &lu
		m.commands[id] = cmd
		return cmd, nil
	}

	cmd.Status = status
	cmd.ErrorMessage = errMsg
	cmd.ResultJSON = resJSON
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
	ft := now
	upd := now
	cmd.FinishedAt = &ft
	cmd.UpdatedAt = &upd
	cmd.LeaseUntil = nil
	m.commands[id] = cmd
	return cmd, nil
}

func (m *Memory) ConfirmSelfUpdateOnline(machineID, version, binarySHA string, now time.Time) (*apitypes.MachineCommand, bool) {
	if strings.TrimSpace(machineID) == "" {
		return nil, false
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()

	var candidate *apitypes.MachineCommand
	for _, c := range m.commands {
		if c.MachineID != machineID || c.Type != apitypes.CommandTypeSelfUpdate || c.Status != apitypes.CommandStatusRunning {
			continue
		}
		if c.Stage != apitypes.CommandStageAwaitingOnline {
			continue
		}
		if expired, _ := runningTimedOut(c, now); expired {
			continue
		}
		copyCmd := c
		if candidate == nil || copyCmd.CreatedAt.After(candidate.CreatedAt) {
			candidate = &copyCmd
		}
	}
	if candidate == nil {
		return nil, false
	}
	if !matchesSelfUpdateTarget(*candidate, version, binarySHA) {
		return nil, false
	}
	cmd := *candidate
	cmd.Status = apitypes.CommandStatusSucceeded
	cmd.Stage = apitypes.CommandStageCompleted
	cmd.Progress = 100
	ver := strings.TrimSpace(version)
	if ver != "" {
		cmd.StageMessage = fmt.Sprintf("新版本 %s 已上线", ver)
	} else {
		cmd.StageMessage = "新版本已上线"
	}
	ft := now
	upd := now
	cmd.FinishedAt = &ft
	cmd.UpdatedAt = &upd
	cmd.LeaseUntil = nil
	m.commands[cmd.ID] = cmd
	return &cmd, true
}

func (m *Memory) GetCommand(id string) (apitypes.MachineCommand, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if m.commands == nil {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	cmd, ok := m.commands[id]
	if !ok {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	return cmd, nil
}

func (m *Memory) ListCommands(q apitypes.CommandListQuery) []apitypes.MachineCommand {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if m.commands == nil {
		return []apitypes.MachineCommand{}
	}
	now := time.Now().UTC()

	limit := q.Limit
	if limit <= 0 {
		limit = 50
	}
	if limit > 200 {
		limit = 200
	}
	recentSec := ClampCommandRecentSec(q.RecentSec)
	var recentCut time.Time
	if recentSec > 0 {
		recentCut = now.Add(-time.Duration(recentSec) * time.Second)
	}

	out := make([]apitypes.MachineCommand, 0)
	for _, c := range m.commands {
		if q.MachineID != "" && c.MachineID != q.MachineID {
			continue
		}
		if q.Type != "" && c.Type != q.Type {
			continue
		}
		terminal := apitypes.CommandTerminal(c.Status)
		if q.ActiveOnly {
			if terminal {
				continue
			}
			if expired, _ := commandTimedOut(c, now); expired {
				continue
			}
		}
		if !q.ActiveOnly && terminal && !recentCut.IsZero() {
			refTime := c.CreatedAt
			if c.FinishedAt != nil {
				refTime = *c.FinishedAt
			} else if c.UpdatedAt != nil {
				refTime = *c.UpdatedAt
			}
			if refTime.Before(recentCut) {
				continue
			}
		}
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].CreatedAt.After(out[j].CreatedAt)
	})
	if len(out) > limit {
		out = out[:limit]
	}
	return out
}

func (m *Memory) ExpireCommands(now time.Time) int {
	return len(m.ExpireCommandsReturning(now))
}

func (m *Memory) ExpireCommandsReturning(now time.Time) []apitypes.MachineCommand {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	return m.expireCommandsLocked(now)
}

func (m *Memory) expireCommandsLocked(now time.Time) []apitypes.MachineCommand {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	var expired []apitypes.MachineCommand
	queuedCut := now.Add(-time.Duration(CommandQueuedTimeoutSec) * time.Second)
	for id, cmd := range m.commands {
		switch cmd.Status {
		case apitypes.CommandStatusQueued:
			if cmd.CreatedAt.Before(queuedCut) {
				cmd.Status = apitypes.CommandStatusTimedOut
				cmd.ErrorMessage = "queued timeout"
				if cmd.Type == apitypes.CommandTypeSelfUpdate {
					cmd.StageMessage = "等待设备响应超时"
				}
				ft := now
				upd := now
				cmd.FinishedAt = &ft
				cmd.UpdatedAt = &upd
				m.commands[id] = cmd
				expired = append(expired, cmd)
			}
		case apitypes.CommandStatusRunning:
			if ok, reason := runningTimedOut(cmd, now); ok {
				cmd.Status = apitypes.CommandStatusTimedOut
				cmd.ErrorMessage = reason
				if cmd.Type == apitypes.CommandTypeSelfUpdate {
					cmd.StageMessage = reason
				}
				ft := now
				upd := now
				cmd.FinishedAt = &ft
				cmd.UpdatedAt = &upd
				cmd.LeaseUntil = nil
				m.commands[id] = cmd
				expired = append(expired, cmd)
			}
		}
	}
	return expired
}

func (m *Memory) CreatePairingToken(ttl time.Duration, label string) (string, time.Time, error) {
	ttl = clampPairingTTL(ttl)
	raw, err := generatePairingToken()
	if err != nil {
		return "", time.Time{}, err
	}
	now := time.Now().UTC()
	exp := now.Add(ttl)
	hash := hashPairingToken(raw)
	label = truncateUTF8Bytes(strings.TrimSpace(label), 120)

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pairingTokens == nil {
		m.pairingTokens = make(map[string]memoryPairingToken)
	}
	for k, v := range m.pairingTokens {
		if v.ExpiresAt.Before(now) {
			delete(m.pairingTokens, k)
		}
	}
	m.pairingTokens[hash] = memoryPairingToken{
		Label:     label,
		CreatedAt: now,
		ExpiresAt: exp,
	}
	return raw, exp, nil
}

func (m *Memory) ConsumePairingToken(rawToken, machineID string) (bool, error) {
	rawToken = strings.TrimSpace(rawToken)
	if rawToken == "" {
		return false, nil
	}
	hash := hashPairingToken(rawToken)
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	tok, ok := m.pairingTokens[hash]
	if !ok || !tok.UsedAt.IsZero() || !tok.ExpiresAt.After(now) {
		return false, nil
	}
	tok.UsedAt = now
	tok.UsedMachineID = strings.TrimSpace(machineID)
	m.pairingTokens[hash] = tok
	return true, nil
}
