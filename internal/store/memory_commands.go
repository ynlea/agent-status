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
	cmd := apitypes.MachineCommand{
		ID:        newCommandID(),
		MachineID: machineID,
		App:       req.App,
		Type:      req.Type,
		Payload:   req.Payload,
		Status:    apitypes.CommandStatusQueued,
		CreatedAt: now,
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

	leaseUntil := now.Add(time.Duration(CommandLeaseSec) * time.Second)
	out := make([]apitypes.MachineCommand, 0, len(queued))
	for _, cmd := range queued {
		cmd.Status = apitypes.CommandStatusRunning
		st := now
		lu := leaseUntil
		cmd.StartedAt = &st
		cmd.LeaseUntil = &lu
		m.commands[cmd.ID] = cmd
		out = append(out, cmd)
	}
	return out, nil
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
	errMsg := strings.TrimSpace(req.ErrorMessage)
	if len(errMsg) > 500 {
		errMsg = errMsg[:500]
	}
	cmd.Status = status
	cmd.ErrorMessage = errMsg
	cmd.ResultJSON = truncateResultJSON(req.ResultJSON)
	ft := now
	cmd.FinishedAt = &ft
	cmd.LeaseUntil = nil
	m.commands[id] = cmd
	return cmd, nil
}

func (m *Memory) GetCommand(id string) (apitypes.MachineCommand, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	m.expireCommandsLocked(time.Now().UTC())
	cmd, ok := m.commands[id]
	if !ok {
		return apitypes.MachineCommand{}, fmt.Errorf("command not found")
	}
	return cmd, nil
}

func (m *Memory) ExpireCommands(now time.Time) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ensureCommandMaps()
	return m.expireCommandsLocked(now)
}

func (m *Memory) expireCommandsLocked(now time.Time) int {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	n := 0
	queuedCut := now.Add(-time.Duration(CommandQueuedTimeoutSec) * time.Second)
	runningCut := now.Add(-time.Duration(CommandRunningTimeoutSec) * time.Second)
	for id, cmd := range m.commands {
		switch cmd.Status {
		case apitypes.CommandStatusQueued:
			if cmd.CreatedAt.Before(queuedCut) {
				cmd.Status = apitypes.CommandStatusTimedOut
				cmd.ErrorMessage = "queued timeout"
				ft := now
				cmd.FinishedAt = &ft
				m.commands[id] = cmd
				n++
			}
		case apitypes.CommandStatusRunning:
			timeout := false
			if cmd.StartedAt != nil && cmd.StartedAt.Before(runningCut) {
				timeout = true
			}
			if cmd.LeaseUntil != nil && cmd.LeaseUntil.Before(now) {
				timeout = true
			}
			if timeout {
				cmd.Status = apitypes.CommandStatusTimedOut
				cmd.ErrorMessage = "running timeout"
				ft := now
				cmd.FinishedAt = &ft
				cmd.LeaseUntil = nil
				m.commands[id] = cmd
				n++
			}
		}
	}
	return n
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
	label = strings.TrimSpace(label)
	if len(label) > 120 {
		label = label[:120]
	}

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
