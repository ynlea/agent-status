package store

import (
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

type sessionKey struct {
	MachineID string
	Agent     string
	SessionID string
}

type sessionProject struct {
	MachineName string
	Cwd         string
	DisplayName string
}

type memoryPairingToken struct {
	Label         string
	CreatedAt     time.Time
	ExpiresAt     time.Time
	UsedAt        time.Time
	UsedMachineID string
}

// Memory is an in-memory store for the contract mock server.
type Memory struct {
	mu              sync.RWMutex
	machines        map[string]apitypes.Machine
	nameLocked      map[string]bool
	sessions        map[sessionKey]apitypes.Session
	sessionProjects map[sessionKey]sessionProject // durable; survives session prune
	history         []apitypes.HistoryEntry
	usage           map[string]apitypes.UsageEvent // dedupe_key -> event
	maxHist         int
	prices          *priceCache
	commands        map[string]apitypes.MachineCommand
	pairingTokens   map[string]memoryPairingToken
	quotas           map[quotaStoreKey]apitypes.AgentQuotaSnapshot
	quotaDiags       map[string][]apitypes.QuotaDiagnostic
	contextSnapshots map[sessionKey]apitypes.SessionContextBreakdown
	sproutProfile       apitypes.SproutProfile
	sproutNotes         map[string]apitypes.SproutDayNote
	sproutDraws         map[string][]apitypes.SproutDayDraw
	sproutClaimedQuests map[string]map[string]string
	mcp                 *memoryMCPState
}

func NewMemory(maxHistory int) *Memory {
	if maxHistory <= 0 {
		maxHistory = 50
	}
	m := &Memory{
		machines:         make(map[string]apitypes.Machine),
		nameLocked:       make(map[string]bool),
		sessions:         make(map[sessionKey]apitypes.Session),
		sessionProjects:  make(map[sessionKey]sessionProject),
		history:          make([]apitypes.HistoryEntry, 0, maxHistory),
		usage:            make(map[string]apitypes.UsageEvent),
		maxHist:          maxHistory,
		prices:           newPriceCache(),
		commands:         make(map[string]apitypes.MachineCommand),
		pairingTokens:    make(map[string]memoryPairingToken),
		quotas:           make(map[quotaStoreKey]apitypes.AgentQuotaSnapshot),
		quotaDiags:       make(map[string][]apitypes.QuotaDiagnostic),
		contextSnapshots: make(map[sessionKey]apitypes.SessionContextBreakdown),
		sproutProfile:       apitypes.SproutProfile{EquippedPot: "terracotta"},
		sproutNotes:         make(map[string]apitypes.SproutDayNote),
		sproutDraws:         make(map[string][]apitypes.SproutDayDraw),
		sproutClaimedQuests: make(map[string]map[string]string),
		mcp:                 newMemoryMCPState(),
	}
	for _, p := range bundledPublicPrices {
		m.prices.upsert(p, SourceBundled)
	}
	for _, p := range overridePublicPrices {
		m.prices.upsert(p, SourceOverride)
	}
	return m
}

func (m *Memory) LookupModelPrice(model string) (ModelPrice, bool) {
	return m.prices.lookup(model)
}

func (m *Memory) UpsertModelPrice(p ModelPrice, source string) error {
	if NormalizeModelID(p.ModelID) == "" {
		return fmt.Errorf("empty model id")
	}
	if err := validateModelPriceFloats(p); err != nil {
		return err
	}
	m.prices.upsert(p, source)
	return nil
}

func (m *Memory) ListModelPrices() []ModelPrice {
	return m.prices.snapshot()
}

func (m *Memory) Close() error { return nil }

// ApplyReport merges a report and returns sessions that changed state (for notify).
func (m *Memory) ApplyReport(req apitypes.ReportRequest) (changed []apitypes.Session, wasOnline bool) {
	m.mu.Lock()
	defer m.mu.Unlock()

	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	}

	prev, ok := m.machines[req.MachineID]
	wasOnline = ok && prev.Online

	ver := req.Version
	if ver == "" && ok {
		ver = prev.Version
	}
	arch := strings.ToLower(strings.TrimSpace(req.Arch))
	if arch == "" && ok {
		arch = prev.Arch
	}
	binSHA := strings.ToLower(strings.TrimSpace(req.BinarySHA256))
	if binSHA == "" && ok {
		binSHA = prev.BinarySHA256
	}
	// Prefer locked/custom display name for sessions, history, and notifications.
	name := req.MachineName
	if ok && m.nameLocked[req.MachineID] && prev.MachineName != "" {
		name = prev.MachineName
	}
	m.machines[req.MachineID] = apitypes.Machine{
		MachineID:    req.MachineID,
		MachineName:  name,
		Platform:     req.Platform,
		Arch:         arch,
		Version:      ver,
		BinarySHA256: binSHA,
		Online:       true,
		LastSeenAt:   now,
	}
	if req.MCPGateway != nil {
		m.mergeMCPMachineSummaryLocked(req.MachineID, *req.MCPGateway, now)
	}

	keep := make(map[sessionKey]struct{}, len(req.Sessions))
	for _, s := range req.Sessions {
		if s.SessionID == "" || s.Agent == "" {
			continue
		}
		if !s.State.Valid() {
			continue
		}
		s.MachineID = req.MachineID
		s.MachineName = name
		if s.UpdatedAt.IsZero() {
			s.UpdatedAt = now
		}
		key := sessionKey{req.MachineID, s.Agent, s.SessionID}
		keep[key] = struct{}{}
		old, exists := m.sessions[key]
		// started_at = start of current working streak only.
		s.StartedAt = nil
		if s.State == apitypes.StateWorking {
			entering := !exists || old.State != apitypes.StateWorking
			if !entering && old.StartedAt != nil {
				started := *old.StartedAt
				s.StartedAt = &started
			} else {
				started := s.UpdatedAt
				if started.IsZero() {
					started = now
				}
				s.StartedAt = &started
			}
		}
		s.RealUsage = m.realUsageLocked(s.MachineID, s.Agent, s.SessionID)
		statusTitle := extractSessionTitleFromStatus(s)
		effectiveTitle := statusTitle
		if effectiveTitle == "" {
			effectiveTitle = s.Message
		}
		var durationSec int64
		if exists && old.State == apitypes.StateWorking &&
			(s.State == apitypes.StateDone || s.State == apitypes.StateConfirm) &&
			old.StartedAt != nil {
			endAt := s.UpdatedAt
			if endAt.IsZero() {
				endAt = now
			}
			if d := int64(endAt.Sub(*old.StartedAt).Seconds()); d > 0 && d < 24*3600 {
				durationSec = d
			}
		}
		if !exists || old.State != s.State {
			from := apitypes.SessionState("")
			if exists {
				from = old.State
			}
			m.appendHistoryLocked(apitypes.HistoryEntry{
				MachineID:   s.MachineID,
				MachineName: s.MachineName,
				Agent:       s.Agent,
				SessionID:   s.SessionID,
				DisplayName: s.DisplayName,
				FromState:   from,
				ToState:     s.State,
				Message:     effectiveTitle,
				Detail:      buildHistoryTransitionDetail(s, s.State, effectiveTitle),
				DurationSec: durationSec,
				At:          s.UpdatedAt,
			})
			changed = append(changed, s)
		}
		m.sessions[key] = s
		if strings.TrimSpace(s.Cwd) != "" || statusTitle != "" || strings.TrimSpace(s.MachineName) != "" {
			prev := m.sessionProjects[key]
			if strings.TrimSpace(s.MachineName) != "" {
				prev.MachineName = s.MachineName
			}
			if strings.TrimSpace(s.Cwd) != "" {
				prev.Cwd = s.Cwd
			}
			prev.DisplayName = pickBestSessionTitle(prev.DisplayName, statusTitle, prev.Cwd, s.SessionID)
			m.sessionProjects[key] = prev
		}
	}
	// Partial reporters (e.g. the pi extension) upsert without pruning: only a
	// true full snapshot may drop sessions absent from the report.
	if req.FullSnapshot == nil || *req.FullSnapshot {
		// Drop sessions for this machine that were not in the snapshot.
		for key, old := range m.sessions {
			if key.MachineID != req.MachineID {
				continue
			}
			if _, ok := keep[key]; ok {
				continue
			}
			if old.State != apitypes.StateIdle {
				gone := old
				gone.State = apitypes.StateIdle
				gone.UpdatedAt = now
				gone.MachineName = name
				m.appendHistoryLocked(apitypes.HistoryEntry{
					MachineID:   old.MachineID,
					MachineName: name,
					Agent:       old.Agent,
					SessionID:   old.SessionID,
					DisplayName: old.DisplayName,
					FromState:   old.State,
					ToState:     apitypes.StateIdle,
					Message:     old.Message,
					At:          now,
				})
				changed = append(changed, gone)
			}
			delete(m.sessions, key)
		}
	}
	return changed, wasOnline
}

func (m *Memory) realUsageLocked(machineID, agent, sessionID string) int64 {
	var sum int64
	for _, e := range m.usage {
		if e.MachineID != machineID || e.Agent != agent || e.SessionID != sessionID {
			continue
		}
		sum += e.InputTokens + e.OutputTokens + e.CacheWriteTokens + e.CacheHitTokens
	}
	return sum
}

func (m *Memory) appendHistoryLocked(e apitypes.HistoryEntry) {
	m.history = append(m.history, e)
	if len(m.history) > m.maxHist {
		m.history = m.history[len(m.history)-m.maxHist:]
	}
}

func (m *Memory) RenameMachine(machineID, name string) (apitypes.Machine, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	name = strings.TrimSpace(name)
	if machineID == "" {
		return apitypes.Machine{}, fmt.Errorf("machine_id required")
	}
	if name == "" {
		return apitypes.Machine{}, fmt.Errorf("name required")
	}
	prev, ok := m.machines[machineID]
	if !ok {
		return apitypes.Machine{}, fmt.Errorf("machine not found")
	}
	prev.MachineName = name
	m.machines[machineID] = prev
	m.nameLocked[machineID] = true
	if st, exists := m.mcp.machineStatus[machineID]; exists && st.HasSummary {
		prev.MCPGateway = cloneMCPMachineSummaryPtr(&st.Summary)
	}
	for k, s := range m.sessions {
		if k.MachineID == machineID {
			s.MachineName = name
			m.sessions[k] = s
		}
	}
	for k, p := range m.sessionProjects {
		if k.MachineID == machineID {
			p.MachineName = name
			m.sessionProjects[k] = p
		}
	}
	return prev, nil
}

// DeleteMachine 永久删除设备及其关联的会话、历史、用量、命令与额度数据。
func (m *Memory) DeleteMachine(machineID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	machineID = strings.TrimSpace(machineID)
	if machineID == "" {
		return fmt.Errorf("machine_id required")
	}
	if _, ok := m.machines[machineID]; !ok {
		return ErrMachineNotFound
	}
	delete(m.machines, machineID)
	delete(m.nameLocked, machineID)
	for k := range m.sessions {
		if k.MachineID == machineID {
			delete(m.sessions, k)
		}
	}
	for k := range m.sessionProjects {
		if k.MachineID == machineID {
			delete(m.sessionProjects, k)
		}
	}
	if len(m.history) > 0 {
		kept := make([]apitypes.HistoryEntry, 0, len(m.history))
		for _, e := range m.history {
			if e.MachineID != machineID {
				kept = append(kept, e)
			}
		}
		m.history = kept
	}
	for k, ev := range m.usage {
		if ev.MachineID == machineID {
			delete(m.usage, k)
		}
	}
	for id, cmd := range m.commands {
		if cmd.MachineID == machineID {
			delete(m.commands, id)
		}
	}
	for k := range m.quotas {
		if k.MachineID == machineID {
			delete(m.quotas, k)
		}
	}
	for k := range m.contextSnapshots {
		if k.MachineID == machineID {
			delete(m.contextSnapshots, k)
		}
	}
	delete(m.quotaDiags, machineID)
	m.deleteMCPMachineDataLocked(machineID)
	m.deleteSkillMachineDataLocked(machineID)
	return nil
}

func (m *Memory) ListMachines() []apitypes.Machine {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]apitypes.Machine, 0, len(m.machines))
	for _, v := range m.machines {
		if st, ok := m.mcp.machineStatus[v.MachineID]; ok && st.HasSummary {
			v.MCPGateway = cloneMCPMachineSummaryPtr(&st.Summary)
		}
		out = append(out, v)
	}
	return out
}

func (m *Memory) ListSessions(machineID string) []apitypes.Session {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]apitypes.Session, 0)
	for k, s := range m.sessions {
		if machineID == "" || k.MachineID == machineID {
			s.RealUsage = m.realUsageLocked(s.MachineID, s.Agent, s.SessionID)
			out = append(out, s)
		}
	}
	return out
}

func (m *Memory) ListHistory(limit int) []apitypes.HistoryEntry {
	return m.ListHistoryFiltered(apitypes.HistoryQuery{Limit: limit})
}

func (m *Memory) ListHistoryFiltered(q apitypes.HistoryQuery) []apitypes.HistoryEntry {
	m.mu.RLock()
	defer m.mu.RUnlock()
	limit := q.Limit
	if limit <= 0 {
		limit = 50
	}
	machineID := strings.TrimSpace(q.MachineID)
	agent := strings.ToLower(strings.TrimSpace(q.Agent))
	sessionID := strings.TrimSpace(q.SessionID)
	out := make([]apitypes.HistoryEntry, 0, limit)
	for i := len(m.history) - 1; i >= 0 && len(out) < limit; i-- {
		e := m.history[i]
		if machineID != "" && e.MachineID != machineID {
			continue
		}
		if agent != "" && !strings.EqualFold(e.Agent, agent) {
			continue
		}
		if sessionID != "" && e.SessionID != sessionID {
			continue
		}
		out = append(out, e)
	}
	return out
}

func (m *Memory) ApplyUsageReport(req apitypes.UsageReportRequest) (accepted, duplicates int) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if req.MachineID == "" {
		return 0, 0
	}
	now := req.ReportedAt
	if now.IsZero() {
		now = time.Now().UTC()
	}
	prev, ok := m.machines[req.MachineID]
	name := req.MachineName
	if name == "" && ok {
		name = prev.MachineName
	}
	platform := req.Platform
	if platform == "" && ok {
		platform = prev.Platform
	}
	m.machines[req.MachineID] = apitypes.Machine{
		MachineID:    req.MachineID,
		MachineName:  name,
		Platform:     platform,
		Arch:         prev.Arch,
		Version:      prev.Version,
		BinarySHA256: prev.BinarySHA256,
		Online:       true,
		LastSeenAt:   now,
	}
	for _, raw := range req.Events {
		e, ok := sanitizeUsageEvent(req.MachineID, raw)
		if !ok {
			continue
		}
		if e.SessionID != "" && (e.Cwd != "" || e.SessionTitle != "") {
			sk := sessionKey{e.MachineID, e.Agent, e.SessionID}
			p := m.sessionProjects[sk]
			if p.MachineName == "" && name != "" {
				p.MachineName = name
			}
			if p.Cwd == "" && e.Cwd != "" {
				p.Cwd = e.Cwd
			}
			p.DisplayName = pickBestSessionTitle(p.DisplayName, e.SessionTitle, p.Cwd, e.SessionID)
			m.sessionProjects[sk] = p
		}
		if old, exists := m.usage[e.DedupeKey]; exists {
			updated := false
			if isUnknownUsageModel(old.Model) && !isUnknownUsageModel(e.Model) {
				old.Model = e.Model
				updated = true
			}
			if e.ResponseModel != "" && old.ResponseModel != e.ResponseModel {
				old.ResponseModel = e.ResponseModel
				updated = true
			}
			if old.ParentSessionID == "" && e.ParentSessionID != "" {
				old.ParentSessionID = e.ParentSessionID
				updated = true
			}
			if old.AccountKey == "" && e.AccountKey != "" {
				old.AccountKey = e.AccountKey
				updated = true
			}
			if old.ReportedCostUSD == nil && e.ReportedCostUSD != nil {
				old.ReportedCostUSD = e.ReportedCostUSD
				updated = true
			}
			if dur, ttft, stream, tc := mergeTimingTriple(
				old.DurationMs, old.TTFTMs, old.StreamingMs,
				e.DurationMs, e.TTFTMs, e.StreamingMs,
			); tc {
				old.DurationMs = dur
				old.TTFTMs = ttft
				old.StreamingMs = stream
				updated = true
			}
			if updated {
				m.usage[e.DedupeKey] = old
				accepted++
				continue
			}
			duplicates++
			continue
		}
		m.usage[e.DedupeKey] = e
		accepted++
	}
	for _, rawPatch := range req.TimingPatches {
		patch, ok := sanitizeTimingPatch(rawPatch)
		if !ok {
			continue
		}
		bestKey := ""
		bestScore := -1
		bestDiff := int64(1<<62 - 1)
		for k, ev := range m.usage {
			if ev.MachineID != req.MachineID || ev.Agent != patch.Agent {
				continue
			}
			sc, diffMs := scoreTimingPatchCandidate(
				patch, ev.Model, ev.ResponseModel, ev.SessionID, ev.OccurredAt,
				ev.OutputTokens, ev.ReasoningTokens, ev.DurationMs, ev.TTFTMs, ev.StreamingMs,
			)
			if sc < 0 {
				continue
			}
			if sc > bestScore || (sc == bestScore && diffMs < bestDiff) {
				bestScore = sc
				bestDiff = diffMs
				bestKey = k
			}
		}
		if bestKey == "" {
			continue
		}
		ev := m.usage[bestKey]
		dur, ttft, stream, updated := mergeTimingTriple(
			ev.DurationMs, ev.TTFTMs, ev.StreamingMs,
			patch.DurationMs, patch.TTFTMs, patch.StreamingMs,
		)
		if updated {
			ev.DurationMs = dur
			ev.TTFTMs = ttft
			ev.StreamingMs = stream
		}
		if ev.ResponseModel == "" && patch.ResponseModel != "" {
			ev.ResponseModel = patch.ResponseModel
			updated = true
		}
		if updated {
			m.usage[bestKey] = ev
			accepted++
		}
	}
	for _, rawSnap := range req.ContextSnapshots {
		snap, ok := sanitizeContextBreakdown(rawSnap, now)
		if !ok {
			continue
		}
		sk := sessionKey{req.MachineID, snap.Agent, snap.SessionID}
		if prev, exists := m.contextSnapshots[sk]; exists {
			if snap.UpdatedAt.Before(prev.UpdatedAt) {
				continue
			}
			if snap.Model == "" {
				snap.Model = prev.Model
			}
			if snap.ContextLimit == 0 {
				snap.ContextLimit = prev.ContextLimit
			}
			if snap.RequestBudget == 0 {
				snap.RequestBudget = prev.RequestBudget
			}
			if contextBreakdownEqual(prev, snap) {
				continue
			}
		}
		m.contextSnapshots[sk] = snap
		accepted++
	}
	return accepted, duplicates
}

func (m *Memory) UsageSummary(q apitypes.UsageQuery) apitypes.UsageSummaryResponse {
	m.mu.RLock()
	defer m.mu.RUnlock()
	byCost := map[usageCostKey]usageCostBucket{}
	timingAgg := &TimingAggregator{}
	for _, e := range m.usage {
		if !eventMatches(e, q) {
			continue
		}
		addEventToCostMap(byCost, e)
		timingAgg.AddEvent(e)
	}
	resp := finalizeSummaryFromCostMap(m.LookupModelPrice, q, byCost)
	if resp.EventCount > 0 {
		timingAgg.ApplyTo(&resp.UsageMetrics)
	}
	return resp
}

func (m *Memory) UsageBreakdown(q apitypes.UsageQuery) apitypes.UsageBreakdownResponse {
	m.mu.RLock()
	defer m.mu.RUnlock()
	groupBy := validateGroupBy(q.GroupBy)
	if groupBy == "session" {
		return m.usageBreakdownBySessionLocked(q)
	}
	groups := map[string]map[usageCostKey]usageCostBucket{}
	timings := map[string]*TimingAggregator{}
	resolveProjectKey := func(e apitypes.UsageEvent) string {
		name := ""
		if mac, ok := m.machines[e.MachineID]; ok {
			name = mac.MachineName
		}
		cwd, display := "", ""
		sk := sessionKey{e.MachineID, e.Agent, e.SessionID}
		if p, ok := m.sessionProjects[sk]; ok {
			if p.MachineName != "" {
				name = p.MachineName
			}
			cwd = p.Cwd
			display = p.DisplayName
		} else if sess, ok := m.sessions[sk]; ok {
			if sess.MachineName != "" {
				name = sess.MachineName
			}
			cwd = sess.Cwd
			display = sess.DisplayName
		}
		return projectGroupKey(e.MachineID, name, cwd, display, e.SessionID)
	}
	resolveMachineKey := func(e apitypes.UsageEvent) string {
		if mac, ok := m.machines[e.MachineID]; ok && strings.TrimSpace(mac.MachineName) != "" {
			return strings.TrimSpace(mac.MachineName)
		}
		return nonEmptyGroupPart(e.MachineID)
	}
	tzDur := time.Duration(clampTZOffsetMin(q.TZOffsetMin)) * time.Minute
	for _, e := range m.usage {
		if !eventMatches(e, q) {
			continue
		}
		var gk string
		switch groupBy {
		case "project":
			gk = resolveProjectKey(e)
		case "day_project":
			gk = e.OccurredAt.UTC().Add(tzDur).Format("2006-01-02") + "|" + resolveProjectKey(e)
		case "hour_project":
			gk = e.OccurredAt.UTC().Add(tzDur).Format("2006-01-02T15") + "|" + resolveProjectKey(e)
		case "machine":
			gk = resolveMachineKey(e)
		case "day_machine":
			gk = e.OccurredAt.UTC().Add(tzDur).Format("2006-01-02") + "|" + resolveMachineKey(e)
		case "hour_machine":
			gk = e.OccurredAt.UTC().Add(tzDur).Format("2006-01-02T15") + "|" + resolveMachineKey(e)
		default:
			gk = groupKeyWithOffset(e, groupBy, q.TZOffsetMin)
		}
		if groups[gk] == nil {
			groups[gk] = map[usageCostKey]usageCostBucket{}
			timings[gk] = &TimingAggregator{}
		}
		addEventToCostMap(groups[gk], e)
		timings[gk].AddEvent(e)
	}
	resp := finalizeBreakdownFromCostMap(m.LookupModelPrice, q, groupBy, groups, nil)
	for i := range resp.Groups {
		if ta := timings[resp.Groups[i].Key]; ta != nil {
			ta.ApplyTo(&resp.Groups[i].UsageMetrics)
		}
	}
	return resp
}

func (m *Memory) usageBreakdownBySessionLocked(q apitypes.UsageQuery) apitypes.UsageBreakdownResponse {
	type sessAgg struct {
		meta     apitypes.UsageSessionMeta
		durMsSum int64
		turnSum  int64
		eventSum int64
		subIDs   map[string]struct{}
		buckets  map[usageCostKey]usageCostBucket
		timing   *TimingAggregator
	}
	byID := map[string]*sessAgg{}
	for _, e := range m.usage {
		if !eventMatches(e, q) {
			continue
		}
		rootSID := e.ParentSessionID
		if rootSID == "" {
			if sess, ok := m.sessions[sessionKey{e.MachineID, e.Agent, e.SessionID}]; ok && sess.ParentSessionID != "" {
				rootSID = sess.ParentSessionID
			}
		}
		if rootSID == "" {
			rootSID = e.SessionID
		}
		if rootSID == "" {
			rootSID = "unknown"
		}
		idKey := e.MachineID + "\x00" + e.Agent + "\x00" + rootSID
		agg := byID[idKey]
		if agg == nil {
			mname := e.MachineID
			if mac, ok := m.machines[e.MachineID]; ok && strings.TrimSpace(mac.MachineName) != "" {
				mname = mac.MachineName
			}
			sk := sessionKey{e.MachineID, e.Agent, rootSID}
			title, cwd := "", ""
			if sp, ok := m.sessionProjects[sk]; ok {
				title = sp.DisplayName
				cwd = sp.Cwd
			}
			if sess, ok := m.sessions[sk]; ok {
				if title == "" {
					title = sess.DisplayName
				}
				if cwd == "" {
					cwd = sess.Cwd
				}
			}
			agg = &sessAgg{
				meta: apitypes.UsageSessionMeta{
					MachineID:   e.MachineID,
					MachineName: mname,
					Agent:       e.Agent,
					SessionID:   rootSID,
					Title:       title,
					Cwd:         cwd,
				},
				subIDs:  map[string]struct{}{},
				buckets: map[usageCostKey]usageCostBucket{},
				timing:  &TimingAggregator{},
			}
			byID[idKey] = agg
		}
		if agg.meta.Title == "" && e.SessionTitle != "" {
			agg.meta.Title = e.SessionTitle
		}
		if agg.meta.Cwd == "" && e.Cwd != "" {
			agg.meta.Cwd = e.Cwd
		}
		if agg.meta.FirstAt.IsZero() || e.OccurredAt.Before(agg.meta.FirstAt) {
			agg.meta.FirstAt = e.OccurredAt.UTC()
		}
		if agg.meta.LastAt.IsZero() || e.OccurredAt.After(agg.meta.LastAt) {
			agg.meta.LastAt = e.OccurredAt.UTC()
		}
		agg.durMsSum += e.DurationMs
		if e.IsTurnStart {
			agg.turnSum++
		}
		agg.eventSum++
		if e.SessionID != "" && e.SessionID != rootSID {
			agg.subIDs[e.SessionID] = struct{}{}
		}
		addEventToCostMap(agg.buckets, e)
		agg.timing.AddEvent(e)
	}
	groups := map[string]map[usageCostKey]usageCostBucket{}
	metaByKey := map[string]*apitypes.UsageSessionMeta{}
	timingByKey := map[string]*TimingAggregator{}
	for _, agg := range byID {
		meta := agg.meta
		if meta.Title == "" && meta.Cwd != "" {
			norm := strings.ReplaceAll(meta.Cwd, "\\", "/")
			parts := strings.Split(strings.Trim(norm, "/"), "/")
			if len(parts) > 0 && parts[len(parts)-1] != "" {
				meta.Title = parts[len(parts)-1]
			}
		}
		if agg.durMsSum > 0 {
			meta.DurationSec = (agg.durMsSum + 500) / 1000
		} else if !meta.FirstAt.IsZero() && !meta.LastAt.IsZero() && meta.LastAt.After(meta.FirstAt) {
			meta.DurationSec = int64(meta.LastAt.Sub(meta.FirstAt).Seconds())
		}
		if agg.turnSum > 0 {
			meta.TurnCount = agg.turnSum
		} else {
			meta.TurnCount = agg.eventSum
		}
		meta.SubagentCount = int64(len(agg.subIDs))
		gkey := sessionBreakdownKey(meta.MachineName, meta.Agent, meta.SessionID, meta.Title)
		groups[gkey] = agg.buckets
		timingByKey[gkey] = agg.timing
		mc := meta
		metaByKey[gkey] = &mc
	}
	resp := finalizeBreakdownFromCostMap(m.LookupModelPrice, q, "session", groups, metaByKey)
	for i := range resp.Groups {
		if ta := timingByKey[resp.Groups[i].Key]; ta != nil {
			ta.ApplyTo(&resp.Groups[i].UsageMetrics)
		}
	}
	return resp
}

func (m *Memory) SessionUsage(q apitypes.SessionUsageQuery) apitypes.SessionUsageResponse {
	m.mu.RLock()
	defer m.mu.RUnlock()
	machineID := strings.TrimSpace(q.MachineID)
	agent := strings.ToLower(strings.TrimSpace(q.Agent))
	sessionID := strings.TrimSpace(q.SessionID)
	var matched []apitypes.UsageEvent
	for _, e := range m.usage {
		if machineID != "" && e.MachineID != machineID {
			continue
		}
		if agent != "" && !strings.EqualFold(e.Agent, agent) {
			continue
		}
		if sessionID != "" && e.SessionID != sessionID && e.ParentSessionID != sessionID {
			continue
		}
		matched = append(matched, e)
	}
	resp := buildSessionUsageResponse(m.LookupModelPrice, q, matched)
	if resp.Meta != nil {
		ag := resp.Meta.Agent
		if ag == "" {
			ag = agent
		}
		mname := machineID
		if mac, ok := m.machines[machineID]; ok && strings.TrimSpace(mac.MachineName) != "" {
			mname = mac.MachineName
		}
		title, cwd := "", ""
		sk := sessionKey{machineID, ag, sessionID}
		if sp, ok := m.sessionProjects[sk]; ok {
			title, cwd = sp.DisplayName, sp.Cwd
		}
		if ss, ok := m.sessions[sk]; ok {
			if title == "" {
				title = ss.DisplayName
			}
			if cwd == "" {
				cwd = ss.Cwd
			}
		}
		resp.Meta.MachineName = mname
		resp.Meta.Title = fallbackSessionTitle(title, cwd, sessionID)
		resp.Meta.Cwd = cwd
		for i := range resp.Subagents {
			subK := sessionKey{machineID, ag, resp.Subagents[i].SessionID}
			st, sc := resp.Subagents[i].Title, ""
			if sp, ok := m.sessionProjects[subK]; ok {
				if st == "" {
					st = sp.DisplayName
				}
				sc = sp.Cwd
			}
			resp.Subagents[i].Title = fallbackSessionTitle(st, sc, resp.Subagents[i].SessionID)
		}
		if snap, ok := m.contextSnapshots[sk]; ok {
			copySnap := snap
			enrichContextBreakdownLimit(m.LookupModelPrice, &copySnap, &resp)
			resp.ContextBreakdown = &copySnap
		}
	} else {
		var best *apitypes.SessionContextBreakdown
		for k, snap := range m.contextSnapshots {
			if k.MachineID == machineID && k.SessionID == sessionID && (agent == "" || k.Agent == agent) {
				if best == nil || snap.UpdatedAt.After(best.UpdatedAt) {
					c := snap
					best = &c
				}
			}
		}
		if best != nil {
			enrichContextBreakdownLimit(m.LookupModelPrice, best, &resp)
			resp.ContextBreakdown = best
		}
	}
	return resp
}

func (m *Memory) RebuildSessionRollups() error { return nil }

func (m *Memory) ListSessionHistory(q apitypes.SessionHistoryQuery) apitypes.SessionHistoryResponse {
	m.mu.RLock()
	defer m.mu.RUnlock()

	limit := q.Limit
	if limit <= 0 {
		limit = 30
	}
	if limit > 100 {
		limit = 100
	}
	offset := q.Offset
	if offset < 0 {
		offset = 0
	}

	type agg struct {
		item    apitypes.SessionHistoryItem
		durMs   int64
		turns   int64
		events  int64
		models  map[string]struct{}
		subIDs  map[string]struct{}
		buckets map[usageCostKey]usageCostBucket
		timing  *TimingAggregator
	}
	byKey := map[string]*agg{}
	for _, e := range m.usage {
		if q.MachineID != "" && e.MachineID != q.MachineID {
			continue
		}
		if q.Agent != "" && !strings.EqualFold(e.Agent, q.Agent) {
			continue
		}
		sid := e.SessionID
		parentSID := e.ParentSessionID
		if q.RollupSubagents {
			if parentSID == "" {
				if sess, ok := m.sessions[sessionKey{e.MachineID, e.Agent, e.SessionID}]; ok && sess.ParentSessionID != "" {
					parentSID = sess.ParentSessionID
				}
			}
			if parentSID != "" {
				sid = parentSID
			}
			parentSID = ""
		}
		if sid == "" {
			sid = "unknown"
		}
		gk := e.MachineID + "\x00" + e.Agent + "\x00" + sid
		a := byKey[gk]
		if a == nil {
			mname := e.MachineID
			if mac, ok := m.machines[e.MachineID]; ok && strings.TrimSpace(mac.MachineName) != "" {
				mname = mac.MachineName
			}
			sk := sessionKey{e.MachineID, e.Agent, sid}
			title, cwd := "", ""
			if sp, ok := m.sessionProjects[sk]; ok {
				title, cwd = sp.DisplayName, sp.Cwd
			}
			if ss, ok := m.sessions[sk]; ok {
				if title == "" {
					title = ss.DisplayName
				}
				if cwd == "" {
					cwd = ss.Cwd
				}
			}
			a = &agg{
				item: apitypes.SessionHistoryItem{
					MachineID:       e.MachineID,
					MachineName:     mname,
					Agent:           e.Agent,
					SessionID:       sid,
					ParentSessionID: parentSID,
					Title:           title,
					Cwd:             cwd,
				},
				models:  map[string]struct{}{},
				subIDs:  map[string]struct{}{},
				buckets: map[usageCostKey]usageCostBucket{},
				timing:  &TimingAggregator{},
			}
			byKey[gk] = a
		}
		if a.item.Title == "" && e.SessionTitle != "" {
			a.item.Title = e.SessionTitle
		}
		if a.item.Cwd == "" && e.Cwd != "" {
			a.item.Cwd = e.Cwd
		}
		if a.item.FirstAt.IsZero() || e.OccurredAt.Before(a.item.FirstAt) {
			a.item.FirstAt = e.OccurredAt.UTC()
		}
		if a.item.LastAt.IsZero() || e.OccurredAt.After(a.item.LastAt) {
			a.item.LastAt = e.OccurredAt.UTC()
		}
		if e.Model != "" && !isUnknownUsageModel(e.Model) {
			a.models[e.Model] = struct{}{}
		}
		a.durMs += e.DurationMs
		if e.IsTurnStart {
			a.turns++
		}
		a.events++
		if q.RollupSubagents && e.SessionID != "" && e.SessionID != sid {
			a.subIDs[e.SessionID] = struct{}{}
		}
		addEventToCostMap(a.buckets, e)
		a.timing.AddEvent(e)
	}

	kw := strings.ToLower(strings.TrimSpace(q.Query))
	var all []apitypes.SessionHistoryItem
	for _, a := range byKey {
		it := a.item
		it.Title = fallbackSessionTitle(it.Title, it.Cwd, it.SessionID)
		if !q.From.IsZero() && it.LastAt.Before(q.From) {
			continue
		}
		if !q.To.IsZero() && it.FirstAt.After(q.To) {
			continue
		}
		ms := make([]string, 0, len(a.models))
		for mn := range a.models {
			ms = append(ms, mn)
		}
		sort.Strings(ms)
		it.Models = ms
		if kw != "" {
			hay := strings.ToLower(it.Title + " " + it.Cwd + " " + strings.Join(ms, " ") + " " + it.MachineName + " " + it.SessionID)
			if !strings.Contains(hay, kw) {
				continue
			}
		}
		metrics, _ := finalizeMetricsFromCostMap(m.LookupModelPrice, a.buckets)
		a.timing.ApplyTo(&metrics)
		it.UsageMetrics = metrics
		if a.durMs > 0 {
			it.DurationSec = (a.durMs + 500) / 1000
		} else if !it.FirstAt.IsZero() && !it.LastAt.IsZero() && it.LastAt.After(it.FirstAt) {
			it.DurationSec = int64(it.LastAt.Sub(it.FirstAt).Seconds())
		}
		if a.turns > 0 {
			it.TurnCount = a.turns
		} else {
			it.TurnCount = a.events
		}
		it.SubagentCount = int64(len(a.subIDs))
		all = append(all, it)
	}

	sortMode := normalizeHistorySort(q.Sort)
	sort.Slice(all, func(i, j int) bool {
		switch sortMode {
		case "real_usage":
			if all[i].RealUsage != all[j].RealUsage {
				return all[i].RealUsage > all[j].RealUsage
			}
		case "cost":
			ci, cj := -1.0, -1.0
			if all[i].EstimatedCostUSD != nil {
				ci = *all[i].EstimatedCostUSD
			}
			if all[j].EstimatedCostUSD != nil {
				cj = *all[j].EstimatedCostUSD
			}
			if ci != cj {
				return ci > cj
			}
		case "duration":
			if all[i].DurationSec != all[j].DurationSec {
				return all[i].DurationSec > all[j].DurationSec
			}
		case "tps":
			ti, tj := -1.0, -1.0
			if all[i].AvgTPS != nil {
				ti = *all[i].AvgTPS
			}
			if all[j].AvgTPS != nil {
				tj = *all[j].AvgTPS
			}
			if ti != tj {
				return ti > tj
			}
		}
		if !all[i].LastAt.Equal(all[j].LastAt) {
			return all[i].LastAt.After(all[j].LastAt)
		}
		return all[i].SessionID < all[j].SessionID
	})

	total := len(all)
	if offset >= total {
		return apitypes.SessionHistoryResponse{
			Items:   []apitypes.SessionHistoryItem{},
			Total:   total,
			Limit:   limit,
			Offset:  offset,
			HasMore: false,
		}
	}
	end := offset + limit
	if end > total {
		end = total
	}
	page := all[offset:end]
	return apitypes.SessionHistoryResponse{
		Items:   page,
		Total:   total,
		Limit:   limit,
		Offset:  offset,
		HasMore: end < total,
	}
}

func (m *Memory) Cleanup(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) (historyDeleted int, machinesOffline int) {
	res := m.CleanupReturning(maxAgeSeconds, maxCount, machineOfflineAfter)
	return res.HistoryDeleted, len(res.OfflineMachines)
}

func (m *Memory) CleanupReturning(maxAgeSeconds int64, maxCount int, machineOfflineAfter int64) CleanupResult {
	m.mu.Lock()
	defer m.mu.Unlock()
	now := time.Now().UTC()
	var res CleanupResult
	if maxAgeSeconds > 0 {
		cut := now.Add(-time.Duration(maxAgeSeconds) * time.Second)
		kept := m.history[:0]
		for _, h := range m.history {
			if h.At.Before(cut) {
				res.HistoryDeleted++
				continue
			}
			kept = append(kept, h)
		}
		m.history = kept
	}
	if maxCount > 0 && len(m.history) > maxCount {
		extra := len(m.history) - maxCount
		res.HistoryDeleted += extra
		m.history = m.history[extra:]
	}
	if machineOfflineAfter > 0 {
		cut := now.Add(-time.Duration(machineOfflineAfter) * time.Second)
		for id, mac := range m.machines {
			if mac.Online && mac.LastSeenAt.Before(cut) {
				mac.Online = false
				m.machines[id] = mac
				res.OfflineMachines = append(res.OfflineMachines, mac)
			}
		}
	}
	// 设备离线后，将其停留在「工作中 / 需确认」的会话重置为空闲并清空计时，保留「已完成」记录。
	for key, sess := range m.sessions {
		mac, ok := m.machines[key.MachineID]
		if !ok || mac.Online {
			continue
		}
		if sess.State != apitypes.StateWorking && sess.State != apitypes.StateConfirm {
			continue
		}
		from := sess.State
		if mac.MachineName != "" {
			sess.MachineName = mac.MachineName
		}
		effectiveTitle := extractSessionTitleFromStatus(sess)
		if effectiveTitle == "" {
			effectiveTitle = sess.Message
		}
		sess.State = apitypes.StateIdle
		sess.AttentionReason = ""
		sess.StartedAt = nil
		sess.RealUsage = m.realUsageLocked(sess.MachineID, sess.Agent, sess.SessionID)
		m.sessions[key] = sess
		m.appendHistoryLocked(apitypes.HistoryEntry{
			MachineID:   sess.MachineID,
			MachineName: sess.MachineName,
			Agent:       sess.Agent,
			SessionID:   sess.SessionID,
			DisplayName: sess.DisplayName,
			FromState:   from,
			ToState:     apitypes.StateIdle,
			Message:     effectiveTitle,
			Detail:      "设备离线，已自动结束运行中状态",
			At:          now,
		})
		res.ResetSessions = append(res.ResetSessions, sess)
	}
	m.pruneExpiredMCPCallsLocked(now)
	return res
}
