package monitor

import (
	"bufio"
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/fsnotify/fsnotify"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// CodexFileWatchOptions controls filesystem watching and periodic recovery scans.
type CodexFileWatchOptions struct {
	RescanInterval     time.Duration
	ActivePollInterval time.Duration
}

// CodexFileSource watches ordinary Codex rollout files across one or more roots.
// Each recent file maintains its own read offset, so appending a new JSONL line
// only reparses that file's delta while cold (>24h) files are never opened.
type CodexFileSource struct {
	roots              []string
	logger             *slog.Logger
	rescanInterval     time.Duration
	activePollInterval time.Duration
	ready              atomic.Bool

	mu      sync.RWMutex
	watcher *fsnotify.Watcher
	cancel  context.CancelFunc
	watched map[string]struct{}
	files   map[string]*codexTrackedFile
	changes chan struct{}
}

type codexTrackedFile struct {
	offset  int64
	modTime time.Time
	state   codexRolloutState
	session apitypes.Session
	present bool
}

func NewCodexFileSource(root string, logger *slog.Logger, opts CodexFileWatchOptions) *CodexFileSource {
	return NewCodexFileSourceMulti([]string{root}, logger, opts)
}

// NewCodexFileSourceMulti 创建覆盖多个本地 Codex 会话根目录的增量文件监听器。
func NewCodexFileSourceMulti(roots []string, logger *slog.Logger, opts CodexFileWatchOptions) *CodexFileSource {
	if logger == nil {
		logger = slog.Default()
	}
	cleanRoots := make([]string, 0, len(roots))
	seen := make(map[string]struct{}, len(roots))
	for _, r := range roots {
		r = strings.TrimSpace(r)
		if r == "" {
			continue
		}
		clean := filepath.Clean(r)
		key := clean
		if runtime.GOOS == "windows" {
			key = strings.ToLower(clean)
		}
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		cleanRoots = append(cleanRoots, clean)
	}
	defaultRescan := opts.RescanInterval <= 0
	if defaultRescan {
		// 跳过冷文件后目录校准极轻，默认 30s（Windows）/ 60s（Unix）兜底发现新目录或漏事件。
		if runtime.GOOS == "windows" {
			opts.RescanInterval = 30 * time.Second
		} else {
			opts.RescanInterval = time.Minute
		}
	}
	activePoll := opts.ActivePollInterval
	if activePoll <= 0 && defaultRescan && runtime.GOOS == "windows" {
		// Windows NTFS 在写端持句柄追加时可能延迟触发目录通知，仅对少量活跃文件每 2s 通过句柄检查增量。
		activePoll = 2 * time.Second
	}
	return &CodexFileSource{
		roots:              cleanRoots,
		logger:             logger,
		rescanInterval:     opts.RescanInterval,
		activePollInterval: activePoll,
		watched:            make(map[string]struct{}),
		files:              make(map[string]*codexTrackedFile),
		changes:            make(chan struct{}, 1),
	}
}

// Start begins recursive directory watching across all configured roots and an initial baseline scan.
func (s *CodexFileSource) Start(ctx context.Context) error {
	if len(s.roots) == 0 {
		return errors.New("Codex 会话目录为空")
	}
	w, err := fsnotify.NewWatcher()
	if err != nil {
		return err
	}
	for _, root := range s.roots {
		if err := s.watchTree(w, root); err != nil {
			s.logger.Warn("添加 Codex 根目录监听失败，将继续监听其余目录", "目录", root, "错误", err)
		}
	}
	s.mu.Lock()
	s.watcher = w
	s.mu.Unlock()
	if err := s.rescan(); err != nil {
		_ = w.Close()
		return err
	}

	ctx, cancel := context.WithCancel(ctx)
	s.cancel = cancel
	s.ready.Store(true)
	s.logger.Info("Codex 会话文件监听已启动", "目录数", len(s.roots), "主目录", s.roots[0], "轻量校准间隔", s.rescanInterval.String())
	go s.loop(ctx, w)
	return nil
}

func (s *CodexFileSource) Stop() {
	if s.cancel != nil {
		s.cancel()
	}
	s.mu.Lock()
	w := s.watcher
	s.watcher = nil
	s.mu.Unlock()
	if w != nil {
		_ = w.Close()
	}
	s.ready.Store(false)
}

func (s *CodexFileSource) Ready() bool { return s.ready.Load() }

func (s *CodexFileSource) Changes() <-chan struct{} { return s.changes }

func (s *CodexFileSource) Snapshot() []apitypes.Session {
	metas := s.SnapshotWithMeta()
	out := make([]apitypes.Session, len(metas))
	for i, m := range metas {
		out[i] = m.Session
	}
	return out
}

// SnapshotWithMeta returns watched Codex sessions along with thread IDs and
// last tool-output timestamps so StateEngine can fuse PermissionRequest markers.
func (s *CodexFileSource) SnapshotWithMeta() []CodexSessionMeta {
	now := time.Now().UTC()
	s.mu.RLock()
	items := make([]codexSessionItem, 0, len(s.files))
	for _, file := range s.files {
		if !file.present {
			continue
		}
		// 在内存里按当前时间实时重算空闲/过期状态，无需等待下一次目录校准。
		sess := file.session
		if !file.modTime.IsZero() {
			next, ok := file.state.session(file.modTime, now)
			if !ok {
				continue
			}
			sess = next
		}
		if sess.SessionID == "" {
			continue
		}
		sess.Source = "codex-file-watch"
		items = append(items, file.state.toItem(sess))
	}
	s.mu.RUnlock()
	out := finalizeCodexSessionsWithMeta(items)
	sort.Slice(out, func(i, j int) bool { return out[i].Session.SessionID < out[j].Session.SessionID })
	return out
}

func (s *CodexFileSource) loop(ctx context.Context, w *fsnotify.Watcher) {
	ticker := time.NewTicker(s.rescanInterval)
	defer ticker.Stop()

	var activeTicker *time.Ticker
	var activeC <-chan time.Time
	if s.activePollInterval > 0 {
		activeTicker = time.NewTicker(s.activePollInterval)
		defer activeTicker.Stop()
		activeC = activeTicker.C
	}

	defer s.ready.Store(false)
	for {
		select {
		case <-ctx.Done():
			return
		case err, ok := <-w.Errors:
			if !ok {
				return
			}
			s.logger.Warn("Codex 会话文件监听发生错误", "错误", err)
		case event, ok := <-w.Events:
			if !ok {
				return
			}
			s.handleEvent(w, event)
		case <-activeC:
			s.pollActiveFiles()
		case <-ticker.C:
			if err := s.rescan(); err != nil {
				s.logger.Warn("Codex 会话文件轻量校准失败", "错误", err)
			}
		}
	}
}

// pollActiveFiles 仅对内存里处于运行/待确认或近 5 分钟活跃的少量文件直接通过打开句柄检查增量，
// 避免 Windows NTFS 目录元数据延迟更新导致状态滞后，同时不触碰任何历史冷文件。
func (s *CodexFileSource) pollActiveFiles() {
	now := time.Now().UTC()
	s.mu.RLock()
	var activePaths []string
	for path, file := range s.files {
		if !file.present {
			continue
		}
		if file.session.State == apitypes.StateWorking ||
			file.session.State == apitypes.StateConfirm ||
			now.Sub(file.modTime) <= 5*time.Minute {
			activePaths = append(activePaths, path)
		}
	}
	s.mu.RUnlock()
	for _, path := range activePaths {
		s.updateFileFromHandle(path)
	}
}

func (s *CodexFileSource) handleEvent(w *fsnotify.Watcher, event fsnotify.Event) {
	if event.Op&fsnotify.Create != 0 {
		if info, err := os.Stat(event.Name); err == nil && info.IsDir() {
			if err := s.watchTree(w, event.Name); err != nil {
				s.logger.Warn("添加 Codex 会话目录监听失败", "目录", event.Name, "错误", err)
				return
			}
			if err := s.rescan(); err != nil {
				s.logger.Warn("发现新目录后的 Codex 会话校准失败", "错误", err)
			}
			return
		}
	}

	if !isCodexRollout(event.Name) {
		if event.Op&(fsnotify.Remove|fsnotify.Rename) != 0 {
			if err := s.rescan(); err != nil {
				s.logger.Warn("Codex 会话目录变化后的校准失败", "错误", err)
			}
		}
		return
	}
	if event.Op&(fsnotify.Remove|fsnotify.Rename) != 0 {
		s.removeFile(event.Name)
		return
	}
	// Write is the normal append path. On some Windows setups appends also
	// surface as Chmod-only notifications; treat both as content changes.
	if event.Op&(fsnotify.Create|fsnotify.Write|fsnotify.Chmod) != 0 {
		s.updateFile(event.Name)
	}
}

func (s *CodexFileSource) watchTree(w *fsnotify.Watcher, root string) error {
	return filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if !d.IsDir() {
			return nil
		}
		s.mu.Lock()
		_, exists := s.watched[path]
		if !exists {
			if addErr := w.Add(path); addErr == nil {
				s.watched[path] = struct{}{}
			} else {
				s.mu.Unlock()
				return addErr
			}
		}
		s.mu.Unlock()
		return nil
	})
}

// rescan recovers missed filesystem events without re-reading unchanged or cold (>24h) files.
// New/truncated/appended recent files are reconciled; size-stable files only re-evaluate
// time-based idle transitions from the cached rollout state.
func (s *CodexFileSource) rescan() error {
	s.mu.RLock()
	w := s.watcher
	s.mu.RUnlock()
	if w != nil {
		for _, root := range s.roots {
			if err := s.watchTree(w, root); err != nil {
				s.logger.Warn("校准阶段补充目录监听失败", "目录", root, "错误", err)
			}
		}
	}

	now := time.Now().UTC()
	found := make(map[string]struct{})
	for _, root := range s.roots {
		_ = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if d.IsDir() {
				return nil
			}
			if !isCodexRollout(path) {
				return nil
			}
			info, infoErr := d.Info()
			s.mu.RLock()
			_, tracked := s.files[path]
			s.mu.RUnlock()
			// 未跟踪且超过 24 小时未改动的冷文件直接跳过，不打开也不加入内存。
			if !tracked && infoErr == nil && now.Sub(info.ModTime().UTC()) > codexIdleDrop {
				return nil
			}
			found[path] = struct{}{}
			s.reconcileFile(path)
			return nil
		})
	}

	changed := false
	s.mu.Lock()
	for path := range s.files {
		if _, ok := found[path]; !ok {
			delete(s.files, path)
			changed = true
		}
	}
	s.mu.Unlock()
	if changed {
		s.notifyChange()
	}
	return nil
}

// reconcileFile is the cheap recovery path: Stat first, skip cold (>24h) files, then read only when needed.
func (s *CodexFileSource) reconcileFile(path string) {
	info, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.removeFile(path)
		}
		return
	}
	modTime := info.ModTime().UTC()
	now := time.Now().UTC()

	s.mu.RLock()
	file, exists := s.files[path]
	var offset int64
	if exists {
		offset = file.offset
	}
	s.mu.RUnlock()

	if now.Sub(modTime) > codexIdleDrop {
		if exists {
			s.removeFile(path)
		}
		return
	}

	switch {
	case !exists || info.Size() < offset:
		s.reloadFile(path)
	case info.Size() > offset:
		s.updateFile(path)
	default:
		s.refreshDerived(path, modTime)
	}
}

// refreshDerived re-applies idle/drop rules without reading the file body.
func (s *CodexFileSource) refreshDerived(path string, modTime time.Time) {
	s.mu.Lock()
	file, exists := s.files[path]
	if !exists {
		s.mu.Unlock()
		return
	}
	file.modTime = modTime
	next, present := file.state.session(modTime, time.Now().UTC())
	changed := !sameCodexSession(file.session, file.present, next, present)
	file.session = next
	file.present = present
	s.mu.Unlock()
	if changed {
		s.notifyChange()
	}
}

func (s *CodexFileSource) reloadFile(path string) {
	state, offset, session, ok := loadCodexRollout(path)
	if state.sessionID == "" {
		return
	}
	modTime := time.Now().UTC()
	if fi, err := os.Stat(path); err == nil {
		modTime = fi.ModTime().UTC()
	}
	s.mu.Lock()
	old, existed := s.files[path]
	changed := !existed || !sameCodexSession(old.session, old.present, session, ok)
	s.files[path] = &codexTrackedFile{offset: offset, modTime: modTime, state: state, session: session, present: ok}
	s.mu.Unlock()
	if changed {
		s.notifyChange()
	}
}

func (s *CodexFileSource) updateFile(path string) {
	s.updateFileFromHandle(path)
}

// updateFileFromHandle 直接打开句柄读取实时文件大小并从上次偏移量增量解析新增行。
func (s *CodexFileSource) updateFileFromHandle(path string) {
	f, err := os.Open(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.removeFile(path)
		}
		return
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return
	}
	modTime := info.ModTime().UTC()

	s.mu.RLock()
	file, exists := s.files[path]
	var curOffset int64
	if exists {
		curOffset = file.offset
	}
	needReload := !exists || info.Size() < curOffset
	s.mu.RUnlock()
	if needReload {
		_ = f.Close()
		s.reloadFile(path)
		return
	}
	if info.Size() == curOffset {
		_ = f.Close()
		return
	}
	defer f.Close()
	if _, err := f.Seek(curOffset, io.SeekStart); err != nil {
		s.reloadFile(path)
		return
	}

	reader := bufio.NewReaderSize(f, 64*1024)
	var lines []string
	var advance int64
	for {
		line, readErr := reader.ReadString('\n')
		if len(line) > 0 && strings.HasSuffix(line, "\n") {
			advance += int64(len(line))
			line = strings.TrimSuffix(line, "\n")
			line = strings.TrimSuffix(line, "\r")
			if line != "" {
				lines = append(lines, line)
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return
		}
	}
	if advance == 0 {
		return
	}

	s.mu.Lock()
	file, exists = s.files[path]
	if !exists || info.Size() < file.offset || file.offset != curOffset {
		s.mu.Unlock()
		s.reloadFile(path)
		return
	}
	for _, line := range lines {
		file.state.applyLine(line, modTime)
	}
	file.offset += advance
	file.modTime = modTime
	next, present := file.state.session(modTime, time.Now().UTC())
	changed := !sameCodexSession(file.session, file.present, next, present)
	file.session = next
	file.present = present
	s.mu.Unlock()
	if changed {
		s.notifyChange()
	}
}

func (s *CodexFileSource) removeFile(path string) {
	s.mu.Lock()
	_, exists := s.files[path]
	delete(s.files, path)
	s.mu.Unlock()
	if exists {
		s.notifyChange()
	}
}

func (s *CodexFileSource) notifyChange() {
	select {
	case s.changes <- struct{}{}:
	default:
	}
}

func isCodexRollout(path string) bool {
	base := filepath.Base(path)
	return strings.HasPrefix(base, "rollout-") && strings.HasSuffix(base, ".jsonl")
}

func sameCodexSession(old apitypes.Session, oldPresent bool, next apitypes.Session, nextPresent bool) bool {
	return oldPresent == nextPresent &&
		old.SessionID == next.SessionID &&
		old.DisplayName == next.DisplayName &&
		old.State == next.State &&
		old.Message == next.Message &&
		old.Cwd == next.Cwd &&
		// Detail text streams in while state stays "working"; must trigger report.
		old.LastAssistantMessage == next.LastAssistantMessage
}
