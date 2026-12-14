package store

import (
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type memorySkillSourceRow struct {
	Meta            apitypes.SkillSource
	EncVersion      int
	TokenNonce      string
	TokenCiphertext string
}

type memorySkillState struct {
	configVersion int64
	settings      apitypes.SkillSettings
	updatedAt     time.Time
	records       map[string]apitypes.SkillRecord
	assignments   map[string]apitypes.SkillAssignment
	sources       map[string]memorySkillSourceRow
	machineStatus map[string]apitypes.SkillMachineStatus
}

func newMemorySkillState() *memorySkillState {
	now := time.Now().UTC()
	def := apitypes.DefaultSkillSettings()
	def.ConfigVersion = 1
	def.UpdatedAt = now
	return &memorySkillState{
		configVersion: 1,
		settings:      def,
		updatedAt:     now,
		records:       make(map[string]apitypes.SkillRecord),
		assignments:   make(map[string]apitypes.SkillAssignment),
		sources:       make(map[string]memorySkillSourceRow),
		machineStatus: make(map[string]apitypes.SkillMachineStatus),
	}
}

var (
	memorySkillStatesMu sync.Mutex
	memorySkillStates   = make(map[*Memory]*memorySkillState)
)

func (m *Memory) skillState() *memorySkillState {
	memorySkillStatesMu.Lock()
	defer memorySkillStatesMu.Unlock()
	st, ok := memorySkillStates[m]
	if !ok {
		st = newMemorySkillState()
		memorySkillStates[m] = st
	}
	return st
}

func (st *memorySkillState) bumpVersionLocked(now time.Time) int64 {
	st.configVersion++
	st.settings.ConfigVersion = st.configVersion
	st.updatedAt = now
	return st.configVersion
}

func (m *Memory) GetSkillConfigVersion() int64 {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	return st.configVersion
}

func (m *Memory) GetSkillSettings() (apitypes.SkillSettings, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := cloneSkillSettings(st.settings)
	out.ConfigVersion = st.configVersion
	return out, nil
}

func (m *Memory) UpdateSkillSettings(in apitypes.SkillSettings) (apitypes.SkillSettings, int64, error) {
	norm, err := ValidateAndNormalizeSkillSettings(in)
	if err != nil {
		return apitypes.SkillSettings{}, 0, err
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	ver := st.bumpVersionLocked(now)
	norm.ConfigVersion = ver
	norm.UpdatedAt = now
	st.settings = cloneSkillSettings(norm)
	return cloneSkillSettings(norm), ver, nil
}

func (m *Memory) listSkillRecordsLocked(st *memorySkillState) []apitypes.SkillRecord {
	out := make([]apitypes.SkillRecord, 0, len(st.records))
	for _, r := range st.records {
		out = append(out, cloneSkillRecord(r))
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Slug != out[j].Slug {
			return out[i].Slug < out[j].Slug
		}
		return out[i].ID < out[j].ID
	})
	return out
}

func (m *Memory) listSkillAssignmentsLocked(st *memorySkillState) []apitypes.SkillAssignment {
	out := make([]apitypes.SkillAssignment, 0, len(st.assignments))
	for _, a := range st.assignments {
		out = append(out, a)
	}
	sort.Slice(out, func(i, j int) bool {
		ki := skillAssignmentCompositeKey(out[i].SkillID, out[i].MachineID, out[i].ClientID, out[i].TargetKey, out[i].Scope, out[i].ProjectID)
		kj := skillAssignmentCompositeKey(out[j].SkillID, out[j].MachineID, out[j].ClientID, out[j].TargetKey, out[j].Scope, out[j].ProjectID)
		return ki < kj
	})
	return out
}

func (m *Memory) listSkillSourcesLocked(st *memorySkillState) []apitypes.SkillSource {
	out := make([]apitypes.SkillSource, 0, len(st.sources))
	for _, row := range st.sources {
		out = append(out, cloneSkillSource(row.Meta))
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Name != out[j].Name {
			return out[i].Name < out[j].Name
		}
		return out[i].ID < out[j].ID
	})
	return out
}

func (m *Memory) deleteSkillMachineDataLocked(machineID string) {
	memorySkillStatesMu.Lock()
	st := memorySkillStates[m]
	memorySkillStatesMu.Unlock()
	if st == nil {
		return
	}
	delete(st.machineStatus, machineID)
	for id, a := range st.assignments {
		if a.MachineID == machineID {
			delete(st.assignments, id)
		}
	}
	for id, rec := range st.records {
		if rec.MachineID == machineID {
			delete(st.records, id)
		}
	}
}

func (m *Memory) listSkillMachinesLocked(st *memorySkillState) []apitypes.SkillMachineStatus {
	byID := make(map[string]*apitypes.SkillMachineStatus)
	for mid, mac := range m.machines {
		byID[mid] = &apitypes.SkillMachineStatus{
			MachineID:   mid,
			MachineName: firstNonEmptyStrStore(mac.MachineName, mid),
			Platform:    mac.Platform,
			Online:      mac.Online,
			SyncState:   apitypes.SkillSyncStatePending,
			Clients:     []apitypes.SkillClientStatus{},
			Conflicts:   []apitypes.SkillConflict{},
		}
	}
	for mid, ms := range st.machineStatus {
		base, ok := byID[mid]
		if !ok {
			continue
		}
		cp := cloneSkillMachineStatus(ms)
		cp.MachineID = mid
		cp.MachineName = firstNonEmptyStrStore(base.MachineName, cp.MachineName, mid)
		cp.Platform = firstNonEmptyStrStore(base.Platform, cp.Platform)
		cp.Online = base.Online
		byID[mid] = &cp
	}
	out := make([]apitypes.SkillMachineStatus, 0, len(byID))
	for _, ms := range byID {
		out = append(out, *ms)
	}
	sortSkillMachines(out)
	return out
}

func (m *Memory) GetSkillConfigSnapshot() (apitypes.SkillConfigSnapshot, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	settings := cloneSkillSettings(st.settings)
	settings.ConfigVersion = st.configVersion
	return apitypes.SkillConfigSnapshot{
		Version:     st.configVersion,
		Settings:    settings,
		Skills:      m.listSkillRecordsLocked(st),
		Assignments: m.listSkillAssignmentsLocked(st),
		Sources:     m.listSkillSourcesLocked(st),
		Machines:    m.listSkillMachinesLocked(st),
		UpdatedAt:   st.updatedAt,
	}, nil
}

func (m *Memory) ListSkillRecords() ([]apitypes.SkillRecord, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.listSkillRecordsLocked(st), nil
}

func (m *Memory) GetSkillRecord(id string) (apitypes.SkillRecord, error) {
	rid := strings.TrimSpace(id)
	if rid == "" {
		return apitypes.SkillRecord{}, skillInvalidErr("skill id required")
	}
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	rec, ok := st.records[rid]
	if !ok {
		return apitypes.SkillRecord{}, skillNotFoundErr("skill %q not found", rid)
	}
	return cloneSkillRecord(rec), nil
}

func upsertSkillRecordMemLocked(st *memorySkillState, rec apitypes.SkillRecord, now time.Time) (apitypes.SkillRecord, bool, error) {
	for id, existing := range st.records {
		if id != rec.ID &&
			existing.Scope == rec.Scope &&
			existing.MachineID == rec.MachineID &&
			existing.ProjectID == rec.ProjectID &&
			existing.Slug == rec.Slug {
			return apitypes.SkillRecord{}, false, skillConflictErr("skill slug %q already exists in scope %q (id=%s)", rec.Slug, rec.Scope, id)
		}
	}
	prev, existed := st.records[rec.ID]
	if existed && !prev.CreatedAt.IsZero() {
		rec.CreatedAt = prev.CreatedAt
	} else if rec.CreatedAt.IsZero() {
		rec.CreatedAt = now
	}
	rec.UpdatedAt = now
	st.records[rec.ID] = cloneSkillRecord(rec)
	return cloneSkillRecord(rec), existed, nil
}

func (m *Memory) UpsertSkillRecord(in apitypes.SkillRecord) (apitypes.SkillRecord, int64, error) {
	rec, err := ValidateAndNormalizeSkillRecord(in)
	if err != nil {
		return apitypes.SkillRecord{}, 0, err
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	saved, _, err := upsertSkillRecordMemLocked(st, rec, now)
	if err != nil {
		return apitypes.SkillRecord{}, 0, err
	}
	ver := st.bumpVersionLocked(now)
	return saved, ver, nil
}

func (m *Memory) DeleteSkillRecord(id string) (int64, error) {
	rid := strings.TrimSpace(id)
	if rid == "" {
		return 0, skillInvalidErr("skill id required")
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := st.records[rid]; !ok {
		return 0, skillNotFoundErr("skill %q not found", rid)
	}
	delete(st.records, rid)
	for aid, a := range st.assignments {
		if a.SkillID == rid {
			delete(st.assignments, aid)
		}
	}
	ver := st.bumpVersionLocked(now)
	return ver, nil
}

func (m *Memory) ListSkillAssignments() ([]apitypes.SkillAssignment, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.listSkillAssignmentsLocked(st), nil
}

func upsertSkillAssignmentMemLocked(st *memorySkillState, a apitypes.SkillAssignment, now time.Time) apitypes.SkillAssignment {
	clearOverrides := a.MachineID == "" && a.ClearMachineOverrides
	a.ClearMachineOverrides = false
	if clearOverrides {
		for existingID, existing := range st.assignments {
			if existing.MachineID != "" &&
				existing.SkillID == a.SkillID &&
				existing.ClientID == a.ClientID &&
				existing.TargetKey == a.TargetKey &&
				existing.Scope == a.Scope &&
				existing.ProjectID == a.ProjectID {
				delete(st.assignments, existingID)
			}
		}
	}
	targetKey := skillAssignmentCompositeKey(a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID)
	for existingID, existing := range st.assignments {
		if skillAssignmentCompositeKey(existing.SkillID, existing.MachineID, existing.ClientID, existing.TargetKey, existing.Scope, existing.ProjectID) == targetKey {
			a.ID = existingID
			break
		}
	}
	a.UpdatedAt = now
	st.assignments[a.ID] = a
	return a
}

func (m *Memory) UpsertSkillAssignment(in apitypes.SkillAssignment) (apitypes.SkillAssignment, int64, error) {
	a, err := ValidateAndNormalizeSkillAssignment(in)
	if err != nil {
		return apitypes.SkillAssignment{}, 0, err
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	saved := upsertSkillAssignmentMemLocked(st, a, now)
	ver := st.bumpVersionLocked(now)
	return saved, ver, nil
}

func (m *Memory) BatchUpsertSkillAssignments(items []apitypes.SkillAssignment) (int64, error) {
	st := m.skillState()
	if len(items) == 0 {
		m.mu.RLock()
		ver := st.configVersion
		m.mu.RUnlock()
		return ver, nil
	}
	normItems := make([]apitypes.SkillAssignment, 0, len(items))
	for _, raw := range items {
		a, err := ValidateAndNormalizeSkillAssignment(raw)
		if err != nil {
			return 0, err
		}
		normItems = append(normItems, a)
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, a := range normItems {
		upsertSkillAssignmentMemLocked(st, a, now)
	}
	return st.bumpVersionLocked(now), nil
}

func (m *Memory) DeleteSkillAssignment(id string) (int64, error) {
	aid := strings.TrimSpace(id)
	if aid == "" {
		return 0, skillInvalidErr("assignment id required")
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := st.assignments[aid]; !ok {
		return 0, skillNotFoundErr("assignment %q not found", aid)
	}
	delete(st.assignments, aid)
	return st.bumpVersionLocked(now), nil
}

func (m *Memory) DeleteSkillAssignmentByKey(skillID, machineID, clientID, targetKey, scope, projectID string) (int64, error) {
	norm, err := ValidateAndNormalizeSkillAssignment(apitypes.SkillAssignment{
		SkillID:   skillID,
		MachineID: machineID,
		ClientID:  clientID,
		TargetKey: targetKey,
		Scope:     scope,
		ProjectID: projectID,
	})
	if err != nil {
		return 0, err
	}
	wantKey := skillAssignmentCompositeKey(norm.SkillID, norm.MachineID, norm.ClientID, norm.TargetKey, norm.Scope, norm.ProjectID)
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	for id, a := range st.assignments {
		if skillAssignmentCompositeKey(a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID) == wantKey {
			delete(st.assignments, id)
			return st.bumpVersionLocked(now), nil
		}
	}
	return 0, skillNotFoundErr("assignment not found")
}

func (m *Memory) ListSkillSources() ([]apitypes.SkillSource, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.listSkillSourcesLocked(st), nil
}

func (m *Memory) GetSkillSource(id string) (apitypes.SkillSource, error) {
	sid := strings.ToLower(strings.TrimSpace(id))
	if sid == "" {
		return apitypes.SkillSource{}, skillInvalidErr("source id required")
	}
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	row, ok := st.sources[sid]
	if !ok {
		return apitypes.SkillSource{}, skillNotFoundErr("skill source %q not found", sid)
	}
	return cloneSkillSource(row.Meta), nil
}

func (m *Memory) UpsertSkillSource(in apitypes.SkillSource, secretToken *string) (apitypes.SkillSource, int64, error) {
	src, err := ValidateAndNormalizeSkillSource(in)
	if err != nil {
		return apitypes.SkillSource{}, 0, err
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()

	var encVersion int
	var tokenNonce, tokenCiphertext string
	updateToken := secretToken != nil
	if updateToken {
		tokVal := strings.TrimSpace(*secretToken)
		if tokVal != "" {
			if src.AuthType == apitypes.SkillSourceAuthNone {
				src.AuthType = apitypes.SkillSourceAuthToken
			}
			masterKey, kerr := m.getMCPMasterKeyLocked()
			if kerr != nil {
				return apitypes.SkillSource{}, 0, kerr
			}
			nonce, ct, eerr := EncryptMCPSecret(masterKey, skillSourceTokenAAD(src.ID), tokVal)
			if eerr != nil {
				return apitypes.SkillSource{}, 0, eerr
			}
			encVersion = mcpEncVersionV1
			tokenNonce = nonce
			tokenCiphertext = ct
		}
	}

	if prev, ok := st.sources[src.ID]; ok {
		if !prev.Meta.CreatedAt.IsZero() {
			src.CreatedAt = prev.Meta.CreatedAt
		}
		if !updateToken {
			encVersion = prev.EncVersion
			tokenNonce = prev.TokenNonce
			tokenCiphertext = prev.TokenCiphertext
		}
	}
	if src.CreatedAt.IsZero() {
		src.CreatedAt = now
	}
	src.UpdatedAt = now
	st.sources[src.ID] = memorySkillSourceRow{
		Meta:            cloneSkillSource(src),
		EncVersion:      encVersion,
		TokenNonce:      tokenNonce,
		TokenCiphertext: tokenCiphertext,
	}
	ver := st.bumpVersionLocked(now)
	return cloneSkillSource(src), ver, nil
}

func (m *Memory) DeleteSkillSource(id string) (int64, error) {
	sid := strings.ToLower(strings.TrimSpace(id))
	if sid == "" {
		return 0, skillInvalidErr("source id required")
	}
	st := m.skillState()
	now := time.Now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := st.sources[sid]; !ok {
		return 0, skillNotFoundErr("skill source %q not found", sid)
	}
	delete(st.sources, sid)
	return st.bumpVersionLocked(now), nil
}

func (m *Memory) ResolveSkillSourceToken(sourceID, machineID string) (string, error) {
	sid := strings.ToLower(strings.TrimSpace(sourceID))
	if sid == "" {
		return "", nil
	}
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	row, ok := st.sources[sid]
	if !ok {
		return "", skillNotFoundErr("skill source %q not found", sid)
	}
	if row.TokenNonce != "" && row.TokenCiphertext != "" {
		key, kerr := m.getMCPMasterKeyLocked()
		if kerr != nil {
			return "", kerr
		}
		return DecryptMCPSecret(key, skillSourceTokenAAD(sid), row.TokenNonce, row.TokenCiphertext)
	}
	secretName := strings.TrimSpace(row.Meta.SecretName)
	if secretName == "" {
		return "", nil
	}
	scopes := []string{apitypes.MCPScopeGlobal}
	if mid := strings.TrimSpace(machineID); mid != "" {
		scopes = []string{"machine:" + mid, apitypes.MCPScopeGlobal}
	}
	for _, sc := range scopes {
		if sec, exists := m.mcp.secrets[mcpSecretMapKey(sc, secretName)]; exists {
			key, kerr := m.getMCPMasterKeyLocked()
			if kerr != nil {
				return "", kerr
			}
			return DecryptMCPSecret(key, mcpSecretAAD(sc, secretName), sec.Nonce, sec.Ciphertext)
		}
	}
	return "", nil
}

func (m *Memory) BuildSkillSyncEnvelope(machineID string) (apitypes.SkillConfigSyncEnvelope, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.SkillConfigSyncEnvelope{}, skillInvalidErr("machine_id required")
	}
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()

	settings := cloneSkillSettings(st.settings)
	settings.ConfigVersion = st.configVersion

	allRecords := m.listSkillRecordsLocked(st)
	records := make([]apitypes.SkillRecord, 0, len(allRecords))
	for _, rec := range allRecords {
		if rec.Scope == apitypes.SkillScopeDeviceLocal && rec.MachineID != mid {
			continue
		}
		records = append(records, rec)
	}

	allAssignments := m.listSkillAssignmentsLocked(st)
	assignments := make([]apitypes.SkillAssignment, 0, len(allAssignments))
	for _, a := range allAssignments {
		if a.MachineID != "" && a.MachineID != "*" && a.MachineID != mid {
			continue
		}
		assignments = append(assignments, a)
	}

	sources := m.listSkillSourcesLocked(st)
	resolvedSecrets := make(map[string]string)
	var masterKey []byte
	ensureKey := func() ([]byte, error) {
		if len(masterKey) == 32 {
			return masterKey, nil
		}
		var kerr error
		masterKey, kerr = m.getMCPMasterKeyLocked()
		return masterKey, kerr
	}

	secretNamesNeeded := make(map[string]struct{})
	for _, src := range sources {
		if !src.Enabled {
			continue
		}
		row := st.sources[src.ID]
		if row.TokenNonce != "" && row.TokenCiphertext != "" {
			key, kerr := ensureKey()
			if kerr != nil {
				return apitypes.SkillConfigSyncEnvelope{}, kerr
			}
			plain, derr := DecryptMCPSecret(key, skillSourceTokenAAD(src.ID), row.TokenNonce, row.TokenCiphertext)
			if derr != nil {
				return apitypes.SkillConfigSyncEnvelope{}, derr
			}
			resolvedSecrets["skill_source:"+src.ID] = plain
			if src.SecretName != "" {
				resolvedSecrets[src.SecretName] = plain
			}
		} else if src.SecretName != "" {
			secretNamesNeeded[src.SecretName] = struct{}{}
		}
	}
	if len(secretNamesNeeded) > 0 {
		for _, sc := range []string{apitypes.MCPScopeGlobal, "machine:" + mid} {
			for name := range secretNamesNeeded {
				if sec, exists := m.mcp.secrets[mcpSecretMapKey(sc, name)]; exists {
					key, kerr := ensureKey()
					if kerr != nil {
						return apitypes.SkillConfigSyncEnvelope{}, kerr
					}
					plain, derr := DecryptMCPSecret(key, mcpSecretAAD(sc, name), sec.Nonce, sec.Ciphertext)
					if derr != nil {
						return apitypes.SkillConfigSyncEnvelope{}, derr
					}
					resolvedSecrets[name] = plain
				}
			}
		}
	}
	if len(resolvedSecrets) == 0 {
		resolvedSecrets = nil
	}

	var projectRoots map[string]string
	if ov, ok := m.mcp.deviceOverrides[mid]; ok && len(ov.ProjectRoots) > 0 {
		projectRoots = cloneStringMap(ov.ProjectRoots)
	}

	env := apitypes.SkillConfigSyncEnvelope{
		Version:         st.configVersion,
		MachineID:       mid,
		GeneratedAt:     time.Now().UTC(),
		Settings:        settings,
		Skills:          records,
		Assignments:     assignments,
		Sources:         sources,
		ProjectRoots:    projectRoots,
		ResolvedSecrets: resolvedSecrets,
	}
	env.ConfigHash = ComputeSkillConfigHash(env)
	return env, nil
}

func (m *Memory) CommitSkillImport(req apitypes.SkillImportCommitRequest) (apitypes.SkillImportCommitResponse, error) {
	mid := strings.TrimSpace(req.MachineID)
	type preparedItem struct {
		resultIdx   int
		candidateID string
		record      apitypes.SkillRecord
		assignments []apitypes.SkillAssignment
		overwrite   bool
		warnings    []string
	}

	now := time.Now().UTC()
	res := apitypes.SkillImportCommitResponse{
		OK:    true,
		Items: make([]apitypes.SkillImportItemResult, len(req.Items)),
	}
	prepared := make([]preparedItem, 0, len(req.Items))

	for i, raw := range req.Items {
		rec := raw.Record
		if rec.BundleSHA256 == "" && strings.TrimSpace(raw.BundleSHA256) != "" {
			rec.BundleSHA256 = raw.BundleSHA256
		}
		if rec.Scope == apitypes.SkillScopeDeviceLocal && rec.MachineID == "" {
			rec.MachineID = mid
		}
		if rec.Origin.Kind == "" {
			rec.Origin.Kind = apitypes.SkillSourceKindScanImport
		}
		normRec, err := ValidateAndNormalizeSkillRecord(rec)
		if err != nil {
			slug := strings.TrimSpace(raw.Record.Slug)
			res.Failed++
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("skill %q validation failed: %v", slug, err))
			res.Items[i] = apitypes.SkillImportItemResult{
				CandidateID: raw.CandidateID,
				Slug:        slug,
				Scope:       strings.TrimSpace(raw.Record.Scope),
				Status:      apitypes.SkillImportItemStatusFailed,
				Reason:      err.Error(),
			}
			continue
		}
		var itemWarnings []string
		normAsgs := make([]apitypes.SkillAssignment, 0, len(raw.Assignments))
		for _, a := range raw.Assignments {
			if strings.TrimSpace(a.SkillID) == "" {
				a.SkillID = normRec.ID
			}
			switch normRec.Scope {
			case apitypes.SkillScopeDeviceLocal:
				if m := strings.TrimSpace(a.MachineID); m == "" || m == "*" {
					a.MachineID = normRec.MachineID
				}
			case apitypes.SkillScopeGlobal, apitypes.SkillScopeProject:
				if mid != "" && strings.TrimSpace(a.MachineID) == mid {
					a.MachineID = ""
				}
			}
			normA, aerr := ValidateAndNormalizeSkillAssignment(a)
			if aerr != nil {
				w := fmt.Sprintf("跳过 %s 的代理分配（%s）：%v", normRec.Slug, a.ClientID, aerr)
				itemWarnings = append(itemWarnings, w)
				res.Warnings = append(res.Warnings, w)
				continue
			}
			normAsgs = append(normAsgs, normA)
		}
		prepared = append(prepared, preparedItem{
			resultIdx:   i,
			candidateID: raw.CandidateID,
			record:      normRec,
			assignments: normAsgs,
			overwrite:   raw.Overwrite,
			warnings:    itemWarnings,
		})
	}

	st := m.skillState()

	m.mu.Lock()
	defer m.mu.Unlock()
	mutated := false
	for _, item := range prepared {
		existingID := ""
		for id, ex := range st.records {
			if ex.Scope == item.record.Scope &&
				ex.MachineID == item.record.MachineID &&
				ex.ProjectID == item.record.ProjectID &&
				ex.Slug == item.record.Slug {
				existingID = id
				break
			}
		}
		if existingID == "" {
			if ex, ok := st.records[item.record.ID]; ok {
				if ex.Scope == item.record.Scope &&
					ex.MachineID == item.record.MachineID &&
					ex.ProjectID == item.record.ProjectID {
					existingID = item.record.ID
				} else {
					item.record.ID = DefaultSkillRecordID(item.record.Scope, item.record.MachineID, item.record.ProjectID, item.record.Slug)
				}
			}
		}
		if existingID != "" && !item.overwrite {
			res.Skipped++
			res.Conflict++
			reason := fmt.Sprintf("中心库已存在同名技能 %s（%s），已按策略跳过", item.record.Slug, item.record.Scope)
			res.Warnings = append(res.Warnings, reason)
			res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
				CandidateID: item.candidateID,
				Slug:        item.record.Slug,
				SkillID:     existingID,
				Scope:       item.record.Scope,
				Status:      apitypes.SkillImportItemStatusConflict,
				Reason:      reason,
				Warnings:    item.warnings,
			}
			continue
		}
		if existingID != "" && existingID != item.record.ID {
			item.record.ID = existingID
		}
		saved, wasUpdate, uerr := upsertSkillRecordMemLocked(st, item.record, now)
		if uerr != nil {
			status := apitypes.SkillImportItemStatusFailed
			if errors.Is(uerr, ErrSkillConflict) {
				status = apitypes.SkillImportItemStatusConflict
				res.Conflict++
			} else {
				res.Failed++
			}
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("skill %s (%s): %v", item.record.Slug, item.record.Scope, uerr))
			res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
				CandidateID: item.candidateID,
				Slug:        item.record.Slug,
				Scope:       item.record.Scope,
				Status:      status,
				Reason:      uerr.Error(),
				Warnings:    item.warnings,
			}
			continue
		}
		itemStatus := apitypes.SkillImportItemStatusCreated
		if wasUpdate {
			res.Updated++
			itemStatus = apitypes.SkillImportItemStatusUpdated
		} else {
			res.Created++
		}
		res.ImportedIDs = append(res.ImportedIDs, saved.ID)
		for _, a := range item.assignments {
			a.SkillID = saved.ID
			a.ID = deterministicSkillAssignmentID(a.SkillID, a.MachineID, a.ClientID, a.TargetKey, a.Scope, a.ProjectID)
			upsertSkillAssignmentMemLocked(st, a, now)
		}
		res.Items[item.resultIdx] = apitypes.SkillImportItemResult{
			CandidateID: item.candidateID,
			Slug:        saved.Slug,
			SkillID:     saved.ID,
			Scope:       saved.Scope,
			Status:      itemStatus,
			Warnings:    item.warnings,
		}
		mutated = true
	}
	if mutated {
		res.ConfigVersion = st.bumpVersionLocked(now)
	} else {
		res.ConfigVersion = st.configVersion
	}
	return res, nil
}

func (m *Memory) ApplySkillReport(req apitypes.SkillReportRequest) (int64, error) {
	mid := strings.TrimSpace(req.MachineID)
	if mid == "" {
		mid = strings.TrimSpace(req.Status.MachineID)
	}
	if mid == "" {
		return 0, skillInvalidErr("machine_id required")
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}

	status := cloneSkillMachineStatus(req.Status)
	status.MachineID = mid
	if strings.TrimSpace(status.MachineName) == "" {
		status.MachineName = strings.TrimSpace(req.MachineName)
	}
	if strings.TrimSpace(status.Platform) == "" {
		status.Platform = strings.TrimSpace(req.Platform)
	}
	status.Online = true
	if status.UpdatedAt.IsZero() {
		status.UpdatedAt = now
	}
	if status.ConflictCount == 0 && len(status.Conflicts) > 0 {
		status.ConflictCount = len(status.Conflicts)
	}
	if strings.TrimSpace(status.SyncState) == "" {
		if status.ConflictCount > 0 {
			status.SyncState = apitypes.SkillSyncStateConflict
		} else if status.LastError != "" {
			status.SyncState = apitypes.SkillSyncStateError
		} else {
			status.SyncState = apitypes.SkillSyncStateSynced
		}
	}

	st := m.skillState()
	m.mu.Lock()
	defer m.mu.Unlock()

	mName := strings.TrimSpace(status.MachineName)
	plat := strings.TrimSpace(status.Platform)
	if plat == "" {
		plat = "linux"
	}
	if prev, ok := m.machines[mid]; ok {
		if m.nameLocked[mid] && prev.MachineName != "" {
			mName = prev.MachineName
		} else if mName == "" {
			mName = prev.MachineName
		}
		prev.Online = true
		prev.LastSeenAt = now
		if prev.Platform == "" {
			prev.Platform = plat
		}
		m.machines[mid] = prev
	} else {
		if mName == "" {
			mName = mid
		}
		m.machines[mid] = apitypes.Machine{
			MachineID:   mid,
			MachineName: mName,
			Platform:    plat,
			Online:      true,
			LastSeenAt:  now,
		}
	}
	status.MachineName = mName
	status.Platform = plat
	st.machineStatus[mid] = cloneSkillMachineStatus(status)
	return st.configVersion, nil
}

func (m *Memory) ListSkillMachines() (apitypes.SkillMachinesOverviewResponse, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	return apitypes.SkillMachinesOverviewResponse{
		ConfigVersion: st.configVersion,
		Machines:      m.listSkillMachinesLocked(st),
	}, nil
}

func (m *Memory) GetSkillMachineStatus(machineID string) (apitypes.SkillMachineStatus, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.SkillMachineStatus{}, skillInvalidErr("machine_id required")
	}
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()

	mac, foundMachine := m.machines[mid]
	ms, foundStatus := st.machineStatus[mid]
	if !foundMachine {
		return apitypes.SkillMachineStatus{}, skillNotFoundErr("machine %q not found", mid)
	}
	if !foundStatus {
		return apitypes.SkillMachineStatus{
			MachineID:   mid,
			MachineName: firstNonEmptyStrStore(mac.MachineName, mid),
			Platform:    mac.Platform,
			Online:      mac.Online,
			SyncState:   apitypes.SkillSyncStatePending,
			Clients:     []apitypes.SkillClientStatus{},
			Conflicts:   []apitypes.SkillConflict{},
		}, nil
	}
	out := cloneSkillMachineStatus(ms)
	out.MachineID = mid
	if foundMachine {
		out.MachineName = firstNonEmptyStrStore(mac.MachineName, out.MachineName, mid)
		out.Platform = firstNonEmptyStrStore(mac.Platform, out.Platform)
		out.Online = mac.Online
	} else {
		out.MachineName = firstNonEmptyStrStore(out.MachineName, mid)
	}
	return out, nil
}

func (m *Memory) ListReferencedSkillBundleSHAs() (map[string]struct{}, error) {
	st := m.skillState()
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make(map[string]struct{})
	for _, rec := range st.records {
		sha := strings.ToLower(strings.TrimSpace(rec.BundleSHA256))
		if sha != "" {
			out[sha] = struct{}{}
		}
	}
	return out, nil
}
