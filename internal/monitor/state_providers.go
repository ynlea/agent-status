package monitor

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	passiveWorkingWindow = 2 * time.Minute
	passiveIdleDrop      = 24 * time.Hour
	clineWorkingStale    = 5 * time.Minute
	clineConfirmStale    = 30 * time.Minute
	clineDoneStale       = 10 * time.Minute
	maxPassiveFilesScan  = 30
)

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
	raw, err := os.ReadFile(path)
	if err != nil || len(raw) == 0 {
		return apitypes.Session{}, false
	}
	var entries []map[string]interface{}
	if err := json.Unmarshal(raw, &entries); err != nil || len(entries) == 0 {
		return apitypes.Session{}, false
	}

	taskDir := filepath.Dir(path)
	taskID := filepath.Base(taskDir)
	if taskID == "" || taskID == "." {
		taskID = MarkerSessionHash(path)
	}

	var firstTask string
	var lastAsst string
	state := apitypes.StateIdle
	reason := ""
	lastTS := fileMod

	for _, entry := range entries {
		if ts := parseClineEntryTS(entry); !ts.IsZero() && ts.After(lastTS) {
			lastTS = ts
		}
		typ := strings.ToLower(strings.TrimSpace(strField(entry, "type")))
		say := strings.ToLower(strings.TrimSpace(strField(entry, "say")))
		ask := strings.ToLower(strings.TrimSpace(strField(entry, "ask")))
		text := strings.TrimSpace(strField(entry, "text"))
		partial, _ := entry["partial"].(bool)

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

	// Apply structured staleness windows.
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

	cwd := readClineTaskCwd(taskDir)
	display := ""
	if cwd != "" {
		display = filepath.Base(cwd)
	} else if firstTask != "" {
		display = ShortSummary(firstTask, defaultSummaryRunes)
	} else {
		display = taskID
	}
	msg := ShortSummary(firstTask, defaultSummaryRunes)
	if msg == "" && state == apitypes.StateConfirm {
		msg = reason
	}

	return apitypes.Session{
		Agent:                agent,
		SessionID:            taskID,
		DisplayName:          display,
		State:                state,
		Confidence:           apitypes.ConfidenceExact,
		AttentionReason:      reason,
		Message:              msg,
		Cwd:                  cwd,
		LastAssistantMessage: lastAsst,
		Source:               agent + "-task-log",
		UpdatedAt:            lastTS.UTC(),
	}, true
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
	f, err := os.Open(path)
	if err != nil {
		return apitypes.Session{}, false
	}
	defer f.Close()
	st := piSessionState{fileMod: fileMod}
	r := bufio.NewReader(f)
	for {
		line, err := r.ReadString('\n')
		if len(line) > 0 {
			st.applyLine(strings.TrimSpace(line))
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return apitypes.Session{}, false
		}
	}
	if st.sessionID == "" {
		st.sessionID = strings.TrimSuffix(filepath.Base(path), ".jsonl")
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
		_, modNs, _, walModNs, ok := statWithWAL(dbPath)
		if !ok {
			continue
		}
		latestMod := maxUnixNanoTime(modNs, walModNs)
		if now.Sub(latestMod) > passiveIdleDrop {
			continue
		}
		db, err := openReadOnlySQLite(dbPath)
		if err != nil {
			continue
		}
		sessions := queryOpenCodeSessions(db, agent, dbPath, latestMod, now)
		_ = db.Close()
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

func queryOpenCodeSessions(db *sql.DB, agent, dbPath string, latestMod, now time.Time) []apitypes.Session {
	if !sqliteTableExists(db, "session") {
		return fallbackSingleWALSession(agent, dbPath, latestMod, now)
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
		return fallbackSingleWALSession(agent, dbPath, latestMod, now)
	}
	defer rows.Close()

	var out []apitypes.Session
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
		if now.Sub(ts) > passiveIdleDrop {
			continue
		}
		state := apitypes.StateIdle
		if now.Sub(ts) <= passiveWorkingWindow {
			state = apitypes.StateWorking
		}
		display := strings.TrimSpace(title)
		if display == "" && strings.TrimSpace(dir) != "" {
			display = filepath.Base(dir)
		}
		if display == "" {
			display = id
		}
		out = append(out, apitypes.Session{
			Agent:           agent,
			SessionID:       id,
			ParentSessionID: strings.TrimSpace(parentID),
			DisplayName:     display,
			State:           state,
			Confidence:      apitypes.ConfidenceInferred,
			Message:         ShortSummary(title, defaultSummaryRunes),
			Cwd:             strings.TrimSpace(dir),
			Source:          agent + "-passive",
			UpdatedAt:       ts.UTC(),
		})
	}
	return out
}

func scanZedThreadsWAL(roots []string, now time.Time) []apitypes.Session {
	dbPaths := findCandidateSQLiteDBs(roots, []string{"threads.db", "threads.sqlite", "db.sqlite"})
	var out []apitypes.Session
	seen := make(map[string]struct{})
	for _, dbPath := range dbPaths {
		_, modNs, _, walModNs, ok := statWithWAL(dbPath)
		if !ok {
			continue
		}
		latestMod := maxUnixNanoTime(modNs, walModNs)
		if now.Sub(latestMod) > passiveIdleDrop {
			continue
		}
		db, err := openReadOnlySQLite(dbPath)
		if err != nil {
			continue
		}
		sessions := queryZedThreads(db, dbPath, latestMod, now)
		_ = db.Close()
		for _, s := range sessions {
			if _, dup := seen[s.SessionID]; !dup {
				seen[s.SessionID] = struct{}{}
				out = append(out, s)
			}
		}
	}
	return out
}

func queryZedThreads(db *sql.DB, dbPath string, latestMod, now time.Time) []apitypes.Session {
	if !sqliteTableExists(db, "threads") {
		return fallbackSingleWALSession("zed", dbPath, latestMod, now)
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
		return fallbackSingleWALSession("zed", dbPath, latestMod, now)
	}
	defer rows.Close()

	var out []apitypes.Session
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
		if now.Sub(ts) > passiveIdleDrop {
			continue
		}
		state := apitypes.StateIdle
		if now.Sub(ts) <= passiveWorkingWindow {
			state = apitypes.StateWorking
		}
		display := ShortSummary(summary, defaultSummaryRunes)
		if display == "" {
			display = id
		}
		out = append(out, apitypes.Session{
			Agent:       "zed",
			SessionID:   id,
			DisplayName: display,
			State:       state,
			Confidence:  apitypes.ConfidenceInferred,
			Message:     ShortSummary(summary, defaultSummaryRunes),
			Source:      "zed-passive",
			UpdatedAt:   ts.UTC(),
		})
	}
	return out
}

func scanSQLiteSessionsPassive(agent string, roots []string, dbNames []string, now time.Time) []apitypes.Session {
	dbPaths := findCandidateSQLiteDBs(roots, dbNames)
	var out []apitypes.Session
	seen := make(map[string]struct{})
	for _, dbPath := range dbPaths {
		_, modNs, _, walModNs, ok := statWithWAL(dbPath)
		if !ok {
			continue
		}
		latestMod := maxUnixNanoTime(modNs, walModNs)
		if now.Sub(latestMod) > passiveIdleDrop {
			continue
		}
		db, err := openReadOnlySQLite(dbPath)
		if err != nil {
			continue
		}
		sessions := queryGenericSQLiteSessions(db, agent, dbPath, latestMod, now)
		_ = db.Close()
		for _, s := range sessions {
			if _, dup := seen[s.SessionID]; !dup {
				seen[s.SessionID] = struct{}{}
				out = append(out, s)
			}
		}
	}
	return out
}

func queryGenericSQLiteSessions(db *sql.DB, agent, dbPath string, latestMod, now time.Time) []apitypes.Session {
	table := ""
	for _, candidate := range []string{"sessions", "session", "threads"} {
		if sqliteTableExists(db, candidate) {
			table = candidate
			break
		}
	}
	if table == "" {
		return fallbackSingleWALSession(agent, dbPath, latestMod, now)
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
		return fallbackSingleWALSession(agent, dbPath, latestMod, now)
	}
	defer rows.Close()

	var out []apitypes.Session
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
		if now.Sub(ts) > passiveIdleDrop {
			continue
		}
		state := apitypes.StateIdle
		if now.Sub(ts) <= passiveWorkingWindow {
			state = apitypes.StateWorking
		}
		display := ShortSummary(title, defaultSummaryRunes)
		if display == "" && strings.TrimSpace(cwd) != "" {
			display = filepath.Base(cwd)
		}
		if display == "" {
			display = id
		}
		out = append(out, apitypes.Session{
			Agent:       agent,
			SessionID:   id,
			DisplayName: display,
			State:       state,
			Confidence:  apitypes.ConfidenceInferred,
			Message:     ShortSummary(title, defaultSummaryRunes),
			Cwd:         strings.TrimSpace(cwd),
			Source:      agent + "-passive",
			UpdatedAt:   ts.UTC(),
		})
	}
	return out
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
				candidates = append(candidates, recentFile{path: root, mod: info.ModTime().UTC()})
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
			candidates = append(candidates, recentFile{path: path, mod: mod})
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
		sid, cwd, summary := peekGenericSessionHeader(c.path)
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
