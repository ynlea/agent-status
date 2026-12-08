package mcp

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultCallStoreCapacity = 2000
	defaultOutgoingQueueCap  = 2048
	recentCallWindow         = 30 * 24 * time.Hour
)

// CallDetailFilter 用于本地按条件查询已记录的脱敏调用明细。
type CallDetailFilter struct {
	SessionID  string
	ClientKind string
	ProjectID  string
	ServiceID  string
	UpstreamID string
	ToolName   string
	Status     string
	Keyword    string
	Limit      int
	Offset     int
}

// LocalCallStore 维护本地有界脱敏调用详情环、可选 JSONL 持久化以及待上报摘要队列。
type LocalCallStore struct {
	mu           sync.RWMutex
	capacity     int
	persistPath  string
	writtenLines int
	ring         []apitypes.MCPCallDetail
	byID         map[string]apitypes.MCPCallDetail

	pendingQueue []apitypes.MCPCallSummary
	pendingCap   int
	droppedCount int64

	onRecord func(summary apitypes.MCPCallSummary)
}

// NewLocalCallStore 创建本地调用记录存储；若 persistPath 非空则尝试加载历史 JSONL 记录。
func NewLocalCallStore(persistPath string, capacity int, onRecord func(apitypes.MCPCallSummary)) *LocalCallStore {
	if capacity <= 0 {
		capacity = defaultCallStoreCapacity
	}
	s := &LocalCallStore{
		capacity:     capacity,
		persistPath:  strings.TrimSpace(persistPath),
		ring:         make([]apitypes.MCPCallDetail, 0, minInt(capacity, 256)),
		byID:         make(map[string]apitypes.MCPCallDetail),
		pendingQueue: make([]apitypes.MCPCallSummary, 0, 64),
		pendingCap:   defaultOutgoingQueueCap,
		onRecord:     onRecord,
	}
	if s.persistPath != "" {
		s.loadFromDisk()
	}
	return s
}

func (s *LocalCallStore) loadFromDisk() {
	f, err := os.Open(s.persistPath)
	if err != nil {
		return
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	buf := make([]byte, 0, 64*1024)
	scanner.Buffer(buf, 256*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var d apitypes.MCPCallDetail
		if err := json.Unmarshal([]byte(line), &d); err != nil || d.CallID == "" {
			continue
		}
		s.appendMemoryLocked(d)
		s.writtenLines++
	}
}

func (s *LocalCallStore) appendMemoryLocked(d apitypes.MCPCallDetail) {
	if _, exists := s.byID[d.CallID]; exists {
		s.byID[d.CallID] = d
		for i := range s.ring {
			if s.ring[i].CallID == d.CallID {
				s.ring[i] = d
				break
			}
		}
		return
	}
	if len(s.ring) >= s.capacity {
		evicted := s.ring[0]
		s.ring = s.ring[1:]
		delete(s.byID, evicted.CallID)
	}
	s.ring = append(s.ring, d)
	s.byID[d.CallID] = d
}

// Record 保存一条已脱敏的本地调用详情，并将其紧凑摘要入队等待上报中心服务端。
func (s *LocalCallStore) Record(detail apitypes.MCPCallDetail) {
	if s == nil || detail.CallID == "" {
		return
	}
	detail.Redacted = true
	detail.HasDetail = detail.RequestJSON != "" || detail.ResponseJSON != ""
	if detail.OccurredAt.IsZero() {
		detail.OccurredAt = time.Now().UTC()
	}

	s.mu.Lock()
	s.appendMemoryLocked(detail)

	// 入队待上报紧凑摘要（队列满时丢弃最老记录并计数）
	if len(s.pendingQueue) >= s.pendingCap {
		s.pendingQueue = s.pendingQueue[1:]
		s.droppedCount++
	}
	s.pendingQueue = append(s.pendingQueue, detail.MCPCallSummary)

	needCompact := false
	path := s.persistPath
	if path != "" {
		s.writtenLines++
		if s.writtenLines > s.capacity*2 {
			needCompact = true
		}
	}
	var snapshot []apitypes.MCPCallDetail
	if needCompact {
		snapshot = append([]apitypes.MCPCallDetail(nil), s.ring...)
		s.writtenLines = len(snapshot)
	}
	s.mu.Unlock()

	if path != "" {
		if needCompact {
			s.compactDisk(path, snapshot)
		} else {
			s.appendDiskLine(path, detail)
		}
	}

	if s.onRecord != nil {
		s.onRecord(detail.MCPCallSummary)
	}
}

func (s *LocalCallStore) appendDiskLine(path string, detail apitypes.MCPCallDetail) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}
	b, err := json.Marshal(detail)
	if err != nil {
		return
	}
	b = append(b, '\n')
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return
	}
	_, _ = f.Write(b)
	_ = f.Close()
}

func (s *LocalCallStore) compactDisk(path string, items []apitypes.MCPCallDetail) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return
	}
	bw := bufio.NewWriter(f)
	for _, item := range items {
		if b, err := json.Marshal(item); err == nil {
			_, _ = bw.Write(b)
			_ = bw.WriteByte('\n')
		}
	}
	_ = bw.Flush()
	_ = f.Close()
	_ = os.Rename(tmp, path)
}

// Get 按 call_id 读取完整脱敏调用明细。
func (s *LocalCallStore) Get(callID string) (*apitypes.MCPCallDetail, bool) {
	if s == nil || strings.TrimSpace(callID) == "" {
		return nil, false
	}
	s.mu.RLock()
	d, ok := s.byID[strings.TrimSpace(callID)]
	s.mu.RUnlock()
	if !ok {
		return nil, false
	}
	cp := d
	return &cp, true
}

// List 按过滤条件返回最新优先的脱敏调用明细切片。
func (s *LocalCallStore) List(filter CallDetailFilter) []apitypes.MCPCallDetail {
	if s == nil {
		return nil
	}
	limit := filter.Limit
	if limit <= 0 {
		limit = 50
	}
	if limit > 200 {
		limit = 200
	}
	offset := filter.Offset
	if offset < 0 {
		offset = 0
	}
	kw := strings.ToLower(strings.TrimSpace(filter.Keyword))

	s.mu.RLock()
	defer s.mu.RUnlock()

	var matched []apitypes.MCPCallDetail
	// 倒序遍历以保证最新记录在前
	for i := len(s.ring) - 1; i >= 0; i-- {
		d := s.ring[i]
		if filter.SessionID != "" && d.SessionID != filter.SessionID && d.AgentSessionID != filter.SessionID {
			continue
		}
		if filter.ClientKind != "" && !strings.EqualFold(d.ClientKind, filter.ClientKind) {
			continue
		}
		if filter.ProjectID != "" && d.ProjectID != filter.ProjectID {
			continue
		}
		if filter.ServiceID != "" && d.ServiceID != filter.ServiceID {
			continue
		}
		if filter.UpstreamID != "" && d.UpstreamID != filter.UpstreamID {
			continue
		}
		if filter.ToolName != "" && d.ToolName != filter.ToolName && d.OriginalToolName != filter.ToolName {
			continue
		}
		if filter.Status != "" && !strings.EqualFold(d.Status, filter.Status) {
			continue
		}
		if kw != "" {
			if !strings.Contains(strings.ToLower(d.ToolName), kw) &&
				!strings.Contains(strings.ToLower(d.OriginalToolName), kw) &&
				!strings.Contains(strings.ToLower(d.UpstreamID), kw) &&
				!strings.Contains(strings.ToLower(d.ErrorSummary), kw) {
				continue
			}
		}
		matched = append(matched, d)
	}

	sort.SliceStable(matched, func(i, j int) bool {
		return matched[i].OccurredAt.After(matched[j].OccurredAt)
	})
	if offset >= len(matched) {
		return []apitypes.MCPCallDetail{}
	}
	end := offset + limit
	if end > len(matched) {
		end = len(matched)
	}
	return matched[offset:end]
}

// PeekPendingSummaries 取出最多 max 条尚未确认上报的紧凑调用摘要（不删除，待 AckPendingSummaries 后移除）。
func (s *LocalCallStore) PeekPendingSummaries(max int) []apitypes.MCPCallSummary {
	if s == nil {
		return nil
	}
	if max <= 0 {
		max = 200
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if len(s.pendingQueue) == 0 {
		return nil
	}
	n := len(s.pendingQueue)
	if n > max {
		n = max
	}
	out := make([]apitypes.MCPCallSummary, n)
	copy(out, s.pendingQueue[:n])
	return out
}

// AckPendingSummaries 确认已成功上报前 count 条摘要并从出站队列移除。
func (s *LocalCallStore) AckPendingSummaries(count int) {
	if s == nil || count <= 0 {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if count >= len(s.pendingQueue) {
		s.pendingQueue = s.pendingQueue[:0]
		return
	}
	s.pendingQueue = append(s.pendingQueue[:0], s.pendingQueue[count:]...)
}

// RecentToolCallCounts 统计近 30 天每个工具的调用次数，供自动路由代表工具排序使用。
func (s *LocalCallStore) RecentToolCallCounts() map[string]int {
	if s == nil {
		return nil
	}
	cutoff := time.Now().UTC().Add(-recentCallWindow)
	s.mu.RLock()
	defer s.mu.RUnlock()
	counts := make(map[string]int)
	for _, d := range s.ring {
		if d.OccurredAt.Before(cutoff) {
			continue
		}
		orig := d.OriginalToolName
		if orig == "" {
			orig = d.ToolName
		}
		counts[d.ServiceID+"\x00"+orig]++
	}
	return counts
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}
