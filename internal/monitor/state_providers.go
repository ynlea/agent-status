package monitor

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	passiveWorkingWindow  = 2 * time.Minute
	passiveIdleDrop       = 24 * time.Hour
	clineWorkingStale     = 5 * time.Minute
	clineConfirmStale     = 30 * time.Minute
	clineDoneStale        = 10 * time.Minute
	maxPassiveFilesScan   = 30
	maxStateProviderCache = 512
)

type cachedClineRaw struct {
	size      int64
	modNs     int64
	valid     bool
	taskID    string
	firstTask string
	lastAsst  string
	state     apitypes.SessionState
	reason    string
	lastTS    time.Time
	cwd       string
}

type cachedPiRaw struct {
	size  int64
	modNs int64
	valid bool
	state piSessionState
}

type cachedGenericHeader struct {
	size      int64
	modNs     int64
	sessionID string
	cwd       string
	summary   string
}

type cachedSQLiteRow struct {
	id       string
	parentID string
	display  string
	message  string
	cwd      string
	ts       time.Time
}

type cachedPassiveSQLite struct {
	fp             sqliteFileFingerprint
	fallbackSingle bool
	rows           []cachedSQLiteRow
}

var (
	stateProviderCacheMu sync.Mutex
	clineUICache         = map[string]*cachedClineRaw{}
	piSessionCache       = map[string]*cachedPiRaw{}
	genericHeaderCache   = map[string]*cachedGenericHeader{}
	passiveSQLiteCache   = map[string]*cachedPassiveSQLite{}
)

func providerCacheKey(path string) string {
	clean := filepath.Clean(path)
	if runtime.GOOS == "windows" {
		return strings.ToLower(clean)
	}
	return clean
}

// scanClineFamilyStates derives structured exact 4-state sessions from Cline / Roo / Kilo
// VS Code globalStorage ui_messages.json and Cline CLI ~/.cline/data/sessions/*.messages.json.
func scanClineFamilyStates(agent string, roots []string, now time.Time) []apitypes.Session {
	if len(roots) == 0 {
		return nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	uiFiles, cliFiles, _ := CollectClineFamilyFiles(roots, agent)
	var out []apitypes.Session
	seen := make(map[string]struct{})

	for _, path := range uiFiles {
		fi, err := os.Stat(path)
		if err != nil || fi.IsDir() || now.Sub(fi.ModTime().UTC()) > passiveIdleDrop {
			continue
		}
		if sess, ok := parseClineUIMessagesState(path, agent, fi.ModTime().UTC(), now); ok {
			if _, dup := seen[sess.SessionID]; !dup {
				seen[sess.SessionID] = struct{}{}
				out = append(out, sess)
			}
		}
	}

	for _, path := range cliFiles {
		fi, err := os.Stat(path)
		if err != nil || fi.IsDir() || now.Sub(fi.ModTime().UTC()) > passiveIdleDrop {
			continue
		}
		if sess, ok := parseClineCLIMessagesState(path, agent, fi.ModTime().UTC(), now); ok {
			if _, dup := seen[sess.SessionID]; !dup {
				seen[sess.SessionID] = struct{}{}
				out = append(out, sess)
			}
		}
	}
	return out
}

func parseClineUIMessagesState(path, agent string, fileMod, now time.Time) (apitypes.Session, bool) {
	raw, ok := loadClineUIMessagesRawCached(path, fileMod)
	if !ok {
		return apitypes.Session{}, false
	}

	state := raw.state
	reason := raw.reason
	lastTS := raw.lastTS
	if lastTS.IsZero() {
		lastTS = fileMod
	}

	// Apply structured staleness windows in memory against current now.
	age := now.Sub(lastTS)
	switch state {
	case apitypes.StateWorking:
		if age > clineWorkingStale {
			state = apitypes.StateIdle
		}
	case apitypes.StateConfirm:
		if age > clineConfirmStale {
			state = apitypes.StateIdle
			reason = ""
		}
	case apitypes.StateDone:
		if age > clineDoneStale {
			state = apitypes.StateIdle
		}
	}
	if state == apitypes.StateIdle && now.Sub(fileMod) > passiveIdleDrop {
		return apitypes.Session{}, false
	}
	if state != apitypes.StateConfirm {
		reason = ""
	}

	display := ""
	if raw.cwd != "" {
		display = filepath.Base(raw.cwd)
	} else if raw.firstTask != "" {
		display = ShortSummary(raw.firstTask, defaultSummaryRunes)
	} else {
		display = raw.taskID
	}
	msg := ShortSummary(raw.firstTask, defaultSummaryRunes)
	if msg == "" && state == apitypes.StateConfirm {
		msg = reason
	}

	return apitypes.Session{
		Agent:                agent,
		SessionID:            raw.taskID,
		DisplayName:          display,
		State:                state,
		Confidence:           apitypes.ConfidenceExact,
		AttentionReason:      reason,
		Message:              msg,
		Cwd:                  raw.cwd,
		LastAssistantMessage: raw.lastAsst,
		Source:               agent + "-task-log",
		UpdatedAt:            lastTS.UTC(),
	}, true
}

func loadClineUIMessagesRawCached(path string, fileMod time.Time) (*cachedClineRaw, bool) {
	fi, err := os.Stat(path)
	if err != nil || fi.IsDir() {
		return nil, false
	}
	size := fi.Size()
	modNs := fi.ModTime().UnixNano()
	key := providerCacheKey(path)

	stateProviderCacheMu.Lock()
	prev := clineUICache[key]
	stateProviderCacheMu.Unlock()
	if prev != nil && prev.size == size && prev.modNs == modNs {
		return prev, prev.valid
	}

	entry := &cachedClineRaw{size: size, modNs: modNs}
	data, err := os.ReadFile(path)
	if err == nil && len(data) > 0 {
		var entries []map[string]interface{}
		if json.Unmarshal(data, &entries) == nil && len(entries) > 0 {
			taskDir := filepath.Dir(path)
			taskID := filepath.Base(taskDir)
			if taskID == "" || taskID == "." {
				taskID = MarkerSessionHash(path)
			}
			var firstTask, lastAsst string
			state := apitypes.StateIdle
			reason := ""
			lastTS := fileMod

			for _, item := range entries {
				if ts := parseClineEntryTS(item); !ts.IsZero() && ts.After(lastTS) {
					lastTS = ts
				}
				typ := strings.ToLower(strings.TrimSpace(strField(item, "type")))
				say := strings.ToLower(strings.TrimSpace(strField(item, "say")))
				ask := strings.ToLower(strings.TrimSpace(strField(item, "ask")))
				text := strings.TrimSpace(strField(item, "text"))
				partial, _ := item["partial"].(bool)

				switch typ {
				case "say":
					switch say {
					case "task":
						if firstTask == "" && text != "" {
							firstTask = text
						}
						state = apitypes.StateWorking
						reason = ""
					case "completion_result":
						if text != "" {
							lastAsst = text
						}
						if partial {
							state = apitypes.StateWorking
							reason = ""
						} else {
							state = apitypes.StateDone
							reason = ""
						}
					case "api_req_started":
						state, reason = classifyClineAPIReqStarted(text)
					case "text", "reasoning", "command_output", "tool", "user_feedback", "user_feedback_diff":
						if say == "text" && text != "" {
							lastAsst = text
						}
						state = apitypes.StateWorking
						reason = ""
					case "error":
						state = apitypes.StateIdle
						reason = ""
					}
				case "ask":
					switch ask {
					case "completion_result":
						if text != "" {
							lastAsst = text
						}
						state = apitypes.StateDone
						reason = ""
					case "resume_task", "resume_completed_task":
						state = apitypes.StateIdle
						reason = ""
					case "command", "command_output":
						state = apitypes.StateConfirm
						reason = "等待命令审批"
					case "tool", "use_mcp_server", "browser_action_launch":
						state = apitypes.StateConfirm
						reason = "等待工具审批"
					case "plan_mode_respond":
						state = apitypes.StateConfirm
						reason = "等待方案审批"
					case "followup":
						state = apitypes.StateConfirm
						reason = "等待用户提问"
					case "api_req_failed", "mistake_limit_reached":
						state = apitypes.StateConfirm
						reason = "等待错误处理"
					default:
						state = apitypes.StateConfirm
						reason = "等待确认"
					}
				}
			}

			entry.valid = true
			entry.taskID = taskID
			entry.firstTask = firstTask
			entry.lastAsst = lastAsst
			entry.state = state
			entry.reason = reason
			entry.lastTS = lastTS
			entry.cwd = readClineTaskCwd(taskDir)
		}
	}

	stateProviderCacheMu.Lock()
	if len(clineUICache) >= maxStateProviderCache {
		clineUICache = map[string]*cachedClineRaw{}
	}
	clineUICache[key] = entry
	stateProviderCacheMu.Unlock()
	return entry, entry.valid
}

func classifyClineAPIReqStarted(text string) (apitypes.SessionState, string) {
	if !strings.HasPrefix(text, "{") {
		return apitypes.StateWorking, ""
	}
	var payload map[string]interface{}
	if json.Unmarshal([]byte(text), &payload) != nil {
		return apitypes.StateWorking, ""
	}
	if cancel := strings.TrimSpace(strField(payload, "cancelReason")); cancel != "" {
		return apitypes.StateIdle, ""
	}
	return apitypes.StateWorking, ""
}

func parseClineEntryTS(entry map[string]interface{}) time.Time {
	if v, ok := entry["ts"]; ok {
		switch n := v.(type) {
		case float64:
			if n > 1e12 {
				return time.UnixMilli(int64(n)).UTC()
			}
			if n > 1e9 {
				return time.Unix(int64(n), 0).UTC()
			}
		}
	}
	return parseTimeField(entry, "timestamp")
}

func readClineTaskCwd(taskDir string) string {
	metaPath := filepath.Join(taskDir, "task_metadata.json")
	raw, err := os.ReadFile(metaPath)
	if err != nil {
		return ""
	}
	var obj map[string]interface{}
	if json.Unmarshal(raw, &obj) != nil {
		return ""
	}
	if cwd := strings.TrimSpace(firstString(obj, "cwd", "workspace", "workspacePath")); cwd != "" {
		return cwd
	}
	return ""
}

func parseClineCLIMessagesState(path, agent string, fileMod, now time.Time) (apitypes.Session, bool) {
	raw, err := os.ReadFile(path)
	if err != nil || len(raw) == 0 {
		return apitypes.Session{}, false
	}
	var entries []map[string]interface{}
	if json.Unmarshal(raw, &entries) == nil && len(entries) > 0 {
		// Reuse UI message semantics if entries carry ask/say fields.
		hasAskOrSay := false
		for _, e := range entries {
			if strField(e, "ask") != "" || strField(e, "say") != "" {
				hasAskOrSay = true
				break
			}
		}
		if hasAskOrSay {
			sess, ok := parseClineUIMessagesState(path, agent, fileMod, now)
			if ok {
				sess.SessionID = strings.TrimSuffix(filepath.Base(path), ".messages.json")
				return sess, true
			}
		}
	}
	// Fallback to passive inferred working <-> idle.
	sid := strings.TrimSuffix(filepath.Base(path), ".messages.json")
	state := apitypes.StateIdle
	if now.Sub(fileMod) <= passiveWorkingWindow {
		state = apitypes.StateWorking
	}
	return apitypes.Session{
		Agent:       agent,
		SessionID:   sid,
		DisplayName: sid,
		State:       state,
		Confidence:  apitypes.ConfidenceInferred,
		Source:      agent + "-file",
		UpdatedAt:   fileMod.UTC(),
	}, true
}

// scanPassiveAgentStates performs strictly read-only passive file / SQLite WAL activity scanning.
// Returned sessions ALWAYS have Confidence=inferred and ONLY transition between working and idle.
func scanPassiveAgentStates(agent string, roots []string, now time.Time) []apitypes.Session {
	if len(roots) == 0 {
		return nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	switch agent {
	case "pi", "omp", "omo":
		return scanPiFamilyPassive(agent, roots, now)
	case "opencode", "kilo", "zcode":
		return scanOpenCodeFamilyWAL(agent, roots, now)
	case "zed":
		return scanZedThreadsWAL(roots, now)
	case "hermes":
		return scanSQLiteSessionsPassive("hermes", roots, []string{"state.db", "hermes.db", "sessions.db"}, now)
	case "goose":
		return scanSQLiteSessionsPassive("goose", roots, []string{"sessions.db"}, now)
	case "openclaw":
		out := scanSQLiteSessionsPassive("openclaw", roots, []string{"openclaw-agent.sqlite", "sessions.db"}, now)
		if len(out) == 0 {
			out = scanGenericSessionFilesPassive("openclaw", roots, now)
		}
		return out
	case "antigravity":
		return scanAntigravityPassive(roots, now)
	default:
		return scanGenericSessionFilesPassive(agent, roots, now)
	}
}

func scanPiFamilyPassive(agent string, roots []string, now time.Time) []apitypes.Session {
	var out []apitypes.Session
	seen := make(map[string]struct{})
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		_ = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(d.Name(), ".jsonl") {
				return nil
			}
			info, err := d.Info()
			if err != nil || now.Sub(info.ModTime().UTC()) > passiveIdleDrop {
				return nil
			}
			if sess, ok := loadPiSessionPassive(path, agent, info.ModTime().UTC(), now); ok {
				if _, dup := seen[sess.SessionID]; !dup {
					seen[sess.SessionID] = struct{}{}
					out = append(out, sess)
				}
			}
			return nil
		})
	}
	return out
}

func loadPiSessionPassive(path, agent string, fileMod, now time.Time) (apitypes.Session, bool) {
	st, ok := loadPiSessionStateCached(path, fileMod)
	if !ok {
		return apitypes.Session{}, false
	}
	anchor := fileMod
	if !st.lastTime.IsZero() && st.lastTime.After(anchor) {
		anchor = st.lastTime
	}
	if now.Sub(anchor) > passiveIdleDrop && now.Sub(fileMod) > passiveIdleDrop {
		return apitypes.Session{}, false
	}
	state := apitypes.StateIdle
	if now.Sub(fileMod) <= passiveWorkingWindow || now.Sub(anchor) <= passiveWorkingWindow {
		state = apitypes.StateWorking
	}
	display := st.name
	if display == "" {
		if st.cwd != "" {
			display = filepath.Base(st.cwd)
		} else if st.firstUser != "" {
			display = ShortSummary(st.firstUser, defaultSummaryRunes)
		} else {
			display = st.sessionID
		}
	}
	msg := ""
	if state == apitypes.StateWorking {
		if st.firstUser != "" {
			msg = ShortSummary(st.firstUser, defaultSummaryRunes)
		} else if st.lastAssistant != "" {
			msg = ShortSummary(st.lastAssistant, defaultSummaryRunes)
		}
	}
	return apitypes.Session{
		Agent:                agent,
		SessionID:            st.sessionID,
		DisplayName:          display,
		State:                state,
		Confidence:           apitypes.ConfidenceInferred,
		Message:              msg,
		Cwd:                  st.cwd,
		LastAssistantMessage: st.lastAssistant,
		Source:               agent + "-file",
		UpdatedAt:            anchor.UTC(),
	}, true
}

func loadPiSessionStateCached(path string, fileMod time.Time) (piSessionState, bool) {
	fi, err := os.Stat(path)
	if err != nil || fi.IsDir() {
		return piSessionState{}, false
	}
	size := fi.Size()
	modNs := fi.ModTime().UnixNano()
	key := providerCacheKey(path)

	stateProviderCacheMu.Lock()
	prev := piSessionCache[key]
	stateProviderCacheMu.Unlock()
	if prev != nil && prev.size == size && prev.modNs == modNs {
		return prev.state, prev.valid
	}

	entry := &cachedPiRaw{size: size, modNs: modNs}
	f, err := os.Open(path)
	if err == nil {
		st := piSessionState{fileMod: fileMod}
		r := bufio.NewReader(f)
		readOK := true
		for {
			line, readErr := r.ReadString('\n')
			if len(line) > 0 {
				st.applyLine(strings.TrimSpace(line))
			}
			if readErr == io.EOF {
				break
			}
			if readErr != nil {
				readOK = false
				break
			}
		}
		_ = f.Close()
		if readOK {
			if st.sessionID == "" {
				st.sessionID = strings.TrimSuffix(filepath.Base(path), ".jsonl")
			}
			entry.valid = true
			entry.state = st
		}
	}

	stateProviderCacheMu.Lock()
	if len(piSessionCache) >= maxStateProviderCache {
		piSessionCache = map[string]*cachedPiRaw{}
	}
	piSessionCache[key] = entry
	stateProviderCacheMu.Unlock()
	return entry.state, entry.valid
}

func materializePassiveSQLiteSessions(agent, dbPath string, latestMod, now time.Time, snap *cachedPassiveSQLite) []apitypes.Session {
	if snap == nil {
		return nil
	}
	if snap.fallbackSingle {
		return fallbackSingleWALSession(agent, dbPath, latestMod, now)
	}
	out := make([]apitypes.Session, 0, len(snap.rows))
	for _, row := range snap.rows {
		ts := row.ts
		if ts.IsZero() {
			ts = latestMod
		}
		if now.Sub(ts) > passiveIdleDrop {
			continue
		}
		state := apitypes.StateIdle
		if now.Sub(ts) <= passiveWorkingWindow {
			state = apitypes.StateWorking
		}
		out = append(out, apitypes.Session{
			Agent:           agent,
			SessionID:       row.id,
			ParentSessionID: row.parentID,
			DisplayName:     row.display,
			State:           state,
			Confidence:      apitypes.ConfidenceInferred,
			Message:         row.message,
			Cwd:             row.cwd,
			Source:          agent + "-passive",
			UpdatedAt:       ts.UTC(),
		})
	}
	return out
}

func loadPassiveSQLiteCached(agent, dbPath string, now time.Time, queryFn func(db *sql.DB, latestMod time.Time) ([]cachedSQLiteRow, bool)) []apitypes.Session {
	key := agent + "\x00" + providerCacheKey(dbPath)
	stateProviderCacheMu.Lock()
	prev := passiveSQLiteCache[key]
	var prevFP *sqliteFileFingerprint
	if prev != nil {
		cp := prev.fp
		prevFP = &cp
	}
	stateProviderCacheMu.Unlock()

	fp, changed, exists := probeSQLiteFingerprint(dbPath, prevFP)
	if !exists {
		if prev != nil {
			stateProviderCacheMu.Lock()
			delete(passiveSQLiteCache, key)
			stateProviderCacheMu.Unlock()
		}
		return nil
	}
	latestMod := maxUnixNanoTime(fp.modNs, fp.walModNs)
	if now.Sub(latestMod) > passiveIdleDrop {
		return nil
	}
	if !changed && prev != nil {
		return materializePassiveSQLiteSessions(agent, dbPath, latestMod, now, prev)
	}

	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		if prev != nil {
			return materializePassiveSQLiteSessions(agent, dbPath, latestMod, now, prev)
		}
		return nil
	}
	rows, fallbackSingle := queryFn(db, latestMod)
	_ = db.Close()

	entry := &cachedPassiveSQLite{
		fp:             fp,
		fallbackSingle: fallbackSingle,
		rows:           rows,
	}
	stateProviderCacheMu.Lock()
	if len(passiveSQLiteCache) >= maxStateProviderCache {
		passiveSQLiteCache = map[string]*cachedPassiveSQLite{}
	}
	passiveSQLiteCache[key] = entry
	stateProviderCacheMu.Unlock()
	return materializePassiveSQLiteSessions(agent, dbPath, latestMod, now, entry)
}

func scanOpenCodeFamilyWAL(agent string, roots []string, now time.Time) []apitypes.Session {
	dbNames := []string{"opencode.db"}
	switch agent {
	case "kilo":
		dbNames = []string{"kilo.db", "opencode.db"}
	case "zcode":
		dbNames = []string{"zcode.db", "opencode.db", "state.db"}
	}
	dbPaths := findCandidateSQLiteDBs(roots, dbNames)
	var out []apitypes.Session
	seen := make(map[string]struct{})

	for _, dbPath := range dbPaths {
		sessions := loadPassiveSQLiteCached(agent, dbPath, now, queryOpenCodeRows)
		for _, s := range sessions {
			if _, dup := seen[s.SessionID]; !dup {
				seen[s.SessionID] = struct{}{}
				out = append(out, s)
			}
		}
	}
	if len(out) == 0 && agent == "zcode" {
		return scanGenericSessionFilesPassive(agent, roots, now)
	}
	return out
}

func queryOpenCodeRows(db *sql.DB, latestMod time.Time) ([]cachedSQLiteRow, bool) {
	if !sqliteTableExists(db, "session") {
		return nil, true
	}
	hasParent := sqliteColumnExists(db, "session", "parent_id")
	hasDir := sqliteColumnExists(db, "session", "directory")
	hasTimeUpdated := sqliteColumnExists(db, "session", "time_updated")
	hasUpdatedAt := sqliteColumnExists(db, "session", "updated_at")

	timeCol := "''"
	orderCol := "rowid"
	if hasTimeUpdated {
		timeCol = "CAST(time_updated AS TEXT)"
		orderCol = "time_updated"
	} else if hasUpdatedAt {
		timeCol = "CAST(updated_at AS TEXT)"
		orderCol = "updated_at"
	}
	dirCol := "''"
	if hasDir {
		dirCol = "COALESCE(directory,'')"
	}
	parentCol := "''"
	if hasParent {
		parentCol = "COALESCE(parent_id,'')"
	}
	titleCol := "''"
	if sqliteColumnExists(db, "session", "title") {
		titleCol = "COALESCE(title,'')"
	}

	q := "SELECT id, " + titleCol + ", " + dirCol + ", " + parentCol + ", " + timeCol +
		" FROM session ORDER BY " + orderCol + " DESC LIMIT 20"
	rows, err := db.Query(q)
	if err != nil {
		return nil, true
	}
	defer rows.Close()

	var out []cachedSQLiteRow
	for rows.Next() {
		var id, title, dir, parentID, rawTS string
		if err := rows.Scan(&id, &title, &dir, &parentID, &rawTS); err != nil {
			continue
		}
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		ts := parseFlexibleTimestamp(rawTS, latestMod)
		display := strings.TrimSpace(title)
		if display == "" && strings.TrimSpace(dir) != "" {
			display = filepath.Base(dir)
		}
		if display == "" {
			display = id
		}
		out = append(out, cachedSQLiteRow{
			id:       id,
			parentID: strings.TrimSpace(parentID),
			display:  display,
			message:  ShortSummary(title, defaultSummaryRunes),
			cwd:      strings.TrimSpace(dir),
			ts:       ts.UTC(),
		})
	}
	return out, false
}

func scanZedThreadsWAL(roots []string, now time.Time) []apitypes.Session {
	dbPaths := findCandidateSQLiteDBs(roots, []string{"threads.db", "threads.sqlite", "db.sqlite"})
	var out []apitypes.Session
	seen := make(map[string]struct{})
	for _, dbPath := range dbPaths {
		sessions := loadPassiveSQLiteCached("zed", dbPath, now, queryZedThreadRows)
		for _, s := range sessions {
			if _, dup := seen[s.SessionID]; !dup {
				seen[s.SessionID] = struct{}{}
				out = append(out, s)
			}
		}
	}
	return out
}

func queryZedThreadRows(db *sql.DB, latestMod time.Time) ([]cachedSQLiteRow, bool) {
	if !sqliteTableExists(db, "threads") {
		return nil, true
	}
	sumCol := "''"
	if sqliteColumnExists(db, "threads", "summary") {
		sumCol = "COALESCE(summary,'')"
	}
	tsCol := "''"
	orderCol := "rowid"
	if sqliteColumnExists(db, "threads", "updated_at") {
		tsCol = "CAST(updated_at AS TEXT)"
		orderCol = "updated_at"
	}
	q := "SELECT id, " + sumCol + ", " + tsCol + " FROM threads ORDER BY " + orderCol + " DESC LIMIT 20"
	rows, err := db.Query(q)
	if err != nil {
		return nil, true
	}
	defer rows.Close()

	var out []cachedSQLiteRow
	for rows.Next() {
		var id, summary, rawTS string
		if err := rows.Scan(&id, &summary, &rawTS); err != nil {
			continue
		}
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		ts := parseFlexibleTimestamp(rawTS, latestMod)
		display := ShortSummary(summary, defaultSummaryRunes)
		if display == "" {
			display = id
		}
		out = append(out, cachedSQLiteRow{
			id:      id,
			display: display,
			message: ShortSummary(summary, defaultSummaryRunes),
			ts:      ts.UTC(),
		})
	}
	return out, false
}

func scanSQLiteSessionsPassive(agent string, roots []string, dbNames []string, now time.Time) []apitypes.Session {
	dbPaths := findCandidateSQLiteDBs(roots, dbNames)
	var out []apitypes.Session
	seen := make(map[string]struct{})
	for _, dbPath := range dbPaths {
		sessions := loadPassiveSQLiteCached(agent, dbPath, now, queryGenericSQLiteRows)
		for _, s := range sessions {
			if _, dup := seen[s.SessionID]; !dup {
				seen[s.SessionID] = struct{}{}
				out = append(out, s)
			}
		}
	}
	return out
}

func queryGenericSQLiteRows(db *sql.DB, latestMod time.Time) ([]cachedSQLiteRow, bool) {
	table := ""
	for _, candidate := range []string{"sessions", "session", "threads"} {
		if sqliteTableExists(db, candidate) {
			table = candidate
			break
		}
	}
	if table == "" {
		return nil, true
	}
	idCol := "rowid"
	for _, c := range []string{"id", "session_id", "thread_id"} {
		if sqliteColumnExists(db, table, c) {
			idCol = c
			break
		}
	}
	titleCol := "''"
	for _, c := range []string{"title", "description", "name", "summary"} {
		if sqliteColumnExists(db, table, c) {
			titleCol = "COALESCE(" + c + ",'')"
			break
		}
	}
	cwdCol := "''"
	for _, c := range []string{"cwd", "working_dir", "directory", "workspace"} {
		if sqliteColumnExists(db, table, c) {
			cwdCol = "COALESCE(" + c + ",'')"
			break
		}
	}
	tsCol := "''"
	orderCol := "rowid"
	for _, c := range []string{"updated_at", "time_updated", "last_active_at", "modified_at", "started_at", "created_at"} {
		if sqliteColumnExists(db, table, c) {
			tsCol = "CAST(" + c + " AS TEXT)"
			orderCol = c
			break
		}
	}

	q := "SELECT CAST(" + idCol + " AS TEXT), " + titleCol + ", " + cwdCol + ", " + tsCol +
		" FROM " + table + " ORDER BY " + orderCol + " DESC LIMIT 20"
	rows, err := db.Query(q)
	if err != nil {
		return nil, true
	}
	defer rows.Close()

	var out []cachedSQLiteRow
	for rows.Next() {
		var id, title, cwd, rawTS string
		if err := rows.Scan(&id, &title, &cwd, &rawTS); err != nil {
			continue
		}
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		ts := parseFlexibleTimestamp(rawTS, latestMod)
		display := ShortSummary(title, defaultSummaryRunes)
		if display == "" && strings.TrimSpace(cwd) != "" {
			display = filepath.Base(cwd)
		}
		if display == "" {
			display = id
		}
		out = append(out, cachedSQLiteRow{
			id:      id,
			display: display,
			message: ShortSummary(title, defaultSummaryRunes),
			cwd:     strings.TrimSpace(cwd),
			ts:      ts.UTC(),
		})
	}
	return out, false
}

func fallbackSingleWALSession(agent, dbPath string, latestMod, now time.Time) []apitypes.Session {
	if now.Sub(latestMod) > passiveIdleDrop {
		return nil
	}
	state := apitypes.StateIdle
	if now.Sub(latestMod) <= passiveWorkingWindow {
		state = apitypes.StateWorking
	}
	return []apitypes.Session{{
		Agent:       agent,
		SessionID:   agent + "-" + MarkerSessionHash(dbPath)[:10],
		DisplayName: agent,
		State:       state,
		Confidence:  apitypes.ConfidenceInferred,
		Source:      agent + "-passive",
		UpdatedAt:   latestMod.UTC(),
	}}
}

func scanAntigravityPassive(roots []string, now time.Time) []apitypes.Session {
	byID := make(map[string]apitypes.Session)
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		brainDir := root
		if !strings.EqualFold(filepath.Base(root), "brain") {
			brainDir = filepath.Join(root, "brain")
		}
		convs, err := os.ReadDir(brainDir)
		if err != nil {
			continue
		}
		for _, conv := range convs {
			if !conv.IsDir() {
				continue
			}
			cid := conv.Name()
			transcript := filepath.Join(brainDir, cid, ".system_generated", "logs", "transcript.jsonl")
			fi, err := os.Stat(transcript)
			if err != nil || fi.IsDir() {
				continue
			}
			mod := fi.ModTime().UTC()
			if now.Sub(mod) > passiveIdleDrop {
				continue
			}
			// 同一会话同时存在于旧目录与 Orca 迁移槽位时，保留修改时间较新的活跃记录。
			if prev, exists := byID[cid]; exists && !mod.After(prev.UpdatedAt) {
				continue
			}
			state := apitypes.StateIdle
			if now.Sub(mod) <= passiveWorkingWindow {
				state = apitypes.StateWorking
			}
			display := cid
			if len(display) > 12 {
				display = "agy-" + display[:8]
			}
			byID[cid] = apitypes.Session{
				Agent:       "antigravity",
				SessionID:   cid,
				DisplayName: display,
				State:       state,
				Confidence:  apitypes.ConfidenceInferred,
				Source:      "antigravity-file",
				UpdatedAt:   mod,
			}
		}
	}
	out := make([]apitypes.Session, 0, len(byID))
	for _, sess := range byID {
		out = append(out, sess)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].SessionID < out[j].SessionID
	})
	return out
}

type recentFile struct {
	path string
	size int64
	mod  time.Time
}

func scanGenericSessionFilesPassive(agent string, roots []string, now time.Time) []apitypes.Session {
	var candidates []recentFile
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		info, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !info.IsDir() {
			if now.Sub(info.ModTime().UTC()) <= passiveIdleDrop {
				candidates = append(candidates, recentFile{path: root, size: info.Size(), mod: info.ModTime().UTC()})
			}
			continue
		}
		_ = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if d.IsDir() {
				name := strings.ToLower(d.Name())
				if name == "node_modules" || name == ".git" || name == "cache" || name == "subagents" {
					return filepath.SkipDir
				}
				return nil
			}
			low := strings.ToLower(d.Name())
			if !strings.HasSuffix(low, ".jsonl") && !strings.HasSuffix(low, ".json") {
				return nil
			}
			if strings.Contains(low, "settings") || strings.Contains(low, "config") || strings.Contains(low, "cursor") {
				return nil
			}
			fi, err := d.Info()
			if err != nil || fi.Size() == 0 {
				return nil
			}
			mod := fi.ModTime().UTC()
			if now.Sub(mod) > passiveIdleDrop {
				return nil
			}
			candidates = append(candidates, recentFile{path: path, size: fi.Size(), mod: mod})
			return nil
		})
	}
	sort.Slice(candidates, func(i, j int) bool { return candidates[i].mod.After(candidates[j].mod) })
	if len(candidates) > maxPassiveFilesScan {
		candidates = candidates[:maxPassiveFilesScan]
	}

	out := make([]apitypes.Session, 0, len(candidates))
	seen := make(map[string]struct{})
	for _, c := range candidates {
		sid, cwd, summary := peekGenericSessionHeaderCached(c.path, c.size, c.mod.UnixNano())
		if sid == "" {
			sid = strings.TrimSuffix(strings.TrimSuffix(filepath.Base(c.path), ".jsonl"), ".json")
		}
		if sid == "" {
			continue
		}
		if _, dup := seen[sid]; dup {
			continue
		}
		seen[sid] = struct{}{}
		state := apitypes.StateIdle
		if now.Sub(c.mod) <= passiveWorkingWindow {
			state = apitypes.StateWorking
		}
		display := ""
		if cwd != "" {
			display = filepath.Base(cwd)
		} else if summary != "" {
			display = ShortSummary(summary, defaultSummaryRunes)
		} else {
			display = sid
			if len(display) > 24 {
				display = display[:24]
			}
		}
		out = append(out, apitypes.Session{
			Agent:       agent,
			SessionID:   sid,
			DisplayName: display,
			State:       state,
			Confidence:  apitypes.ConfidenceInferred,
			Message:     ShortSummary(summary, defaultSummaryRunes),
			Cwd:         cwd,
			Source:      agent + "-file",
			UpdatedAt:   c.mod,
		})
	}
	return out
}

func peekGenericSessionHeaderCached(path string, size, modNs int64) (sessionID, cwd, summary string) {
	key := providerCacheKey(path)
	stateProviderCacheMu.Lock()
	prev := genericHeaderCache[key]
	stateProviderCacheMu.Unlock()
	if prev != nil {
		// 元信息全部拿到且文件未截断，或大小与修改时间未变时直接命中缓存。
		if prev.sessionID != "" && prev.cwd != "" && prev.summary != "" && size >= prev.size {
			return prev.sessionID, prev.cwd, prev.summary
		}
		if prev.size == size && prev.modNs == modNs {
			return prev.sessionID, prev.cwd, prev.summary
		}
	}

	sessionID, cwd, summary = peekGenericSessionHeader(path)
	stateProviderCacheMu.Lock()
	if len(genericHeaderCache) >= maxStateProviderCache {
		genericHeaderCache = map[string]*cachedGenericHeader{}
	}
	genericHeaderCache[key] = &cachedGenericHeader{
		size:      size,
		modNs:     modNs,
		sessionID: sessionID,
		cwd:       cwd,
		summary:   summary,
	}
	stateProviderCacheMu.Unlock()
	return sessionID, cwd, summary
}

func peekGenericSessionHeader(path string) (sessionID, cwd, summary string) {
	f, err := os.Open(path)
	if err != nil {
		return "", "", ""
	}
	defer f.Close()
	raw, _ := io.ReadAll(io.LimitReader(f, 16*1024))
	if len(raw) == 0 {
		return "", "", ""
	}
	lines := strings.Split(string(raw), "\n")
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" || !strings.HasPrefix(line, "{") {
			continue
		}
		var obj map[string]interface{}
		if json.Unmarshal([]byte(line), &obj) != nil {
			continue
		}
		if sessionID == "" {
			sessionID = firstString(obj, "sessionId", "session_id", "conversation_id", "thread_id", "id")
		}
		if cwd == "" {
			cwd = firstString(obj, "cwd", "workingDirectory", "working_directory", "directory", "projectDir")
		}
		if summary == "" {
			summary = firstString(obj, "title", "summary", "lastPrompt", "prompt")
		}
		if sessionID != "" && cwd != "" && summary != "" {
			break
		}
	}
	return strings.TrimSpace(sessionID), strings.TrimSpace(cwd), strings.TrimSpace(summary)
}

func findCandidateSQLiteDBs(roots []string, preferredNames []string) []string {
	var out []string
	seen := make(map[string]struct{})
	add := func(p string) {
		clean := filepath.Clean(p)
		if _, dup := seen[clean]; dup {
			return
		}
		if fi, err := os.Stat(clean); err == nil && !fi.IsDir() {
			seen[clean] = struct{}{}
			out = append(out, clean)
		}
	}
	for _, root := range roots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		fi, err := os.Stat(root)
		if err != nil {
			continue
		}
		if !fi.IsDir() {
			add(root)
			continue
		}
		for _, name := range preferredNames {
			add(filepath.Join(root, name))
		}
		_ = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return nil
			}
			low := strings.ToLower(d.Name())
			if strings.HasSuffix(low, ".db") || strings.HasSuffix(low, ".sqlite") || strings.HasSuffix(low, ".sqlite3") {
				add(path)
			}
			return nil
		})
	}
	return out
}

func maxUnixNanoTime(a, b int64) time.Time {
	if b > a {
		a = b
	}
	if a <= 0 {
		return time.Time{}
	}
	return time.Unix(0, a).UTC()
}

func parseFlexibleTimestamp(raw string, fallback time.Time) time.Time {
	s := strings.TrimSpace(raw)
	if s == "" {
		return fallback
	}
	if n, err := strconv.ParseInt(s, 10, 64); err == nil {
		switch {
		case n > 1e15:
			return time.UnixMicro(n).UTC()
		case n > 1e12:
			return time.UnixMilli(n).UTC()
		case n > 1e9:
			return time.Unix(n, 0).UTC()
		}
	}
	if f, err := strconv.ParseFloat(s, 64); err == nil && f > 1e9 {
		if f > 1e12 {
			return time.UnixMilli(int64(f)).UTC()
		}
		return time.Unix(int64(f), 0).UTC()
	}
	for _, layout := range []string{
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02 15:04:05.999999999Z07:00",
		"2006-01-02 15:04:05Z07:00",
		"2006-01-02 15:04:05.999999999",
		"2006-01-02 15:04:05",
		"2006-01-02T15:04:05",
	} {
		if t, err := time.Parse(layout, s); err == nil {
			return t.UTC()
		}
	}
	return fallback
}

func parseSQLiteBool(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "1", "true", "t", "yes":
		return true
	default:
		return false
	}
}
