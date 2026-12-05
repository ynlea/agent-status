package monitor

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// pi working/idle thresholds for pure passive file scanning (inferred working <-> idle only).
const (
	piWorkingStale = 2 * time.Minute
	piIdleDrop     = 24 * time.Hour
	piIdleRevive   = 45 * time.Second
)

// ScanPi walks the pi sessions root (~/.pi/agent/sessions) and derives inferred
// working/idle sessions directly from jsonl files. Exact realtime transitions are
// handled via the unified marker bus (~/.agent-status/markers/pi/) in StateEngine.
func ScanPi(root string) ([]apitypes.Session, error) {
	if root == "" {
		return nil, nil
	}
	var sessions []apitypes.Session
	now := time.Now().UTC()
	err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if !strings.HasSuffix(d.Name(), ".jsonl") {
			return nil
		}
		if s, ok := loadPiSession(path, now); ok {
			sessions = append(sessions, s)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return sessions, nil
}

// piSessionState accumulates the minimal per-file state during a stream read.
type piSessionState struct {
	sessionID     string
	cwd           string
	name          string
	firstUser     string
	lastAssistant string
	lastModel     string
	lastTime      time.Time
	fileMod       time.Time
}

func (s *piSessionState) applyLine(line string) {
	if line == "" {
		return
	}
	var rec map[string]interface{}
	if json.Unmarshal([]byte(line), &rec) != nil {
		return
	}
	if ts := parseTimeField(rec, "timestamp"); !ts.IsZero() && ts.After(s.lastTime) {
		s.lastTime = ts
	}
	switch typ, _ := rec["type"].(string); typ {
	case "session":
		if s.sessionID == "" {
			s.sessionID = strField(rec, "id")
		}
		if s.cwd == "" {
			s.cwd = strField(rec, "cwd")
		}
	case "session_info":
		if s.name == "" {
			s.name = strings.TrimSpace(strField(rec, "name"))
		}
	case "message":
		msg := mapField(rec, "message")
		if msg == nil {
			return
		}
		switch strField(msg, "role") {
		case "user":
			if s.firstUser == "" {
				s.firstUser = piTextContent(msg["content"])
			}
		case "assistant":
			if text := piTextContent(msg["content"]); text != "" {
				s.lastAssistant = text
			}
			if m := strField(msg, "model"); m != "" {
				s.lastModel = m
			}
		}
	}
}

func piTextContent(content interface{}) string {
	switch c := content.(type) {
	case string:
		return strings.TrimSpace(c)
	case []interface{}:
		var parts []string
		for _, item := range c {
			block, ok := item.(map[string]interface{})
			if !ok {
				continue
			}
			if typ, _ := block["type"].(string); typ == "text" {
				if t := strings.TrimSpace(strField(block, "text")); t != "" {
					parts = append(parts, t)
				}
			}
		}
		return strings.TrimSpace(strings.Join(parts, " "))
	}
	return ""
}

func loadPiSession(path string, now time.Time) (apitypes.Session, bool) {
	f, err := os.Open(path)
	if err != nil {
		return apitypes.Session{}, false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return apitypes.Session{}, false
	}
	fileMod := info.ModTime().UTC()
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
	return st.session(path, fileMod, now)
}

func (s piSessionState) session(path string, fileMod, now time.Time) (apitypes.Session, bool) {
	if s.sessionID == "" {
		return apitypes.Session{}, false
	}
	anchor := fileMod
	if !s.lastTime.IsZero() {
		anchor = s.lastTime
	}
	state := apitypes.StateIdle
	if now.Sub(anchor) <= piWorkingStale {
		state = apitypes.StateWorking
	}
	if state == apitypes.StateIdle && now.Sub(fileMod) <= piIdleRevive {
		state = apitypes.StateWorking
	}
	if state == apitypes.StateIdle && now.Sub(anchor) > piIdleDrop {
		return apitypes.Session{}, false
	}
	display := s.name
	if display == "" {
		if s.firstUser != "" {
			display = ShortSummary(s.firstUser, defaultSummaryRunes)
		} else {
			display = strings.TrimSuffix(filepath.Base(path), ".jsonl")
		}
	}
	message := ""
	if state == apitypes.StateWorking {
		if s.firstUser != "" {
			message = ShortSummary(s.firstUser, defaultSummaryRunes)
		} else if s.lastAssistant != "" {
			message = ShortSummary(s.lastAssistant, defaultSummaryRunes)
		}
	}
	return apitypes.Session{
		Agent:                "pi",
		SessionID:            s.sessionID,
		DisplayName:          display,
		State:                state,
		Confidence:           apitypes.ConfidenceInferred,
		Message:              message,
		Cwd:                  s.cwd,
		LastAssistantMessage: s.lastAssistant,
		Source:               "pi-file",
		UpdatedAt:            anchor.UTC(),
	}, true
}
