package mcp

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultServiceLogCapacity   = 2000
	maxServiceLogRingBytes      = 2 * 1024 * 1024 // 2 MiB
	maxServiceLogLineBytes      = 16 * 1024       // 16 KiB
	defaultRestartResetWindow   = 300 * time.Second
	managedReadinessPollDelay   = 120 * time.Millisecond
	managedPortPrecheckTimeout  = 120 * time.Millisecond
	managedReadyHTTPTimeout     = 2 * time.Second
	managedReadyTCPTimeout      = 300 * time.Millisecond
)

// ---- 脱敏服务日志环形缓冲区 ----

type serviceLogRing struct {
	entries    []apitypes.MCPServiceLogEntry
	totalBytes int
}

// ServiceLogStore 为每个上游服务维护独立的有界脱敏日志环形缓冲。
type ServiceLogStore struct {
	mu       sync.RWMutex
	capacity int
	maxBytes int
	redactor *Redactor
	rings    map[string]*serviceLogRing
}

// NewServiceLogStore 创建服务日志环形缓冲存储。
func NewServiceLogStore(redactor *Redactor) *ServiceLogStore {
	return &ServiceLogStore{
		capacity: defaultServiceLogCapacity,
		maxBytes: maxServiceLogRingBytes,
		redactor: redactor,
		rings:    make(map[string]*serviceLogRing),
	}
}

// SetRedactor 更新日志脱敏器（当同步下发新密钥时调用）。
func (s *ServiceLogStore) SetRedactor(r *Redactor) {
	s.mu.Lock()
	s.redactor = r
	s.mu.Unlock()
}

// Push 追加一条日志（强制脱敏并施加单行 16 KiB 与总字节 2 MiB 限制）。
func (s *ServiceLogStore) Push(serviceID, stream, rawLine string) {
	if s == nil || strings.TrimSpace(serviceID) == "" {
		return
	}
	s.mu.Lock()
	redactor := s.redactor
	s.mu.Unlock()

	line := strings.TrimRight(rawLine, "\r\n")
	if redactor != nil {
		line = redactor.RedactErrorText(line)
	} else {
		line = RedactErrorText(line)
	}
	if len(line) > maxServiceLogLineBytes {
		cut, _ := TruncateUTF8Bytes(line, maxServiceLogLineBytes)
		line = cut + " [truncated]"
	}
	entry := apitypes.MCPServiceLogEntry{
		Timestamp: time.Now().UTC(),
		Stream:    stream,
		Line:      line,
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	ring := s.rings[serviceID]
	if ring == nil {
		ring = &serviceLogRing{}
		s.rings[serviceID] = ring
	}
	ring.entries = append(ring.entries, entry)
	ring.totalBytes += len(entry.Line)
	for len(ring.entries) > s.capacity || (len(ring.entries) > 1 && ring.totalBytes > s.maxBytes) {
		ring.totalBytes -= len(ring.entries[0].Line)
		ring.entries = ring.entries[1:]
	}
}

// Get 返回某服务最新的最多 maxLines 条脱敏日志。
func (s *ServiceLogStore) Get(serviceID string, maxLines int) apitypes.MCPServiceLogsResult {
	if maxLines <= 0 {
		maxLines = 200
	}
	if maxLines > 1000 {
		maxLines = 1000
	}
	res := apitypes.MCPServiceLogsResult{
		ServiceID: serviceID,
		Entries:   []apitypes.MCPServiceLogEntry{},
		Capacity:  s.capacity,
	}
	if s == nil {
		return res
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	ring := s.rings[serviceID]
	if ring == nil || len(ring.entries) == 0 {
		return res
	}
	res.Total = len(ring.entries)
	start := 0
	if len(ring.entries) > maxLines {
		start = len(ring.entries) - maxLines
		res.Truncated = true
	}
	res.Entries = make([]apitypes.MCPServiceLogEntry, len(ring.entries)-start)
	copy(res.Entries, ring.entries[start:])
	return res
}

// Clear 清空指定服务的日志环。
func (s *ServiceLogStore) Clear(serviceID string) {
	if s == nil {
		return
	}
	s.mu.Lock()
	delete(s.rings, serviceID)
	s.mu.Unlock()
}

// ---- 本地托管进程运行时（无 Docker，支持 binary / python / node / script） ----

type managedRunningHandle struct {
	cmd      *exec.Cmd
	proc     *procHandle
	stdin    io.Closer
	waitDone chan struct{}
	exited   atomic.Bool
	exitErr  atomic.Value
}

type managedServiceRecord struct {
	serviceID    string
	generation   uint64
	state        string
	runtime      string
	sleepPolicy  string
	idleSleepSec int
	runtimeFP    string
	pid          int
	startedAt    *time.Time
	lastActiveAt *time.Time
	restartCount int
	lastError    string

	handle      *managedRunningHandle
	startCancel context.CancelFunc
}

// ManagedRuntime 管理本机脚本/二进制 MCP 伴随进程（严禁 Docker）。
type ManagedRuntime struct {
	mu           sync.RWMutex
	records      map[string]*managedServiceRecord
	flightLocks  map[string]*sync.Mutex
	flightMu     sync.Mutex
	baseDataDir  string
	logs         *ServiceLogStore
	getConfig    func() *EffectiveConfig
	getRedactor  func() *Redactor
	onStateEvent func()
	shutdownCtx  context.Context
	shutdownStop context.CancelFunc
	httpClient   *http.Client
}

// NewManagedRuntime 创建本地托管进程管理器。
func NewManagedRuntime(baseDataDir string, logs *ServiceLogStore, getConfig func() *EffectiveConfig, onStateEvent func()) *ManagedRuntime {
	ctx, cancel := context.WithCancel(context.Background())
	return &ManagedRuntime{
		records:      make(map[string]*managedServiceRecord),
		flightLocks:  make(map[string]*sync.Mutex),
		baseDataDir:  baseDataDir,
		logs:         logs,
		getConfig:    getConfig,
		onStateEvent: onStateEvent,
		shutdownCtx:  ctx,
		shutdownStop: cancel,
		httpClient: &http.Client{
			Timeout: managedReadyHTTPTimeout,
		},
	}
}

func (m *ManagedRuntime) SetRedactorGetter(fn func() *Redactor) {
	m.mu.Lock()
	m.getRedactor = fn
	m.mu.Unlock()
}

func (m *ManagedRuntime) redactError(msg string) string {
	m.mu.RLock()
	fn := m.getRedactor
	m.mu.RUnlock()
	if fn != nil {
		if r := fn(); r != nil {
			return r.RedactErrorText(msg)
		}
	}
	return RedactErrorText(msg)
}

func (m *ManagedRuntime) flightLock(serviceID string) *sync.Mutex {
	m.flightMu.Lock()
	defer m.flightMu.Unlock()
	lk := m.flightLocks[serviceID]
	if lk == nil {
		lk = &sync.Mutex{}
		m.flightLocks[serviceID] = lk
	}
	return lk
}

// AssembleManagedCommand 按运行时类型拼装最终可执行命令与参数（明确拒绝 docker）。
func AssembleManagedCommand(runtime, command string, args []string) (string, []string, error) {
	rt := strings.ToLower(strings.TrimSpace(runtime))
	if rt == "docker" || !apitypes.ValidMCPManagedRuntime(rt) {
		return "", nil, fmt.Errorf("unsupported managed runtime %q (docker is disabled)", runtime)
	}
	cmd := strings.TrimSpace(command)
	if cmd == "" {
		return "", nil, errors.New("managed command is empty")
	}
	outArgs := append([]string(nil), args...)

	switch rt {
	case "", apitypes.MCPManagedRuntimeBinary, apitypes.MCPManagedRuntimeScript:
		return cmd, outArgs, nil
	case apitypes.MCPManagedRuntimePython:
		if strings.HasSuffix(strings.ToLower(cmd), ".py") {
			pyBin := findFirstOnPath([]string{"python3", "python"}, "python3")
			return pyBin, append([]string{cmd}, outArgs...), nil
		}
		base := strings.ToLower(filepath.Base(cmd))
		switch base {
		case "uv", "uvx", "python", "python3", "py", "pipx", "poetry":
			return cmd, outArgs, nil
		}
		if strings.ContainsAny(cmd, `/\`) {
			return cmd, outArgs, nil
		}
		if _, err := exec.LookPath(cmd); err == nil {
			return cmd, outArgs, nil
		}
		if _, err := exec.LookPath("uvx"); err == nil {
			return "uvx", append([]string{cmd}, outArgs...), nil
		}
		pyBin := findFirstOnPath([]string{"python3", "python"}, "python3")
		return pyBin, append([]string{"-m", cmd}, outArgs...), nil
	case apitypes.MCPManagedRuntimeNode:
		lower := strings.ToLower(cmd)
		if strings.HasSuffix(lower, ".js") || strings.HasSuffix(lower, ".mjs") || strings.HasSuffix(lower, ".cjs") {
			return "node", append([]string{cmd}, outArgs...), nil
		}
		base := strings.ToLower(filepath.Base(cmd))
		switch base {
		case "node", "npx", "npm", "pnpm", "pnpx", "bun", "bunx", "tsx", "yarn":
			return cmd, outArgs, nil
		}
		if !strings.HasPrefix(cmd, "@") && strings.ContainsAny(cmd, `/\`) {
			return cmd, outArgs, nil
		}
		if _, err := exec.LookPath(cmd); err == nil {
			return cmd, outArgs, nil
		}
		return "npx", append([]string{"-y", cmd}, outArgs...), nil
	default:
		return "", nil, fmt.Errorf("unsupported managed runtime %q", runtime)
	}
}

func findFirstOnPath(candidates []string, fallback string) string {
	for _, c := range candidates {
		if _, err := exec.LookPath(c); err == nil {
			return c
		}
	}
	return fallback
}

// EnsureRunning 按需唤醒指定托管服务（带单飞并发合并、端口预检与就绪探测）。
func (m *ManagedRuntime) EnsureRunning(ctx context.Context, cfg *EffectiveConfig, serviceID, projectRoot string) error {
	ru, ok := cfg.Upstreams[serviceID]
	if !ok || ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
		return nil
	}
	if !ru.Def.Enabled {
		return fmt.Errorf("upstream %s is disabled", serviceID)
	}
	if projectRoot == "" && ru.Scope != apitypes.MCPScopeGlobal {
		projectRoot = cfg.ProjectRootFor(ru.Scope)
	}
	fp := RuntimeFingerprint(ru.Def, projectRoot, cfg.EffectiveProxy.Fingerprint())

	// 无锁快速路径：已在运行且指纹未漂移且未退出
	m.mu.Lock()
	if rec := m.records[serviceID]; rec != nil && rec.state == apitypes.MCPLifecycleRunning && rec.runtimeFP == fp && rec.handle != nil && !rec.handle.exited.Load() {
		now := time.Now().UTC()
		rec.lastActiveAt = &now
		m.mu.Unlock()
		return nil
	}
	m.mu.Unlock()

	lk := m.flightLock(serviceID)
	lk.Lock()
	defer lk.Unlock()

	return m.startLocked(ctx, cfg, ru, projectRoot, fp, 0)
}

func (m *ManagedRuntime) startLocked(ctx context.Context, cfg *EffectiveConfig, ru ResolvedUpstream, projectRoot, fp string, restartAttempt int) error {
	serviceID := ru.ServiceID
	// 持单飞锁后二次检查
	m.mu.Lock()
	rec := m.records[serviceID]
	if rec != nil && rec.state == apitypes.MCPLifecycleRunning && rec.runtimeFP == fp && rec.handle != nil && !rec.handle.exited.Load() {
		now := time.Now().UTC()
		rec.lastActiveAt = &now
		m.mu.Unlock()
		return nil
	}
	var oldHandle *managedRunningHandle
	oldGrace := time.Duration(apitypes.MCPDefaultManagedStopGraceSec) * time.Second
	if rec != nil {
		if rec.startCancel != nil {
			rec.startCancel()
			rec.startCancel = nil
		}
		if rec.handle != nil {
			oldHandle = rec.handle
			rec.handle = nil
		}
	}
	m.mu.Unlock()

	if oldHandle != nil {
		gracefulStopProc(oldHandle.proc, oldHandle.stdin, oldHandle.waitDone, oldGrace)
	}

	if ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
		return fmt.Errorf("upstream %s is not a managed local service", serviceID)
	}

	dataDir := ServiceDataDirFor(m.baseDataDir, ru.Scope, ru.Def.ID)
	if dataDir != "" {
		if err := os.MkdirAll(dataDir, 0o700); err != nil {
			m.markFailed(serviceID, 0, fmt.Sprintf("prepare data dir: %v", err))
			return err
		}
	}

	expCtx := ExpandContext{
		ProjectID:      ru.Scope,
		ProjectRoot:    projectRoot,
		ServiceDataDir: dataDir,
		Secrets:        cfg.ResolvedSecrets,
	}
	expanded := ExpandUpstreamRuntime(ru, expCtx)
	if len(expanded.MissingSecrets) > 0 {
		err := fmt.Errorf("missing required secret(s): %s", strings.Join(expanded.MissingSecrets, ", "))
		m.markFailed(serviceID, 0, err.Error())
		return err
	}

	mc := expanded.Managed
	rawCmd, rawArgs, err := AssembleManagedCommand(mc.Runtime, mc.Command, mc.Args)
	if err != nil {
		m.markFailed(serviceID, 0, err.Error())
		return err
	}
	finalCmd, finalArgs, err := buildPlatformCommand(rawCmd, rawArgs)
	if err != nil {
		m.markFailed(serviceID, 0, err.Error())
		return err
	}

	startCtx, startCancel := context.WithCancel(m.shutdownCtx)
	if ctx != nil {
		go func() {
			select {
			case <-ctx.Done():
				startCancel()
			case <-startCtx.Done():
			}
		}()
	}

	m.mu.Lock()
	rec = m.records[serviceID]
	if rec == nil {
		rec = &managedServiceRecord{serviceID: serviceID}
		m.records[serviceID] = rec
	}
	rec.generation++
	gen := rec.generation
	rec.state = apitypes.MCPLifecycleStarting
	rec.runtime = mc.Runtime
	rec.sleepPolicy = effectiveSleepPolicy(ru.Def.SleepPolicy)
	rec.idleSleepSec = ru.Def.EffectiveIdleSleepSec()
	rec.runtimeFP = fp
	rec.restartCount = restartAttempt
	rec.lastError = ""
	rec.startCancel = startCancel
	m.mu.Unlock()

	// 本地回环端口占用预检（绝不杀死外部已有进程）
	if port, ok := extractLoopbackPort(mc.ReadyURL, expanded.URL); ok {
		if err := checkLocalPortAvailable(port); err != nil {
			startCancel()
			m.markFailed(serviceID, gen, err.Error())
			m.logs.Push(serviceID, "lifecycle", fmt.Sprintf("port precheck failed: %v", err))
			return err
		}
	}

	cmd := exec.Command(finalCmd, finalArgs...)
	cmd.Dir = ResolveManagedCwd(mc.Cwd, projectRoot, dataDir)
	cmd.Env = MergeProcessEnvWithProxy(cfg.EffectiveProxy, expanded.Env, mc.Env)
	configureProcAttr(cmd)

	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		startCancel()
		m.markFailed(serviceID, gen, fmt.Sprintf("stdin pipe: %v", err))
		return err
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdinPipe.Close()
		startCancel()
		m.markFailed(serviceID, gen, fmt.Sprintf("stdout pipe: %v", err))
		return err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		_ = stdinPipe.Close()
		startCancel()
		m.markFailed(serviceID, gen, fmt.Sprintf("stderr pipe: %v", err))
		return err
	}

	if err := cmd.Start(); err != nil {
		_ = stdinPipe.Close()
		startCancel()
		m.markFailed(serviceID, gen, fmt.Sprintf("start managed process: %v", err))
		m.logs.Push(serviceID, "lifecycle", fmt.Sprintf("start failed: %v", err))
		return err
	}

	procH, _ := attachProcessControl(cmd)
	handle := &managedRunningHandle{
		cmd:      cmd,
		proc:     procH,
		stdin:    stdinPipe,
		waitDone: make(chan struct{}),
	}

	m.logs.Push(serviceID, "lifecycle", fmt.Sprintf("started pid=%d runtime=%s", cmd.Process.Pid, mc.Runtime))

	go m.pumpStreamLogs(serviceID, "stdout", stdoutPipe)
	go m.pumpStreamLogs(serviceID, "stderr", stderrPipe)

	m.mu.Lock()
	if cur := m.records[serviceID]; cur != nil && cur.generation == gen {
		cur.handle = handle
		cur.pid = cmd.Process.Pid
	}
	m.mu.Unlock()

	// 退出监控协程：更新退出标记并在运行中意外退出时触发指数退避自动重启
	go func() {
		waitErr := cmd.Wait()
		handle.exited.Store(true)
		if waitErr != nil {
			handle.exitErr.Store(waitErr.Error())
		}
		close(handle.waitDone)
		procH.closeHandle()
		m.handleProcessExit(serviceID, gen, waitErr)
	}()

	// 就绪探针轮询
	startTimeout := mc.StartTimeoutSec
	if startTimeout <= 0 {
		startTimeout = apitypes.MCPDefaultManagedStartTimeoutSec
	}
	if startTimeout > 600 {
		startTimeout = 600
	}
	if err := m.waitForServiceReady(startCtx, handle, mc.ReadyURL, expanded.URL, time.Duration(startTimeout)*time.Second); err != nil {
		grace := managedStopGrace(mc)
		gracefulStopProc(handle.proc, handle.stdin, handle.waitDone, grace)
		startCancel()
		m.markFailed(serviceID, gen, err.Error())
		m.logs.Push(serviceID, "lifecycle", fmt.Sprintf("readiness failed: %v", err))
		return err
	}

	now := time.Now().UTC()
	m.mu.Lock()
	if cur := m.records[serviceID]; cur != nil && cur.generation == gen {
		cur.state = apitypes.MCPLifecycleRunning
		cur.startedAt = &now
		cur.lastActiveAt = &now
		cur.lastError = ""
		cur.startCancel = nil
	}
	m.mu.Unlock()
	m.logs.Push(serviceID, "lifecycle", fmt.Sprintf("service ready pid=%d", cmd.Process.Pid))
	m.notifyState()
	return nil
}

func (m *ManagedRuntime) pumpStreamLogs(serviceID, stream string, r io.Reader) {
	scanner := bufio.NewScanner(r)
	buf := make([]byte, 0, 64*1024)
	scanner.Buffer(buf, 256*1024)
	for scanner.Scan() {
		m.logs.Push(serviceID, stream, scanner.Text())
	}
}

func (m *ManagedRuntime) waitForServiceReady(ctx context.Context, handle *managedRunningHandle, readyURL, upstreamURL string, timeout time.Duration) error {
	readyURL = strings.TrimSpace(readyURL)
	upstreamURL = strings.TrimSpace(upstreamURL)
	if readyURL == "" && upstreamURL == "" {
		// 无端口探针时给子进程一个极短窗口捕获立即崩溃
		select {
		case <-handle.waitDone:
			return errors.New("managed service exited immediately after start")
		case <-time.After(50 * time.Millisecond):
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}

	deadline := time.Now().Add(timeout)
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if handle.exited.Load() {
			msg := "managed service exited before becoming ready"
			if v, ok := handle.exitErr.Load().(string); ok && v != "" {
				msg += ": " + v
			}
			return errors.New(msg)
		}

		if readyURL != "" {
			req, err := http.NewRequestWithContext(ctx, http.MethodGet, readyURL, nil)
			if err == nil {
				resp, err := m.httpClient.Do(req)
				if err == nil {
					_, _ = io.Copy(io.Discard, resp.Body)
					_ = resp.Body.Close()
					if resp.StatusCode >= 200 && resp.StatusCode < 300 {
						return nil
					}
				}
			}
		} else if hostPort, ok := extractHostPort(upstreamURL); ok {
			conn, err := net.DialTimeout("tcp", hostPort, managedReadyTCPTimeout)
			if err == nil {
				_ = conn.Close()
				return nil
			}
		} else {
			return nil
		}

		if time.Now().After(deadline) {
			return fmt.Errorf("managed service did not become ready within %s", timeout)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-handle.waitDone:
			return errors.New("managed service exited before becoming ready")
		case <-time.After(managedReadinessPollDelay):
		}
	}
}

func (m *ManagedRuntime) handleProcessExit(serviceID string, gen uint64, waitErr error) {
	m.mu.Lock()
	rec := m.records[serviceID]
	if rec == nil || rec.generation != gen {
		m.mu.Unlock()
		return
	}
	// 仅在 Running 状态下的意外退出才触发自动重启
	if rec.state != apitypes.MCPLifecycleRunning {
		m.mu.Unlock()
		return
	}
	startedAt := rec.startedAt
	prevRestarts := rec.restartCount
	fp := rec.runtimeFP
	rec.pid = 0
	rec.handle = nil

	if startedAt != nil && time.Since(*startedAt) >= defaultRestartResetWindow {
		prevRestarts = 0
	}

	cfg := m.getConfig()
	ru, ok := cfg.Upstreams[serviceID]
	autoRestart := true
	maxRestarts := apitypes.MCPDefaultManagedMaxRestarts
	if ok && ru.Def.Managed != nil {
		if ru.Def.Managed.AutoRestart != nil {
			autoRestart = *ru.Def.Managed.AutoRestart
		}
		if ru.Def.Managed.MaxRestarts > 0 {
			maxRestarts = ru.Def.Managed.MaxRestarts
		}
		if maxRestarts > 20 {
			maxRestarts = 20
		}
	}

	if !ok || !ru.Def.Enabled || ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
		rec.state = apitypes.MCPLifecycleStopped
		m.mu.Unlock()
		m.notifyState()
		return
	}

	errText := "process exited unexpectedly"
	if waitErr != nil {
		errText = waitErr.Error()
	}

	if !autoRestart || prevRestarts >= maxRestarts || m.shutdownCtx.Err() != nil {
		rec.state = apitypes.MCPLifecycleFailed
		redactedErr := m.redactErrorLocked(errText)
		rec.lastError = redactedErr
		m.mu.Unlock()
		m.logs.Push(serviceID, "stderr", fmt.Sprintf("exited (%s); auto-restart exhausted (%d/%d)", errText, prevRestarts, maxRestarts))
		m.notifyState()
		return
	}

	nextAttempt := prevRestarts + 1
	rec.restartCount = nextAttempt
	rec.state = apitypes.MCPLifecycleStarting
	rec.lastError = m.redactErrorLocked(errText)
	backoffCtx, backoffCancel := context.WithCancel(m.shutdownCtx)
	rec.startCancel = backoffCancel
	m.mu.Unlock()

	shift := nextAttempt - 1
	if shift > 4 {
		shift = 4
	}
	backoffSec := 1 << shift
	if backoffSec > 30 {
		backoffSec = 30
	}
	m.logs.Push(serviceID, "stderr", fmt.Sprintf("unexpected exit (%s); restarting in %ds (attempt %d/%d)", errText, backoffSec, nextAttempt, maxRestarts))
	m.notifyState()

	go func() {
		timer := time.NewTimer(time.Duration(backoffSec) * time.Second)
		defer timer.Stop()
		select {
		case <-backoffCtx.Done():
			return
		case <-timer.C:
		}

		lk := m.flightLock(serviceID)
		lk.Lock()
		defer lk.Unlock()

		m.mu.RLock()
		cur := m.records[serviceID]
		valid := cur != nil && cur.generation == gen && cur.state == apitypes.MCPLifecycleStarting
		m.mu.RUnlock()
		if !valid {
			return
		}

		latest := m.getConfig()
		latestRU, exists := latest.Upstreams[serviceID]
		if !exists || !latestRU.Def.Enabled || latestRU.Def.Managed == nil || !latestRU.Def.Managed.Enabled {
			m.mu.Lock()
			if c := m.records[serviceID]; c != nil && c.generation == gen {
				c.state = apitypes.MCPLifecycleStopped
				c.startCancel = nil
			}
			m.mu.Unlock()
			m.notifyState()
			return
		}
		projRoot := ""
		if latestRU.Scope != apitypes.MCPScopeGlobal {
			projRoot = latest.ProjectRootFor(latestRU.Scope)
		}
		latestFP := RuntimeFingerprint(latestRU.Def, projRoot, latest.EffectiveProxy.Fingerprint())
		if latestFP != fp {
			m.mu.Lock()
			if c := m.records[serviceID]; c != nil && c.generation == gen {
				c.state = apitypes.MCPLifecycleStopped
				c.startCancel = nil
			}
			m.mu.Unlock()
			m.notifyState()
			return
		}
		_ = m.startLocked(m.shutdownCtx, latest, latestRU, projRoot, latestFP, nextAttempt)
	}()
}

func (m *ManagedRuntime) redactErrorLocked(msg string) string {
	if m.getRedactor != nil {
		if r := m.getRedactor(); r != nil {
			return r.RedactErrorText(msg)
		}
	}
	return RedactErrorText(msg)
}

func (m *ManagedRuntime) markFailed(serviceID string, gen uint64, msg string) {
	redacted := m.redactError(msg)
	m.mu.Lock()
	rec := m.records[serviceID]
	if rec == nil {
		rec = &managedServiceRecord{serviceID: serviceID}
		m.records[serviceID] = rec
	}
	if gen == 0 || rec.generation == gen {
		rec.state = apitypes.MCPLifecycleFailed
		rec.pid = 0
		rec.handle = nil
		rec.startCancel = nil
		rec.lastError = redacted
	}
	m.mu.Unlock()
	m.notifyState()
}

// WakeService 显式唤醒指定托管本地服务。
func (m *ManagedRuntime) WakeService(ctx context.Context, cfg *EffectiveConfig, serviceID string) error {
	ru, ok := cfg.Upstreams[serviceID]
	if !ok {
		return fmt.Errorf("upstream %s not found", serviceID)
	}
	if ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
		return fmt.Errorf("upstream %s is not a managed service", serviceID)
	}
	projRoot := ""
	if ru.Scope != apitypes.MCPScopeGlobal {
		projRoot = cfg.ProjectRootFor(ru.Scope)
	}
	return m.EnsureRunning(ctx, cfg, serviceID, projRoot)
}

// SleepService 优雅停止或休眠指定托管服务。
func (m *ManagedRuntime) SleepService(serviceID string, markStopped bool) bool {
	// 先中断正在进行的启动或退避等待
	m.mu.Lock()
	if rec := m.records[serviceID]; rec != nil && rec.startCancel != nil {
		rec.startCancel()
		rec.startCancel = nil
	}
	m.mu.Unlock()

	lk := m.flightLock(serviceID)
	lk.Lock()
	defer lk.Unlock()

	m.mu.Lock()
	rec := m.records[serviceID]
	if rec == nil {
		m.mu.Unlock()
		return false
	}
	wasActive := rec.state == apitypes.MCPLifecycleRunning || rec.state == apitypes.MCPLifecycleStarting
	rec.state = apitypes.MCPLifecycleStopping
	handle := rec.handle
	rec.handle = nil
	if rec.startCancel != nil {
		rec.startCancel()
		rec.startCancel = nil
	}
	m.mu.Unlock()

	grace := time.Duration(apitypes.MCPDefaultManagedStopGraceSec) * time.Second
	if cfg := m.getConfig(); cfg != nil {
		if ru, ok := cfg.Upstreams[serviceID]; ok && ru.Def.Managed != nil {
			grace = managedStopGrace(ru.Def.Managed)
		}
	}
	if handle != nil {
		gracefulStopProc(handle.proc, handle.stdin, handle.waitDone, grace)
	}

	m.mu.Lock()
	if rec = m.records[serviceID]; rec != nil {
		rec.generation++
		rec.pid = 0
		rec.restartCount = 0
		rec.lastError = ""
		if markStopped {
			rec.state = apitypes.MCPLifecycleStopped
		} else {
			rec.state = apitypes.MCPLifecycleSleeping
		}
	}
	m.mu.Unlock()
	m.logs.Push(serviceID, "lifecycle", fmt.Sprintf("service %s", map[bool]string{true: "stopped", false: "slept"}[markStopped]))
	m.notifyState()
	return wasActive
}

// SleepAll 休眠所有处于运行/启动中的托管服务（includeAlwaysOn=false 时跳过 always_on）。
func (m *ManagedRuntime) SleepAll(cfg *EffectiveConfig, includeAlwaysOn bool) int {
	m.mu.RLock()
	var targets []string
	for sid, rec := range m.records {
		if rec.state != apitypes.MCPLifecycleRunning && rec.state != apitypes.MCPLifecycleStarting {
			continue
		}
		if !includeAlwaysOn {
			policy := rec.sleepPolicy
			if cfg != nil {
				if ru, ok := cfg.Upstreams[sid]; ok {
					policy = effectiveSleepPolicy(ru.Def.SleepPolicy)
				}
			}
			if policy == apitypes.MCPSleepPolicyAlwaysOn {
				continue
			}
		}
		targets = append(targets, sid)
	}
	m.mu.RUnlock()

	slept := 0
	for _, sid := range targets {
		if m.SleepService(sid, false) {
			slept++
		}
	}
	return slept
}

// ReapIdle 检查并自动休眠超过空闲阈值的 on_demand 托管服务。
func (m *ManagedRuntime) ReapIdle(cfg *EffectiveConfig) int {
	if cfg == nil {
		return 0
	}
	defaultIdle := time.Duration(cfg.Settings.IdleStopMinutes) * time.Minute
	now := time.Now()

	m.mu.RLock()
	var expired []string
	for sid, rec := range m.records {
		if rec.state != apitypes.MCPLifecycleRunning {
			continue
		}
		ru, ok := cfg.Upstreams[sid]
		if !ok || ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
			expired = append(expired, sid)
			continue
		}
		policy := effectiveSleepPolicy(ru.Def.SleepPolicy)
		if policy != apitypes.MCPSleepPolicyOnDemand {
			continue
		}
		idleSec := ru.Def.EffectiveIdleSleepSec()
		if idleSec <= 0 {
			continue
		}
		limit := time.Duration(idleSec) * time.Second
		if idleSec == apitypes.MCPDefaultIdleSleepSec {
			limit = defaultIdle
		}
		ref := rec.lastActiveAt
		if ref == nil {
			ref = rec.startedAt
		}
		if ref != nil && now.Sub(*ref) >= limit {
			expired = append(expired, sid)
		}
	}
	m.mu.RUnlock()

	slept := 0
	for _, sid := range expired {
		if m.SleepService(sid, false) {
			slept++
		}
	}
	return slept
}

// ReconcileConfig 停止已被移除、禁用或配置指纹发生漂移的托管服务。
func (m *ManagedRuntime) ReconcileConfig(cfg *EffectiveConfig) {
	if cfg == nil {
		return
	}
	m.mu.RLock()
	var toStop []string
	for sid, rec := range m.records {
		ru, ok := cfg.Upstreams[sid]
		if !ok || !ru.Def.Enabled || ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
			if rec.state == apitypes.MCPLifecycleRunning || rec.state == apitypes.MCPLifecycleStarting {
				toStop = append(toStop, sid)
			}
			continue
		}
		projRoot := ""
		if ru.Scope != apitypes.MCPScopeGlobal {
			projRoot = cfg.ProjectRootFor(ru.Scope)
		}
		if rec.runtimeFP != "" && rec.runtimeFP != RuntimeFingerprint(ru.Def, projRoot, cfg.EffectiveProxy.Fingerprint()) {
			toStop = append(toStop, sid)
		}
	}
	m.mu.RUnlock()

	if len(toStop) == 1 {
		m.SleepService(toStop[0], true)
		return
	}
	if len(toStop) > 1 {
		var wg sync.WaitGroup
		for _, sid := range toStop {
			id := sid
			wg.Add(1)
			go func() {
				defer wg.Done()
				m.SleepService(id, true)
			}()
		}
		wg.Wait()
	}
}

// StartAlwaysOn 异步拉起所有配置为 always_on 的已启用托管服务。
func (m *ManagedRuntime) StartAlwaysOn(cfg *EffectiveConfig) {
	if cfg == nil || !cfg.Enabled {
		return
	}
	for sid, ru := range cfg.Upstreams {
		if !ru.Def.Enabled || ru.Def.Managed == nil || !ru.Def.Managed.Enabled {
			continue
		}
		if effectiveSleepPolicy(ru.Def.SleepPolicy) != apitypes.MCPSleepPolicyAlwaysOn {
			continue
		}
		serviceID := sid
		projRoot := ""
		if ru.Scope != apitypes.MCPScopeGlobal {
			projRoot = cfg.ProjectRootFor(ru.Scope)
		}
		go func() {
			_ = m.EnsureRunning(m.shutdownCtx, cfg, serviceID, projRoot)
		}()
	}
}

// StopAll 并行终止全部运行中的托管进程树，确保无孤儿进程残留。
func (m *ManagedRuntime) StopAll() {
	m.shutdownStop()

	m.mu.RLock()
	sids := make([]string, 0, len(m.records))
	for sid := range m.records {
		sids = append(sids, sid)
	}
	m.mu.RUnlock()

	var wg sync.WaitGroup
	for _, sid := range sids {
		id := sid
		wg.Add(1)
		go func() {
			defer wg.Done()
			m.SleepService(id, true)
		}()
	}
	wg.Wait()
}

// StatusFor 返回某个上游的托管生命周期状态快照。
func (m *ManagedRuntime) StatusFor(ru ResolvedUpstream, hasCatalog bool) apitypes.MCPManagedServiceStatus {
	isManaged := ru.Def.Managed != nil && ru.Def.Managed.Enabled
	policy := effectiveSleepPolicy(ru.Def.SleepPolicy)
	idleSec := ru.Def.EffectiveIdleSleepSec()
	rt := ""
	if ru.Def.Managed != nil {
		rt = ru.Def.Managed.Runtime
	}

	m.mu.RLock()
	rec := m.records[ru.ServiceID]
	if rec == nil {
		m.mu.RUnlock()
		defaultState := apitypes.MCPLifecycleStopped
		if ru.Def.Enabled && (isManaged || ru.Def.Transport == apitypes.MCPTransportStdio) && hasCatalog && policy == apitypes.MCPSleepPolicyOnDemand {
			defaultState = apitypes.MCPLifecycleSleeping
		}
		return apitypes.MCPManagedServiceStatus{
			State:        defaultState,
			Managed:      isManaged,
			Runtime:      rt,
			SleepPolicy:  policy,
			IdleSleepSec: idleSec,
		}
	}
	st := apitypes.MCPManagedServiceStatus{
		State:        rec.state,
		Managed:      isManaged,
		Runtime:      rt,
		SleepPolicy:  policy,
		IdleSleepSec: idleSec,
		PID:          rec.pid,
		RestartCount: rec.restartCount,
		LastError:    rec.lastError,
	}
	if rec.startedAt != nil {
		t := *rec.startedAt
		st.StartedAt = &t
	}
	if rec.lastActiveAt != nil {
		t := *rec.lastActiveAt
		st.LastActiveAt = &t
	}
	m.mu.RUnlock()
	return st
}

// PIDsByService 返回当前所有存活托管服务的 PID 映射，供 RSS 批量采样使用。
func (m *ManagedRuntime) PIDsByService() map[string]int {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make(map[string]int, len(m.records))
	for sid, rec := range m.records {
		if rec.pid > 0 && (rec.state == apitypes.MCPLifecycleRunning || rec.state == apitypes.MCPLifecycleStarting) {
			out[sid] = rec.pid
		}
	}
	return out
}

func (m *ManagedRuntime) notifyState() {
	if m.onStateEvent != nil {
		m.onStateEvent()
	}
}

func effectiveSleepPolicy(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case apitypes.MCPSleepPolicyAlwaysOn:
		return apitypes.MCPSleepPolicyAlwaysOn
	case apitypes.MCPSleepPolicyManual:
		return apitypes.MCPSleepPolicyManual
	default:
		return apitypes.MCPSleepPolicyOnDemand
	}
}

func managedStopGrace(mc *apitypes.MCPManagedProcessConfig) time.Duration {
	sec := apitypes.MCPDefaultManagedStopGraceSec
	if mc != nil && mc.StopGraceSec > 0 {
		sec = mc.StopGraceSec
	}
	if sec < 1 {
		sec = 1
	}
	if sec > 120 {
		sec = 120
	}
	return time.Duration(sec) * time.Second
}

func extractHostPort(rawURL string) (string, bool) {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || u.Host == "" {
		return "", false
	}
	host := u.Hostname()
	port := u.Port()
	if port == "" {
		switch strings.ToLower(u.Scheme) {
		case "http":
			port = "80"
		case "https":
			port = "443"
		default:
			return "", false
		}
	}
	return net.JoinHostPort(host, port), true
}

func extractLoopbackPort(readyURL, upstreamURL string) (int, bool) {
	for _, raw := range []string{readyURL, upstreamURL} {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		u, err := url.Parse(raw)
		if err != nil || u.Host == "" {
			continue
		}
		host := strings.ToLower(u.Hostname())
		if host != "127.0.0.1" && host != "localhost" && host != "::1" {
			continue
		}
		portStr := u.Port()
		if portStr == "" {
			continue
		}
		p, err := strconv.Atoi(portStr)
		if err == nil && p > 0 && p <= 65535 {
			return p, true
		}
	}
	return 0, false
}

func checkLocalPortAvailable(port int) error {
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	if conn, err := net.DialTimeout("tcp", addr, managedPortPrecheckTimeout); err == nil {
		_ = conn.Close()
		return fmt.Errorf("managed service port %d is already in use", port)
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("managed service port %d unavailable: %w", port, err)
	}
	_ = ln.Close()
	return nil
}

func mergeOSEnv(maps ...map[string]string) []string {
	merged := make(map[string]string)
	for _, entry := range os.Environ() {
		if k, v, found := strings.Cut(entry, "="); found {
			merged[k] = v
		}
	}
	for _, m := range maps {
		for k, v := range m {
			merged[k] = v
		}
	}
	out := make([]string, 0, len(merged))
	for k, v := range merged {
		out = append(out, k+"="+v)
	}
	return out
}
