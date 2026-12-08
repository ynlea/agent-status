package monitor

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// MarkerEntry is the local atomic signal bus schema written by hooks and plugins
// into ~/.agent-status/markers/<agent>/<session_hash>.json (zero network I/O, zero secrets).
type MarkerEntry struct {
	Agent                string                `json:"agent"`
	SessionID            string                `json:"session_id"`
	ParentSessionID      string                `json:"parent_session_id,omitempty"`
	State                apitypes.SessionState `json:"state"`
	Confidence           string                `json:"confidence,omitempty"`
	AttentionReason      string                `json:"attention_reason,omitempty"`
	DisplayName          string                `json:"display_name,omitempty"`
	Message              string                `json:"message,omitempty"`
	LastAssistantMessage string                `json:"last_assistant_message,omitempty"`
	Cwd                  string                `json:"cwd,omitempty"`
	PID                  int                   `json:"pid,omitempty"`
	Source               string                `json:"source,omitempty"`
	UpdatedAt            time.Time             `json:"updated_at"`
	PendingApprovals     int                   `json:"pending_approvals,omitempty"`
	// StopFullyIdle 标记最近一次结束钩子是否明确确认后台任务已全部空闲（如 Antigravity Stop 的 fullyIdle: true）。
	StopFullyIdle bool `json:"stop_fully_idle,omitempty"`
	// WaitingBackground 标记本轮模型回复已结束，但仍有后台命令或后台任务在运行。
	WaitingBackground bool `json:"waiting_background,omitempty"`

	// CrossBoundary marks markers read from a WSL home on Windows; OS PID checks are skipped for these.
	CrossBoundary bool   `json:"-"`
	FilePath      string `json:"-"`
}

// sanitizeAgentSlug normalizes an agent slug for safe directory naming.
func sanitizeAgentSlug(agent string) string {
	s := strings.ToLower(strings.TrimSpace(agent))
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "unknown"
	}
	return b.String()
}

// MarkerSessionHash returns a collision-resistant 16-char hex filename stem for sessionID.
func MarkerSessionHash(sessionID string) string {
	sum := sha256.Sum256([]byte(strings.TrimSpace(sessionID)))
	return hex.EncodeToString(sum[:8])
}

// MarkerPath returns ~/.agent-status/markers/<agent>/<session_hash>.json.
func MarkerPath(markersDir, agent, sessionID string) string {
	return filepath.Join(markersDir, sanitizeAgentSlug(agent), MarkerSessionHash(sessionID)+".json")
}

// WriteMarkerAtomic writes a marker entry via temp file + rename (<1ms, safe under concurrency).
func WriteMarkerAtomic(markersDir string, entry MarkerEntry) (string, error) {
	if strings.TrimSpace(markersDir) == "" {
		return "", fmt.Errorf("markers dir is empty")
	}
	entry.Agent = sanitizeAgentSlug(entry.Agent)
	entry.SessionID = strings.TrimSpace(entry.SessionID)
	if entry.SessionID == "" {
		return "", fmt.Errorf("marker session_id is empty")
	}
	if !entry.State.Valid() {
		entry.State = apitypes.StateIdle
	}
	if entry.Confidence == "" {
		entry.Confidence = apitypes.ConfidenceExact
	}
	if entry.UpdatedAt.IsZero() {
		entry.UpdatedAt = time.Now().UTC()
	} else {
		entry.UpdatedAt = entry.UpdatedAt.UTC()
	}
	if entry.State != apitypes.StateConfirm {
		entry.AttentionReason = ""
	}

	target := MarkerPath(markersDir, entry.Agent, entry.SessionID)
	dir := filepath.Dir(target)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	raw, err := json.Marshal(entry)
	if err != nil {
		return "", err
	}
	raw = append(raw, '\n')

	var nonce [4]byte
	_, _ = rand.Read(nonce[:])
	tmp := fmt.Sprintf("%s.tmp.%d.%s", target, os.Getpid(), hex.EncodeToString(nonce[:]))
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return "", err
	}
	if err := os.Rename(tmp, target); err != nil {
		_ = os.Remove(tmp)
		return "", err
	}
	return target, nil
}

// ReadMarkerFile reads one JSON marker file safely, skipping partial or invalid files.
func ReadMarkerFile(path string) (MarkerEntry, bool) {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return MarkerEntry{}, false
	}
	var entry MarkerEntry
	if err := json.Unmarshal(data, &entry); err != nil {
		return MarkerEntry{}, false
	}
	entry.Agent = sanitizeAgentSlug(entry.Agent)
	entry.SessionID = strings.TrimSpace(entry.SessionID)
	if entry.SessionID == "" || !entry.State.Valid() {
		return MarkerEntry{}, false
	}
	if entry.UpdatedAt.IsZero() {
		if fi, err := os.Stat(path); err == nil {
			entry.UpdatedAt = fi.ModTime().UTC()
		}
	} else {
		entry.UpdatedAt = entry.UpdatedAt.UTC()
	}
	if entry.Confidence == "" {
		entry.Confidence = apitypes.ConfidenceExact
	}
	entry.FilePath = path
	return entry, true
}

// ReadMarker reads the existing marker for (agent, sessionID) if present.
func ReadMarker(markersDir, agent, sessionID string) (MarkerEntry, bool) {
	return ReadMarkerFile(MarkerPath(markersDir, agent, sessionID))
}

// ReadAllMarkers scans all native and cross-boundary marker roots and deduplicates
// by (agent, session_id) keeping the newest UpdatedAt.
func ReadAllMarkers(roots []MarkerRoot) []MarkerEntry {
	byKey := make(map[string]MarkerEntry)
	for _, root := range roots {
		if strings.TrimSpace(root.Dir) == "" {
			continue
		}
		agentDirs, err := os.ReadDir(root.Dir)
		if err != nil {
			continue
		}
		for _, ad := range agentDirs {
			if !ad.IsDir() {
				continue
			}
			agentPath := filepath.Join(root.Dir, ad.Name())
			files, err := os.ReadDir(agentPath)
			if err != nil {
				continue
			}
			for _, f := range files {
				if f.IsDir() {
					continue
				}
				name := f.Name()
				if !strings.HasSuffix(name, ".json") || strings.Contains(name, ".tmp.") {
					continue
				}
				entry, ok := ReadMarkerFile(filepath.Join(agentPath, name))
				if !ok {
					continue
				}
				if entry.Agent == "unknown" {
					entry.Agent = sanitizeAgentSlug(ad.Name())
				}
				entry.CrossBoundary = root.CrossBoundary
				key := entry.Agent + "\x00" + entry.SessionID
				if prev, exists := byKey[key]; !exists || entry.UpdatedAt.After(prev.UpdatedAt) {
					byKey[key] = entry
				}
			}
		}
	}
	out := make([]MarkerEntry, 0, len(byKey))
	for _, e := range byKey {
		out = append(out, e)
	}
	return out
}

// RemoveMarker deletes one marker file if it exists.
func RemoveMarker(markersDir, agent, sessionID string) error {
	err := os.Remove(MarkerPath(markersDir, agent, sessionID))
	if os.IsNotExist(err) {
		return nil
	}
	return err
}

// PruneStaleMarkers deletes marker files older than maxAge to keep ~/.agent-status/markers tidy.
func PruneStaleMarkers(markersDir string, maxAge time.Duration, now time.Time) int {
	if strings.TrimSpace(markersDir) == "" || maxAge <= 0 {
		return 0
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	removed := 0
	agentDirs, err := os.ReadDir(markersDir)
	if err != nil {
		return 0
	}
	for _, ad := range agentDirs {
		if !ad.IsDir() {
			continue
		}
		agentPath := filepath.Join(markersDir, ad.Name())
		files, err := os.ReadDir(agentPath)
		if err != nil {
			continue
		}
		for _, f := range files {
			if f.IsDir() || !strings.HasSuffix(f.Name(), ".json") {
				continue
			}
			full := filepath.Join(agentPath, f.Name())
			entry, ok := ReadMarkerFile(full)
			age := maxAge + time.Second
			if ok && !entry.UpdatedAt.IsZero() {
				age = now.Sub(entry.UpdatedAt)
			} else if info, err := f.Info(); err == nil {
				age = now.Sub(info.ModTime().UTC())
			}
			if age > maxAge {
				if os.Remove(full) == nil {
					removed++
				}
			}
		}
	}
	return removed
}
