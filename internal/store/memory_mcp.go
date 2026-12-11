package store

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/internal/mcp"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

type memoryMCPSecretRow struct {
	Scope       string
	Name        string
	Description string
	MaskedHint  string
	EncVersion  int
	Nonce       string
	Ciphertext  string
	UpdatedAt   time.Time
}

type memoryMCPEntryTokenRow struct {
	Meta            apitypes.MCPEntryToken
	TokenHash       string
	EncVersion      int
	TokenNonce      string
	TokenCiphertext string
}

type memoryMCPToolOverrideKey struct {
	ServiceID        string
	OriginalToolName string
	ScopeType        string
	ScopeID          string
}

type memoryMCPMachineStatus struct {
	HasSummary     bool
	Summary        apitypes.MCPMachineSummary
	Upstreams      []apitypes.MCPUpstreamRuntime
	ActiveSessions []apitypes.MCPActiveSession
	ClientStatuses []apitypes.MCPClientSetupStatus
	UpdatedAt      time.Time
}

type memoryMCPState struct {
	masterKey       []byte
	configVersion   int64
	settings        apitypes.MCPGatewaySettings
	updatedAt       time.Time
	upstreams       map[string]apitypes.MCPUpstreamTemplate // key = scope + "\x00" + upstream_id
	projects        map[string]apitypes.MCPProject          // metadata + disabled_tools
	deviceOverrides map[string]apitypes.MCPDeviceOverride
	secrets         map[string]memoryMCPSecretRow // key = scope + "\x00" + name
	entryTokens     map[string]memoryMCPEntryTokenRow
	toolOverrides   map[memoryMCPToolOverrideKey]apitypes.MCPToolOverride
	machineStatus   map[string]*memoryMCPMachineStatus
	calls           map[string]apitypes.MCPCallSummary
}

func newMemoryMCPState() *memoryMCPState {
	now := time.Now().UTC()
	def := apitypes.DefaultMCPGatewaySettings()
	def.UpdatedAt = now
	return &memoryMCPState{
		configVersion:   1,
		settings:        def,
		updatedAt:       now,
		upstreams:       make(map[string]apitypes.MCPUpstreamTemplate),
		projects:        make(map[string]apitypes.MCPProject),
		deviceOverrides: make(map[string]apitypes.MCPDeviceOverride),
		secrets:         make(map[string]memoryMCPSecretRow),
		entryTokens:     make(map[string]memoryMCPEntryTokenRow),
		toolOverrides:   make(map[memoryMCPToolOverrideKey]apitypes.MCPToolOverride),
		machineStatus:   make(map[string]*memoryMCPMachineStatus),
		calls:           make(map[string]apitypes.MCPCallSummary),
	}
}

func mcpUpstreamMapKey(scope, upstreamID string) string {
	return scope + "\x00" + upstreamID
}

func mcpSecretMapKey(scope, name string) string {
	return scope + "\x00" + name
}

func (m *Memory) SetMCPSecretKey(ikm string) {
	key, err := DeriveMCPMasterKey(ikm)
	m.mu.Lock()
	defer m.mu.Unlock()
	if err != nil {
		m.mcp.masterKey = nil
		return
	}
	m.mcp.masterKey = key
}

// HasMCPSecretKey 返回当前内存存储是否已配置有效的 MCP 加密主密钥。
func (m *Memory) HasMCPSecretKey() bool {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return len(m.mcp.masterKey) == 32
}

func (m *Memory) getMCPMasterKeyLocked() ([]byte, error) {
	if len(m.mcp.masterKey) != 32 {
		return nil, ErrMCPSecretKeyNotSet
	}
	cp := make([]byte, 32)
	copy(cp, m.mcp.masterKey)
	return cp, nil
}

func (m *Memory) bumpMCPVersionLocked(now time.Time) int64 {
	m.mcp.configVersion++
	m.mcp.updatedAt = now
	return m.mcp.configVersion
}

func (m *Memory) mergeMCPMachineSummaryLocked(machineID string, summary apitypes.MCPMachineSummary, now time.Time) {
	if strings.TrimSpace(machineID) == "" {
		return
	}
	if summary.UpdatedAt.IsZero() {
		summary.UpdatedAt = now
	}
	st := m.mcp.machineStatus[machineID]
	if st == nil {
		st = &memoryMCPMachineStatus{}
		m.mcp.machineStatus[machineID] = st
	}
	st.HasSummary = true
	st.Summary = summary
	st.UpdatedAt = now
}

func (m *Memory) deleteMCPMachineDataLocked(machineID string) {
	delete(m.mcp.deviceOverrides, machineID)
	delete(m.mcp.machineStatus, machineID)
	for cid, call := range m.mcp.calls {
		if call.MachineID == machineID {
			delete(m.mcp.calls, cid)
		}
	}
	machineScope := "machine:" + machineID
	for k, sec := range m.mcp.secrets {
		if sec.Scope == machineScope {
			delete(m.mcp.secrets, k)
		}
	}
	for tid, row := range m.mcp.entryTokens {
		if row.Meta.MachineID == machineID {
			delete(m.mcp.entryTokens, tid)
		}
	}
}

func (m *Memory) pruneExpiredMCPCallsLocked(now time.Time) {
	days := m.mcp.settings.CallLogRetentionDays
	if days <= 0 {
		days = apitypes.MCPDefaultCallLogRetentionDays
	}
	cut := now.UTC().Add(-time.Duration(days) * 24 * time.Hour)
	for cid, call := range m.mcp.calls {
		if call.OccurredAt.Before(cut) {
			delete(m.mcp.calls, cid)
		}
	}
}

func (m *Memory) listMCPUpstreamsLocked(scope string) []apitypes.MCPUpstreamTemplate {
	out := make([]apitypes.MCPUpstreamTemplate, 0)
	for _, u := range m.mcp.upstreams {
		if u.Scope == scope {
			out = append(out, cloneMCPUpstreamTemplate(u))
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

func (m *Memory) listMCPProjectsLocked() []apitypes.MCPProject {
	out := make([]apitypes.MCPProject, 0, len(m.mcp.projects))
	for _, p := range m.mcp.projects {
		cp := p
		cp.DisabledTools = cloneStringSlice(p.DisabledTools)
		cp.Upstreams = m.listMCPUpstreamsLocked(p.ID)
		out = append(out, cp)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

func (m *Memory) listMCPEntryTokensMetaLocked() []apitypes.MCPEntryToken {
	out := make([]apitypes.MCPEntryToken, 0, len(m.mcp.entryTokens))
	for _, row := range m.mcp.entryTokens {
		tok := row.Meta
		tok.Token = ""
		out = append(out, tok)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].IsDefault != out[j].IsDefault {
			return out[i].IsDefault
		}
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.Before(out[j].CreatedAt)
		}
		return out[i].ID < out[j].ID
	})
	return out
}

func (m *Memory) listMCPToolOverridesLocked(serviceID string) []apitypes.MCPToolOverride {
	sid := strings.TrimSpace(serviceID)
	out := make([]apitypes.MCPToolOverride, 0)
	for _, o := range m.mcp.toolOverrides {
		if sid != "" && o.ServiceID != sid {
			continue
		}
		out = append(out, o)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].ServiceID != out[j].ServiceID {
			return out[i].ServiceID < out[j].ServiceID
		}
		if out[i].OriginalToolName != out[j].OriginalToolName {
			return out[i].OriginalToolName < out[j].OriginalToolName
		}
		if out[i].ScopeType != out[j].ScopeType {
			return out[i].ScopeType < out[j].ScopeType
		}
		return out[i].ScopeID < out[j].ScopeID
	})
	return out
}

func (m *Memory) listMCPSecretsMetaLocked(scope string) []apitypes.MCPSecretMeta {
	out := make([]apitypes.MCPSecretMeta, 0)
	for _, row := range m.mcp.secrets {
		if scope != "" && row.Scope != scope {
			continue
		}
		out = append(out, apitypes.MCPSecretMeta{
			Name:        row.Name,
			Scope:       row.Scope,
			Description: row.Description,
			MaskedHint:  row.MaskedHint,
			HasValue:    true,
			UpdatedAt:   row.UpdatedAt,
		})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Scope != out[j].Scope {
			return out[i].Scope < out[j].Scope
		}
		return out[i].Name < out[j].Name
	})
	return out
}

func (m *Memory) globalEntryTokenCountLocked() int {
	n := 0
	for _, row := range m.mcp.entryTokens {
		if row.Meta.MachineID == "" {
			n++
		}
	}
	return n
}

func (m *Memory) createEntryTokenLocked(masterKey []byte, req apitypes.MCPEntryTokenUpsertRequest, isDefault bool, now time.Time) (apitypes.MCPEntryToken, error) {
	name := strings.TrimSpace(req.Name)
	if name == "" {
		if isDefault {
			name = "default"
		} else {
			return apitypes.MCPEntryToken{}, mcpInvalidErr("token name required")
		}
	}
	id, err := newMCPEntryTokenID()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	rawToken, tokenHash, tokenSuffix, err := GenerateMCPEntryToken()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	nonce, ct, err := EncryptMCPSecret(masterKey, mcpEntryTokenAAD(id), rawToken)
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	meta := apitypes.MCPEntryToken{
		ID:          id,
		Name:        name,
		TokenSuffix: tokenSuffix,
		Agent:       strings.ToLower(strings.TrimSpace(req.Agent)),
		ClientKind:  strings.ToLower(strings.TrimSpace(req.ClientKind)),
		Color:       strings.TrimSpace(req.Color),
		MachineID:   strings.TrimSpace(req.MachineID),
		IsDefault:   isDefault,
		CreatedAt:   now,
		UpdatedAt:   now,
	}
	m.mcp.entryTokens[id] = memoryMCPEntryTokenRow{
		Meta:            meta,
		TokenHash:       tokenHash,
		EncVersion:      mcpEncVersionV1,
		TokenNonce:      nonce,
		TokenCiphertext: ct,
	}
	out := meta
	out.Token = rawToken
	return out, nil
}

func (m *Memory) GetMCPConfigVersion() int64 {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if m.mcp.configVersion <= 0 {
		return 1
	}
	return m.mcp.configVersion
}

func (m *Memory) GetMCPConfigSnapshot() (apitypes.MCPConfigSnapshot, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	overrides := make([]apitypes.MCPDeviceOverride, 0, len(m.mcp.deviceOverrides))
	for _, o := range m.mcp.deviceOverrides {
		overrides = append(overrides, cloneMCPDeviceOverride(o))
	}
	sort.Slice(overrides, func(i, j int) bool { return overrides[i].MachineID < overrides[j].MachineID })
	return apitypes.MCPConfigSnapshot{
		Version:         m.mcp.configVersion,
		Settings:        m.mcp.settings,
		Upstreams:       m.listMCPUpstreamsLocked(apitypes.MCPScopeGlobal),
		Projects:        m.listMCPProjectsLocked(),
		DeviceOverrides: overrides,
		EntryTokens:     m.listMCPEntryTokensMetaLocked(),
		ToolOverrides:   m.listMCPToolOverridesLocked(""),
		Secrets:         m.listMCPSecretsMetaLocked(""),
		UpdatedAt:       m.mcp.updatedAt,
	}, nil
}

func (m *Memory) UpdateMCPSettings(in apitypes.MCPGatewaySettings) (apitypes.MCPGatewaySettings, int64, error) {
	norm, err := ValidateAndNormalizeMCPSettings(in)
	if err != nil {
		return apitypes.MCPGatewaySettings{}, 0, err
	}
	now := time.Now().UTC()
	norm.UpdatedAt = now
	m.mu.Lock()
	defer m.mu.Unlock()
	m.mcp.settings = norm
	if norm.DefaultEnabled && m.globalEntryTokenCountLocked() == 0 {
		if masterKey, kerr := m.getMCPMasterKeyLocked(); kerr == nil {
			if _, cerr := m.createEntryTokenLocked(masterKey, apitypes.MCPEntryTokenUpsertRequest{Name: "default"}, true, now); cerr != nil {
				return apitypes.MCPGatewaySettings{}, 0, cerr
			}
		}
	}
	ver := m.bumpMCPVersionLocked(now)
	return norm, ver, nil
}

func (m *Memory) UpsertMCPUpstream(in apitypes.MCPUpstreamTemplate) (apitypes.MCPUpstreamTemplate, int64, error) {
	u, err := ValidateAndNormalizeMCPUpstream(in, "")
	if err != nil {
		return apitypes.MCPUpstreamTemplate{}, 0, err
	}
	now := time.Now().UTC()
	u.UpdatedAt = now
	m.mu.Lock()
	defer m.mu.Unlock()
	if u.Scope != apitypes.MCPScopeGlobal {
		if _, ok := m.mcp.projects[u.Scope]; !ok {
			return apitypes.MCPUpstreamTemplate{}, 0, mcpNotFoundErr("project %q not found", u.Scope)
		}
	}
	m.mcp.upstreams[mcpUpstreamMapKey(u.Scope, u.ID)] = cloneMCPUpstreamTemplate(u)
	ver := m.bumpMCPVersionLocked(now)
	return cloneMCPUpstreamTemplate(u), ver, nil
}

func (m *Memory) DeleteMCPUpstream(scope, upstreamID string) (int64, error) {
	sc := strings.ToLower(strings.TrimSpace(scope))
	if sc == "" {
		sc = apitypes.MCPScopeGlobal
	}
	uid := strings.ToLower(strings.TrimSpace(upstreamID))
	if uid == "" {
		return 0, mcpInvalidErr("upstream_id required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	k := mcpUpstreamMapKey(sc, uid)
	if _, ok := m.mcp.upstreams[k]; !ok {
		return 0, mcpNotFoundErr("upstream %s/%s not found", sc, uid)
	}
	delete(m.mcp.upstreams, k)
	sid := apitypes.MCPServiceID(sc, uid)
	for okKey := range m.mcp.toolOverrides {
		if okKey.ServiceID == sid {
			delete(m.mcp.toolOverrides, okKey)
		}
	}
	return m.bumpMCPVersionLocked(now), nil
}

func (m *Memory) UpsertMCPProject(in apitypes.MCPProject) (apitypes.MCPProject, int64, error) {
	p, err := ValidateAndNormalizeMCPProject(in)
	if err != nil {
		return apitypes.MCPProject{}, 0, err
	}
	now := time.Now().UTC()
	p.UpdatedAt = now
	m.mu.Lock()
	defer m.mu.Unlock()
	metaOnly := p
	metaOnly.Upstreams = nil
	metaOnly.DisabledTools = cloneStringSlice(p.DisabledTools)
	m.mcp.projects[p.ID] = metaOnly

	if p.Upstreams != nil {
		keep := make(map[string]struct{}, len(p.Upstreams))
		for i := range p.Upstreams {
			p.Upstreams[i].Scope = p.ID
			p.Upstreams[i].UpdatedAt = now
			keep[p.Upstreams[i].ID] = struct{}{}
			m.mcp.upstreams[mcpUpstreamMapKey(p.ID, p.Upstreams[i].ID)] = cloneMCPUpstreamTemplate(p.Upstreams[i])
		}
		for k, existing := range m.mcp.upstreams {
			if existing.Scope == p.ID {
				if _, ok := keep[existing.ID]; !ok {
					delete(m.mcp.upstreams, k)
					sid := apitypes.MCPServiceID(p.ID, existing.ID)
					for tk := range m.mcp.toolOverrides {
						if tk.ServiceID == sid {
							delete(m.mcp.toolOverrides, tk)
						}
					}
				}
			}
		}
	}
	p.Upstreams = m.listMCPUpstreamsLocked(p.ID)
	ver := m.bumpMCPVersionLocked(now)
	return p, ver, nil
}

func (m *Memory) DeleteMCPProject(projectID string) (int64, error) {
	pid := strings.ToLower(strings.TrimSpace(projectID))
	if pid == "" {
		return 0, mcpInvalidErr("project_id required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.mcp.projects[pid]; !ok {
		return 0, mcpNotFoundErr("project %q not found", pid)
	}
	delete(m.mcp.projects, pid)
	for k, u := range m.mcp.upstreams {
		if u.Scope == pid {
			delete(m.mcp.upstreams, k)
		}
	}
	prefix := pid + "/"
	for tk := range m.mcp.toolOverrides {
		if strings.HasPrefix(tk.ServiceID, prefix) {
			delete(m.mcp.toolOverrides, tk)
		}
	}
	return m.bumpMCPVersionLocked(now), nil
}

func (m *Memory) GetMCPDeviceOverride(machineID string) (apitypes.MCPDeviceOverride, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.MCPDeviceOverride{}, mcpInvalidErr("machine_id required")
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	if o, ok := m.mcp.deviceOverrides[mid]; ok {
		return cloneMCPDeviceOverride(o), nil
	}
	return apitypes.MCPDeviceOverride{MachineID: mid}, nil
}

func (m *Memory) UpsertMCPDeviceOverride(in apitypes.MCPDeviceOverride) (apitypes.MCPDeviceOverride, int64, error) {
	o, err := ValidateAndNormalizeMCPDeviceOverride(in)
	if err != nil {
		return apitypes.MCPDeviceOverride{}, 0, err
	}
	now := time.Now().UTC()
	o.UpdatedAt = now
	m.mu.Lock()
	defer m.mu.Unlock()
	m.mcp.deviceOverrides[o.MachineID] = cloneMCPDeviceOverride(o)
	ver := m.bumpMCPVersionLocked(now)
	return cloneMCPDeviceOverride(o), ver, nil
}

func (m *Memory) BatchUpdateMCPAgentVisibility(req apitypes.MCPAgentVisibilityBatchRequest) (apitypes.MCPAgentVisibilityBatchResponse, error) {
	clientID, items, err := normalizeMCPAgentVisibilityBatchRequest(req)
	if err != nil {
		return apitypes.MCPAgentVisibilityBatchResponse{}, err
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()

	updatedUpstreams := make([]apitypes.MCPUpstreamTemplate, 0)
	localByMachine := make(map[string][]normalizedMCPVisibilityItem)
	localMachineOrder := make([]string, 0)

	for _, item := range items {
		if item.Scope == "device_local" {
			if _, seen := localByMachine[item.MachineID]; !seen {
				localMachineOrder = append(localMachineOrder, item.MachineID)
			}
			localByMachine[item.MachineID] = append(localByMachine[item.MachineID], item)
			continue
		}
		k := mcpUpstreamMapKey(apitypes.MCPScopeGlobal, item.UpstreamID)
		cur, ok := m.mcp.upstreams[k]
		if !ok {
			continue
		}
		next := cloneMCPUpstreamTemplate(cur)
		next.Agents = mcp.WithAgentVisibility(next.Agents, clientID, item.Enabled)
		norm, verr := ValidateAndNormalizeMCPUpstream(next, apitypes.MCPScopeGlobal)
		if verr != nil {
			return apitypes.MCPAgentVisibilityBatchResponse{}, verr
		}
		norm.UpdatedAt = now
		m.mcp.upstreams[k] = cloneMCPUpstreamTemplate(norm)
		updatedUpstreams = append(updatedUpstreams, cloneMCPUpstreamTemplate(norm))
	}

	updatedOverrides := make([]apitypes.MCPDeviceOverride, 0, len(localMachineOrder))
	for _, mid := range localMachineOrder {
		cur, ok := m.mcp.deviceOverrides[mid]
		if !ok {
			continue
		}
		nextOv := cloneMCPDeviceOverride(cur)
		targetEnabled := make(map[string]bool, len(localByMachine[mid]))
		for _, item := range localByMachine[mid] {
			targetEnabled[item.UpstreamID] = item.Enabled
		}
		touched := false
		for i := range nextOv.LocalUpstreams {
			uid := strings.ToLower(strings.TrimSpace(nextOv.LocalUpstreams[i].ID))
			enabled, matched := targetEnabled[uid]
			if !matched {
				continue
			}
			nextOv.LocalUpstreams[i].Agents = mcp.WithAgentVisibility(nextOv.LocalUpstreams[i].Agents, clientID, enabled)
			nextOv.LocalUpstreams[i].UpdatedAt = now
			touched = true
		}
		if !touched {
			continue
		}
		normOv, verr := ValidateAndNormalizeMCPDeviceOverride(nextOv)
		if verr != nil {
			return apitypes.MCPAgentVisibilityBatchResponse{}, verr
		}
		normOv.UpdatedAt = now
		m.mcp.deviceOverrides[mid] = cloneMCPDeviceOverride(normOv)
		updatedOverrides = append(updatedOverrides, cloneMCPDeviceOverride(normOv))
	}

	ver := m.mcp.configVersion
	if len(updatedUpstreams) > 0 || len(updatedOverrides) > 0 {
		ver = m.bumpMCPVersionLocked(now)
	}
	return apitypes.MCPAgentVisibilityBatchResponse{
		OK:               true,
		Version:          ver,
		UpdatedUpstreams: updatedUpstreams,
		UpdatedOverrides: updatedOverrides,
	}, nil
}

func (m *Memory) ListMCPSecrets(scope string) ([]apitypes.MCPSecretMeta, error) {
	sc := strings.TrimSpace(scope)
	if sc != "" {
		var err error
		sc, err = ValidateMCPSecretScope(sc)
		if err != nil {
			return nil, err
		}
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.listMCPSecretsMetaLocked(sc), nil
}

func (m *Memory) UpsertMCPSecret(scope, name, description, plaintext string) (apitypes.MCPSecretMeta, int64, error) {
	sc, err := ValidateMCPSecretScope(scope)
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	n, err := ValidateMCPSecretName(name)
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	if strings.TrimSpace(plaintext) == "" {
		return apitypes.MCPSecretMeta{}, 0, mcpInvalidErr("secret value must not be empty")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	masterKey, err := m.getMCPMasterKeyLocked()
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	nonce, ct, err := EncryptMCPSecret(masterKey, mcpSecretAAD(sc, n), plaintext)
	if err != nil {
		return apitypes.MCPSecretMeta{}, 0, err
	}
	row := memoryMCPSecretRow{
		Scope:       sc,
		Name:        n,
		Description: strings.TrimSpace(description),
		MaskedHint:  MaskSecret(plaintext),
		EncVersion:  mcpEncVersionV1,
		Nonce:       nonce,
		Ciphertext:  ct,
		UpdatedAt:   now,
	}
	m.mcp.secrets[mcpSecretMapKey(sc, n)] = row
	ver := m.bumpMCPVersionLocked(now)
	return apitypes.MCPSecretMeta{
		Name:        row.Name,
		Scope:       row.Scope,
		Description: row.Description,
		MaskedHint:  row.MaskedHint,
		HasValue:    true,
		UpdatedAt:   row.UpdatedAt,
	}, ver, nil
}

func (m *Memory) DeleteMCPSecret(scope, name string) (int64, error) {
	sc, err := ValidateMCPSecretScope(scope)
	if err != nil {
		return 0, err
	}
	n, err := ValidateMCPSecretName(name)
	if err != nil {
		return 0, err
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	k := mcpSecretMapKey(sc, n)
	if _, ok := m.mcp.secrets[k]; !ok {
		return 0, mcpNotFoundErr("secret %s/%s not found", sc, n)
	}
	delete(m.mcp.secrets, k)
	return m.bumpMCPVersionLocked(now), nil
}

func (m *Memory) ListMCPEntryTokens() ([]apitypes.MCPEntryToken, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.listMCPEntryTokensMetaLocked(), nil
}

func (m *Memory) CreateMCPEntryToken(req apitypes.MCPEntryTokenUpsertRequest, isDefault bool) (apitypes.MCPEntryToken, int64, error) {
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	masterKey, err := m.getMCPMasterKeyLocked()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	tok, err := m.createEntryTokenLocked(masterKey, req, isDefault, now)
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	ver := m.bumpMCPVersionLocked(now)
	return tok, ver, nil
}

func (m *Memory) UpdateMCPEntryToken(id string, req apitypes.MCPEntryTokenUpsertRequest) (apitypes.MCPEntryToken, int64, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return apitypes.MCPEntryToken{}, 0, mcpInvalidErr("token id required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	row, ok := m.mcp.entryTokens[tid]
	if !ok {
		return apitypes.MCPEntryToken{}, 0, mcpNotFoundErr("entry token %q not found", tid)
	}
	nextMachineID := strings.TrimSpace(req.MachineID)
	if row.Meta.MachineID == "" && nextMachineID != "" && m.mcp.settings.DefaultEnabled && m.globalEntryTokenCountLocked() <= 1 {
		return apitypes.MCPEntryToken{}, 0, mcpConflictErr("cannot scope the last remaining global entry token to a single machine while gateway is enabled")
	}
	if name := strings.TrimSpace(req.Name); name != "" {
		row.Meta.Name = name
	}
	row.Meta.Agent = strings.ToLower(strings.TrimSpace(req.Agent))
	row.Meta.ClientKind = strings.ToLower(strings.TrimSpace(req.ClientKind))
	row.Meta.Color = strings.TrimSpace(req.Color)
	row.Meta.MachineID = nextMachineID
	row.Meta.UpdatedAt = now
	m.mcp.entryTokens[tid] = row
	ver := m.bumpMCPVersionLocked(now)
	out := row.Meta
	out.Token = ""
	return out, ver, nil
}

func (m *Memory) RotateMCPEntryToken(id string) (apitypes.MCPEntryToken, int64, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return apitypes.MCPEntryToken{}, 0, mcpInvalidErr("token id required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	row, ok := m.mcp.entryTokens[tid]
	if !ok {
		return apitypes.MCPEntryToken{}, 0, mcpNotFoundErr("entry token %q not found", tid)
	}
	masterKey, err := m.getMCPMasterKeyLocked()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	rawToken, tokenHash, tokenSuffix, err := GenerateMCPEntryToken()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	nonce, ct, err := EncryptMCPSecret(masterKey, mcpEntryTokenAAD(tid), rawToken)
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, err
	}
	row.Meta.TokenSuffix = tokenSuffix
	row.Meta.UpdatedAt = now
	row.TokenHash = tokenHash
	row.EncVersion = mcpEncVersionV1
	row.TokenNonce = nonce
	row.TokenCiphertext = ct
	m.mcp.entryTokens[tid] = row
	ver := m.bumpMCPVersionLocked(now)
	out := row.Meta
	out.Token = rawToken
	return out, ver, nil
}

func (m *Memory) RevealMCPEntryToken(id string) (apitypes.MCPEntryToken, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return apitypes.MCPEntryToken{}, mcpInvalidErr("token id required")
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	row, ok := m.mcp.entryTokens[tid]
	if !ok {
		return apitypes.MCPEntryToken{}, mcpNotFoundErr("entry token %q not found", tid)
	}
	masterKey, err := m.getMCPMasterKeyLocked()
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	plain, err := DecryptMCPSecret(masterKey, mcpEntryTokenAAD(tid), row.TokenNonce, row.TokenCiphertext)
	if err != nil {
		return apitypes.MCPEntryToken{}, err
	}
	out := row.Meta
	out.Token = plain
	return out, nil
}

func (m *Memory) DeleteMCPEntryToken(id string) (int64, error) {
	tid := strings.TrimSpace(id)
	if tid == "" {
		return 0, mcpInvalidErr("token id required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	row, ok := m.mcp.entryTokens[tid]
	if !ok {
		return 0, mcpNotFoundErr("entry token %q not found", tid)
	}
	if row.Meta.MachineID == "" && m.mcp.settings.DefaultEnabled && m.globalEntryTokenCountLocked() <= 1 {
		return 0, mcpConflictErr("cannot delete the last remaining global entry token while gateway is enabled")
	}
	delete(m.mcp.entryTokens, tid)
	return m.bumpMCPVersionLocked(now), nil
}

func (m *Memory) EnsureDefaultMCPEntryToken() (apitypes.MCPEntryToken, int64, bool, error) {
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, tok := range m.listMCPEntryTokensMetaLocked() {
		if tok.MachineID == "" {
			return tok, m.mcp.configVersion, false, nil
		}
	}
	masterKey, err := m.getMCPMasterKeyLocked()
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, false, err
	}
	tok, err := m.createEntryTokenLocked(masterKey, apitypes.MCPEntryTokenUpsertRequest{Name: "default"}, true, now)
	if err != nil {
		return apitypes.MCPEntryToken{}, 0, false, err
	}
	ver := m.bumpMCPVersionLocked(now)
	return tok, ver, true, nil
}

func (m *Memory) ListMCPToolOverrides(serviceID string) ([]apitypes.MCPToolOverride, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.listMCPToolOverridesLocked(serviceID), nil
}

func (m *Memory) UpsertMCPToolOverride(in apitypes.MCPToolOverride) (apitypes.MCPToolOverride, int64, error) {
	o, err := ValidateAndNormalizeMCPToolOverride(in)
	if err != nil {
		return apitypes.MCPToolOverride{}, 0, err
	}
	now := time.Now().UTC()
	o.UpdatedAt = now
	m.mu.Lock()
	defer m.mu.Unlock()
	key := memoryMCPToolOverrideKey{
		ServiceID:        o.ServiceID,
		OriginalToolName: o.OriginalToolName,
		ScopeType:        o.ScopeType,
		ScopeID:          o.ScopeID,
	}
	m.mcp.toolOverrides[key] = o
	ver := m.bumpMCPVersionLocked(now)
	return o, ver, nil
}

func (m *Memory) DeleteMCPToolOverride(serviceID, originalToolName, scopeType, scopeID string) (int64, error) {
	sc, uid, ok := apitypes.ParseMCPServiceID(serviceID)
	if !ok {
		return 0, mcpInvalidErr("invalid service_id %q", serviceID)
	}
	key := memoryMCPToolOverrideKey{
		ServiceID:        apitypes.MCPServiceID(sc, uid),
		OriginalToolName: strings.TrimSpace(originalToolName),
		ScopeType:        strings.ToLower(strings.TrimSpace(scopeType)),
		ScopeID:          strings.ToLower(strings.TrimSpace(scopeID)),
	}
	if key.OriginalToolName == "" || !apitypes.ValidMCPOverrideScope(key.ScopeType) {
		return 0, mcpInvalidErr("original_tool_name and valid scope_type required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, exists := m.mcp.toolOverrides[key]; !exists {
		return 0, mcpNotFoundErr("tool override not found")
	}
	delete(m.mcp.toolOverrides, key)
	return m.bumpMCPVersionLocked(now), nil
}

func (m *Memory) BuildMCPSyncEnvelope(machineID string) (apitypes.MCPConfigSyncEnvelope, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.MCPConfigSyncEnvelope{}, mcpInvalidErr("machine_id required")
	}
	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.mcp.settings.DefaultEnabled && m.globalEntryTokenCountLocked() == 0 {
		masterKey, err := m.getMCPMasterKeyLocked()
		if err != nil {
			return apitypes.MCPConfigSyncEnvelope{}, err
		}
		if _, err := m.createEntryTokenLocked(masterKey, apitypes.MCPEntryTokenUpsertRequest{Name: "default"}, true, now); err != nil {
			return apitypes.MCPConfigSyncEnvelope{}, err
		}
		m.bumpMCPVersionLocked(now)
	}

	var masterKey []byte
	ensureKey := func() ([]byte, error) {
		if len(masterKey) == 32 {
			return masterKey, nil
		}
		var kerr error
		masterKey, kerr = m.getMCPMasterKeyLocked()
		return masterKey, kerr
	}

	// 解密适用于本机的入口令牌。
	metaTokens := m.listMCPEntryTokensMetaLocked()
	tokens := make([]apitypes.MCPEntryToken, 0, len(metaTokens))
	for _, meta := range metaTokens {
		if meta.MachineID != "" && meta.MachineID != mid {
			continue
		}
		row := m.mcp.entryTokens[meta.ID]
		key, kerr := ensureKey()
		if kerr != nil {
			return apitypes.MCPConfigSyncEnvelope{}, kerr
		}
		plain, derr := DecryptMCPSecret(key, mcpEntryTokenAAD(meta.ID), row.TokenNonce, row.TokenCiphertext)
		if derr != nil {
			return apitypes.MCPConfigSyncEnvelope{}, derr
		}
		meta.Token = plain
		tokens = append(tokens, meta)
	}

	// 解密全局与机级密钥（机级覆盖全局）。
	resolvedSecrets := make(map[string]string)
	machineScope := "machine:" + mid
	for _, sc := range []string{apitypes.MCPScopeGlobal, machineScope} {
		for _, row := range m.mcp.secrets {
			if row.Scope != sc {
				continue
			}
			key, kerr := ensureKey()
			if kerr != nil {
				return apitypes.MCPConfigSyncEnvelope{}, kerr
			}
			plain, derr := DecryptMCPSecret(key, mcpSecretAAD(row.Scope, row.Name), row.Nonce, row.Ciphertext)
			if derr != nil {
				return apitypes.MCPConfigSyncEnvelope{}, derr
			}
			resolvedSecrets[row.Name] = plain
		}
	}
	if len(resolvedSecrets) == 0 {
		resolvedSecrets = nil
	}

	ov, ok := m.mcp.deviceOverrides[mid]
	if !ok {
		ov = apitypes.MCPDeviceOverride{MachineID: mid}
	} else {
		ov = cloneMCPDeviceOverride(ov)
	}

	env := apitypes.MCPConfigSyncEnvelope{
		Version:         m.mcp.configVersion,
		MachineID:       mid,
		GeneratedAt:     now,
		Settings:        m.mcp.settings,
		DeviceOverride:  ov,
		Upstreams:       m.listMCPUpstreamsLocked(apitypes.MCPScopeGlobal),
		Projects:        m.listMCPProjectsLocked(),
		EntryTokens:     tokens,
		ToolOverrides:   m.listMCPToolOverridesLocked(""),
		ResolvedSecrets: resolvedSecrets,
	}
	env.ConfigHash = ComputeMCPConfigHash(env)
	return env, nil
}

func (m *Memory) CommitMCPImport(req apitypes.MCPImportCommitRequest) (apitypes.MCPClientImportResult, error) {
	mid := strings.TrimSpace(req.MachineID)
	if len(req.DeviceLocalUpstreams) > 0 && mid == "" {
		return apitypes.MCPClientImportResult{}, mcpInvalidErr("machine_id required for device_local_upstreams")
	}
	globalUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(req.GlobalUpstreams))
	for _, raw := range req.GlobalUpstreams {
		u, err := ValidateAndNormalizeMCPUpstream(raw, apitypes.MCPScopeGlobal)
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		globalUpstreams = append(globalUpstreams, u)
	}
	projectUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(req.ProjectUpstreams))
	for _, raw := range req.ProjectUpstreams {
		sc := strings.ToLower(strings.TrimSpace(raw.Scope))
		if sc == "" || sc == apitypes.MCPScopeGlobal || !apitypes.ValidMCPSlug(sc) {
			return apitypes.MCPClientImportResult{}, mcpInvalidErr("project upstream requires valid project scope")
		}
		u, err := ValidateAndNormalizeMCPUpstream(raw, sc)
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		projectUpstreams = append(projectUpstreams, u)
	}
	localUpstreams := make([]apitypes.MCPUpstreamTemplate, 0, len(req.DeviceLocalUpstreams))
	for _, raw := range req.DeviceLocalUpstreams {
		u, err := ValidateAndNormalizeMCPUpstream(raw, "")
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		localUpstreams = append(localUpstreams, u)
	}

	now := time.Now().UTC()
	m.mu.Lock()
	defer m.mu.Unlock()

	type preparedSecret struct {
		row memoryMCPSecretRow
	}
	var preparedSecrets []preparedSecret
	if len(req.Secrets) > 0 {
		masterKey, err := m.getMCPMasterKeyLocked()
		if err != nil {
			return apitypes.MCPClientImportResult{}, err
		}
		for _, sec := range req.Secrets {
			sc, err := ValidateMCPSecretScope(sec.Scope)
			if err != nil {
				return apitypes.MCPClientImportResult{}, err
			}
			name, err := ValidateMCPSecretName(sec.Name)
			if err != nil {
				return apitypes.MCPClientImportResult{}, err
			}
			if strings.TrimSpace(sec.Value) == "" {
				return apitypes.MCPClientImportResult{}, mcpInvalidErr("secret %q value must not be empty", name)
			}
			nonce, ct, err := EncryptMCPSecret(masterKey, mcpSecretAAD(sc, name), sec.Value)
			if err != nil {
				return apitypes.MCPClientImportResult{}, err
			}
			preparedSecrets = append(preparedSecrets, preparedSecret{row: memoryMCPSecretRow{
				Scope:       sc,
				Name:        name,
				Description: strings.TrimSpace(sec.Description),
				MaskedHint:  MaskSecret(sec.Value),
				EncVersion:  mcpEncVersionV1,
				Nonce:       nonce,
				Ciphertext:  ct,
				UpdatedAt:   now,
			}})
		}
	}

	res := apitypes.MCPClientImportResult{OK: true}
	mutated := false

	for _, u := range globalUpstreams {
		u.UpdatedAt = now
		k := mcpUpstreamMapKey(apitypes.MCPScopeGlobal, u.ID)
		sid := apitypes.MCPServiceID(apitypes.MCPScopeGlobal, u.ID)
		_, exists := m.mcp.upstreams[k]
		if exists && !req.Overwrite {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("%s already exists, skipped", sid))
			continue
		}
		m.mcp.upstreams[k] = cloneMCPUpstreamTemplate(u)
		res.Imported++
		if exists {
			res.Updated++
		} else {
			res.Created++
		}
		res.ImportedIDs = append(res.ImportedIDs, sid)
		mutated = true
	}

	for _, u := range projectUpstreams {
		u.UpdatedAt = now
		if _, ok := m.mcp.projects[u.Scope]; !ok {
			m.mcp.projects[u.Scope] = apitypes.MCPProject{ID: u.Scope, Name: u.Scope, UpdatedAt: now}
		}
		k := mcpUpstreamMapKey(u.Scope, u.ID)
		sid := apitypes.MCPServiceID(u.Scope, u.ID)
		_, exists := m.mcp.upstreams[k]
		if exists && !req.Overwrite {
			res.Skipped++
			res.Warnings = append(res.Warnings, fmt.Sprintf("%s already exists, skipped", sid))
			continue
		}
		m.mcp.upstreams[k] = cloneMCPUpstreamTemplate(u)
		res.Imported++
		if exists {
			res.Updated++
		} else {
			res.Created++
		}
		res.ImportedIDs = append(res.ImportedIDs, sid)
		mutated = true
	}

	if len(localUpstreams) > 0 {
		ov, ok := m.mcp.deviceOverrides[mid]
		if !ok {
			ov = apitypes.MCPDeviceOverride{MachineID: mid}
		} else {
			ov = cloneMCPDeviceOverride(ov)
		}
		indexByKey := make(map[string]int, len(ov.LocalUpstreams))
		for idx, existing := range ov.LocalUpstreams {
			indexByKey[apitypes.MCPServiceID(existing.Scope, existing.ID)] = idx
		}
		ovChanged := false
		for _, u := range localUpstreams {
			u.UpdatedAt = now
			sid := apitypes.MCPServiceID(u.Scope, u.ID)
			if idx, exists := indexByKey[sid]; exists {
				if !req.Overwrite {
					res.Skipped++
					res.Warnings = append(res.Warnings, fmt.Sprintf("device %s local %s already exists, skipped", mid, sid))
					continue
				}
				ov.LocalUpstreams[idx] = cloneMCPUpstreamTemplate(u)
				res.Imported++
				res.Updated++
				res.ImportedIDs = append(res.ImportedIDs, sid)
				ovChanged = true
				mutated = true
			} else {
				indexByKey[sid] = len(ov.LocalUpstreams)
				ov.LocalUpstreams = append(ov.LocalUpstreams, cloneMCPUpstreamTemplate(u))
				res.Imported++
				res.Created++
				res.ImportedIDs = append(res.ImportedIDs, sid)
				ovChanged = true
				mutated = true
			}
		}
		if ovChanged {
			ov.UpdatedAt = now
			m.mcp.deviceOverrides[mid] = ov
		}
	}

	for _, sec := range preparedSecrets {
		k := mcpSecretMapKey(sec.row.Scope, sec.row.Name)
		if _, exists := m.mcp.secrets[k]; exists && !req.Overwrite {
			res.Warnings = append(res.Warnings, fmt.Sprintf("secret %s/%s already exists, kept existing", sec.row.Scope, sec.row.Name))
			continue
		}
		m.mcp.secrets[k] = sec.row
		res.SecretsCreated++
		mutated = true
	}

	if mutated {
		res.ConfigVersion = m.bumpMCPVersionLocked(now)
	} else {
		res.ConfigVersion = m.mcp.configVersion
	}
	return res, nil
}

func (m *Memory) ApplyMCPGatewayReport(req apitypes.MCPGatewayReportRequest) (int, int64, error) {
	mid := strings.TrimSpace(req.MachineID)
	if mid == "" {
		return 0, 0, mcpInvalidErr("machine_id required")
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	} else {
		now = now.UTC()
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	prev, exists := m.machines[mid]
	name := strings.TrimSpace(req.MachineName)
	if exists && m.nameLocked[mid] && prev.MachineName != "" {
		name = prev.MachineName
	} else if name == "" && exists {
		name = prev.MachineName
	}
	if name == "" {
		name = mid
	}
	plat := strings.TrimSpace(req.Platform)
	if plat == "" && exists {
		plat = prev.Platform
	}
	if plat == "" {
		plat = "linux"
	}
	m.machines[mid] = apitypes.Machine{
		MachineID:    mid,
		MachineName:  name,
		Platform:     plat,
		Arch:         prev.Arch,
		Version:      prev.Version,
		BinarySHA256: prev.BinarySHA256,
		Online:       true,
		LastSeenAt:   now,
	}

	st := m.mcp.machineStatus[mid]
	if st == nil {
		st = &memoryMCPMachineStatus{}
		m.mcp.machineStatus[mid] = st
	}
	sum := req.Summary
	if sum.UpdatedAt.IsZero() {
		sum.UpdatedAt = now
	}
	st.HasSummary = true
	st.Summary = sum
	st.UpdatedAt = now
	if req.Upstreams != nil {
		ups := make([]apitypes.MCPUpstreamRuntime, len(req.Upstreams))
		copy(ups, req.Upstreams)
		st.Upstreams = ups
	}
	if req.ActiveSessions != nil {
		sess := make([]apitypes.MCPActiveSession, len(req.ActiveSessions))
		copy(sess, req.ActiveSessions)
		st.ActiveSessions = sess
	}
	if req.ClientStatuses != nil {
		clis := make([]apitypes.MCPClientSetupStatus, len(req.ClientStatuses))
		copy(clis, req.ClientStatuses)
		st.ClientStatuses = clis
	}

	accepted := 0
	for _, raw := range req.Calls {
		c, ok := normalizeMCPCallSummary(mid, name, now, raw)
		if !ok {
			continue
		}
		if _, dup := m.mcp.calls[c.CallID]; dup {
			continue
		}
		m.mcp.calls[c.CallID] = c
		accepted++
	}
	return accepted, m.mcp.configVersion, nil
}

func (m *Memory) ListMCPMachines() (apitypes.MCPMachinesOverviewResponse, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	itemsByID := make(map[string]*apitypes.MCPMachineOverviewItem)
	for mid, mac := range m.machines {
		itemsByID[mid] = &apitypes.MCPMachineOverviewItem{
			MachineID:   mid,
			MachineName: firstNonEmptyStrStore(mac.MachineName, mid),
			Platform:    mac.Platform,
			Online:      mac.Online,
		}
	}

	out := make([]apitypes.MCPMachineOverviewItem, 0, len(itemsByID))
	for mid, it := range itemsByID {
		if st, ok := m.mcp.machineStatus[mid]; ok && st.HasSummary {
			it.Summary = st.Summary
		} else {
			it.Summary = defaultMCPMachineSummary(m.mcp.settings, m.mcp.deviceOverrides[mid])
		}
		out = append(out, *it)
	}
	sortMCPMachinesOverview(out)
	return apitypes.MCPMachinesOverviewResponse{
		ConfigVersion: m.mcp.configVersion,
		Machines:      out,
	}, nil
}

func (m *Memory) GetMCPMachineDetail(machineID string) (apitypes.MCPMachineDetailResponse, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		return apitypes.MCPMachineDetailResponse{}, mcpInvalidErr("machine_id required")
	}
	m.mu.RLock()
	defer m.mu.RUnlock()

	mac, foundMachine := m.machines[mid]
	ov, foundOverride := m.mcp.deviceOverrides[mid]
	st, foundStatus := m.mcp.machineStatus[mid]
	if !foundMachine && !foundOverride && !foundStatus {
		return apitypes.MCPMachineDetailResponse{}, mcpNotFoundErr("machine %q not found", mid)
	}
	if !foundOverride {
		ov = apitypes.MCPDeviceOverride{MachineID: mid}
	} else {
		ov = cloneMCPDeviceOverride(ov)
	}

	resp := apitypes.MCPMachineDetailResponse{
		MachineID:      mid,
		MachineName:    firstNonEmptyStrStore(mac.MachineName, mid),
		Platform:       mac.Platform,
		Online:         mac.Online,
		ConfigVersion:  m.mcp.configVersion,
		Override:       ov,
		Upstreams:      []apitypes.MCPUpstreamRuntime{},
		ActiveSessions: []apitypes.MCPActiveSession{},
	}
	if foundStatus && st != nil {
		resp.Summary = st.Summary
		if st.Upstreams != nil {
			resp.Upstreams = append([]apitypes.MCPUpstreamRuntime(nil), st.Upstreams...)
		}
		if st.ActiveSessions != nil {
			resp.ActiveSessions = append([]apitypes.MCPActiveSession(nil), st.ActiveSessions...)
		}
		if len(st.ClientStatuses) > 0 {
			resp.ClientStatuses = append([]apitypes.MCPClientSetupStatus(nil), st.ClientStatuses...)
		}
		resp.UpdatedAt = st.UpdatedAt
	} else {
		resp.Summary = defaultMCPMachineSummary(m.mcp.settings, ov)
	}
	return resp, nil
}

func (m *Memory) ListMCPCalls(raw apitypes.MCPCallsQuery) (apitypes.MCPCallsListResponse, error) {
	q := normalizeMCPCallsQuery(raw)
	m.mu.RLock()
	defer m.mu.RUnlock()

	var counts apitypes.MCPCallStatusCounts
	matched := make([]apitypes.MCPCallSummary, 0)
	for _, c := range m.mcp.calls {
		if !mcpCallMatchesNonStatus(c, q) {
			continue
		}
		addMCPCallStatusCount(&counts, c.Status)
		if q.Status != "" && c.Status != q.Status {
			continue
		}
		matched = append(matched, c)
	}
	sort.Slice(matched, func(i, j int) bool {
		if !matched[i].OccurredAt.Equal(matched[j].OccurredAt) {
			return matched[i].OccurredAt.After(matched[j].OccurredAt)
		}
		return matched[i].CallID > matched[j].CallID
	})
	total := int64(len(matched))
	if q.Offset >= len(matched) {
		return apitypes.MCPCallsListResponse{
			Items:   []apitypes.MCPCallSummary{},
			Total:   total,
			Limit:   q.Limit,
			Offset:  q.Offset,
			HasMore: false,
			Counts:  counts,
		}, nil
	}
	end := q.Offset + q.Limit
	if end > len(matched) {
		end = len(matched)
	}
	page := append([]apitypes.MCPCallSummary(nil), matched[q.Offset:end]...)
	return apitypes.MCPCallsListResponse{
		Items:   page,
		Total:   total,
		Limit:   q.Limit,
		Offset:  q.Offset,
		HasMore: end < len(matched),
		Counts:  counts,
	}, nil
}

func (m *Memory) DeleteMCPCalls(machineID string, before *time.Time) (int64, error) {
	mid := strings.TrimSpace(machineID)
	m.mu.Lock()
	defer m.mu.Unlock()
	var deleted int64
	for cid, c := range m.mcp.calls {
		if mid != "" && c.MachineID != mid {
			continue
		}
		if before != nil && !before.IsZero() && !c.OccurredAt.Before(before.UTC()) {
			continue
		}
		delete(m.mcp.calls, cid)
		deleted++
	}
	return deleted, nil
}

func (m *Memory) MCPAnalytics(raw apitypes.MCPAnalyticsQuery) (apitypes.MCPAnalyticsResponse, error) {
	q, err := normalizeMCPAnalyticsQuery(raw)
	if err != nil {
		return apitypes.MCPAnalyticsResponse{}, err
	}
	callQ := normalizeMCPCallsQuery(apitypes.MCPCallsQuery{
		MachineID:      q.MachineID,
		SessionID:      q.SessionID,
		AgentSessionID: q.AgentSessionID,
		Client:         q.Client,
		ProjectID:      q.ProjectID,
		UpstreamID:     q.UpstreamID,
		From:           q.From,
		To:             q.To,
	})

	m.mu.RLock()
	defer m.mu.RUnlock()
	matched := make([]apitypes.MCPCallSummary, 0)
	for _, c := range m.mcp.calls {
		if mcpCallMatchesNonStatus(c, callQ) {
			matched = append(matched, c)
		}
	}
	machineNames := make(map[string]string, len(m.machines))
	for mid, mac := range m.machines {
		if mac.MachineName != "" {
			machineNames[mid] = mac.MachineName
		}
	}
	projectNames := make(map[string]string, len(m.mcp.projects))
	for pid, p := range m.mcp.projects {
		projectNames[pid] = p.Name
	}
	return buildMCPAnalyticsResponse(q, matched, machineNames, projectNames), nil
}
