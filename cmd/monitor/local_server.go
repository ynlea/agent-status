package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/internal/pricing"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

const (
	defaultLocalListenHost          = "127.0.0.1"
	defaultLocalListenPort          = "29135"
	defaultLocalListenAddr          = "127.0.0.1:29135"
	defaultLocalDBFilename          = "agent-status-local.db"
	defaultLocalCleanupEvery        = 30 * time.Second
	defaultLocalHistoryTTLSec       = int64(86400)
	defaultLocalHistoryMax          = 50
	defaultLocalOfflineAfterSec     = int64(120)
	defaultLocalPricingInterval     = 24 * time.Hour
	defaultLocalHTTPShutdownTimeout = 3 * time.Second
	defaultLocalLoopWaitTimeout     = 2 * time.Second
)

// localServerOptions 描述桌面单进程内嵌本地服务的启动参数。
type localServerOptions struct {
	PreferredAddr string
	DBPath        string
	ConfigPath    string
	ReadyFile     string
	Key           string
	MachineID     string
	Logger        *slog.Logger
	OnServeError  func(error)

	// PricingConfig 仅用于测试覆盖价格源地址；生产环境留空按默认 OpenRouter + LiteLLM 配置启动。
	PricingConfig *pricing.CombinedConfig
}

// localServerReadyInfo 为 -local-ready-file 原子写入的本地服务就绪信息。
type localServerReadyInfo struct {
	PID        int    `json:"pid"`
	BaseURL    string `json:"base_url"`
	ListenAddr string `json:"listen_addr"`
	DBPath     string `json:"db_path"`
	MachineID  string `json:"machine_id"`
	Version    string `json:"version"`
	StartedAt  string `json:"started_at"`
}

// embeddedLocalServer 封装桌面单进程模式下的内嵌 HTTP/WS 服务、SQLite 存储与后台清理/价表任务。
type embeddedLocalServer struct {
	BaseURL    string
	ListenAddr string
	DBPath     string
	ReadyFile  string
	StartedAt  time.Time

	Store      *store.SQLiteStore
	Server     *server.Server
	HTTPServer *http.Server

	cleanupStop  chan struct{}
	cleanupDone  chan struct{}
	priceCancel  context.CancelFunc
	pricingDone  chan struct{}
	shutdownOnce sync.Once
}

// normalizeLocalListenAddr 严格限制监听地址仅允许本机回环（127.0.0.1 / ::1 / localhost），
// 非回环主机、空主机或非法端口一律钳制回 127.0.0.1。
func normalizeLocalListenAddr(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return defaultLocalListenAddr, false
	}

	host, port, err := net.SplitHostPort(trimmed)
	if err != nil {
		bare := strings.Trim(trimmed, "[]")
		if strings.EqualFold(bare, "localhost") {
			return defaultLocalListenAddr, true
		}
		if ip, parseErr := netip.ParseAddr(bare); parseErr == nil {
			ip = ip.Unmap()
			if ip.Zone() == "" && ip.IsLoopback() {
				return net.JoinHostPort(ip.String(), defaultLocalListenPort), true
			}
		}
		return defaultLocalListenAddr, true
	}

	clamped := false
	port = strings.TrimSpace(port)
	if portNum, convErr := strconv.Atoi(port); convErr != nil || portNum < 0 || portNum > 65535 {
		port = defaultLocalListenPort
		clamped = true
	} else {
		port = strconv.Itoa(portNum)
	}

	host = strings.TrimSpace(strings.Trim(host, "[]"))
	switch {
	case strings.EqualFold(host, "localhost"):
		host = defaultLocalListenHost
	case host == "":
		host = defaultLocalListenHost
		clamped = true
	default:
		ip, parseErr := netip.ParseAddr(host)
		if parseErr != nil {
			host = defaultLocalListenHost
			clamped = true
		} else {
			ip = ip.Unmap()
			if ip.Zone() != "" || !ip.IsLoopback() {
				host = defaultLocalListenHost
				clamped = true
			} else {
				host = ip.String()
			}
		}
	}

	return net.JoinHostPort(host, port), clamped
}

// listenLoopback 优先绑定规整后的回环地址；若端口被占用或绑定失败，自动回落至 127.0.0.1:0。
func listenLoopback(preferred string, logger *slog.Logger) (net.Listener, string, error) {
	normalized, clamped := normalizeLocalListenAddr(preferred)
	if clamped && logger != nil {
		logger.Warn("本地服务监听地址非回环地址，已强制限制为 127.0.0.1",
			"原始地址", preferred,
			"实际地址", normalized,
		)
	}
	ln, err := net.Listen("tcp", normalized)
	if err != nil {
		if logger != nil {
			logger.Warn("本地服务首选端口绑定失败，自动回落到随机回环端口",
				"首选地址", normalized,
				"错误", err,
			)
		}
		ln, err = net.Listen("tcp", defaultLocalListenHost+":0")
		if err != nil {
			return nil, "", fmt.Errorf("listen local loopback fallback: %w", err)
		}
	}
	return ln, ln.Addr().String(), nil
}

// resolveLocalDBPath 计算本地 SQLite 数据库绝对路径并确保父目录以 0700 权限存在。
func resolveLocalDBPath(localDB, cfgPath string) (string, error) {
	p := strings.TrimSpace(localDB)
	if p == "" {
		baseCfg := strings.TrimSpace(cfgPath)
		if baseCfg == "" {
			baseCfg = "monitor.json"
		}
		if absCfg, err := filepath.Abs(baseCfg); err == nil {
			baseCfg = absCfg
		}
		p = filepath.Join(filepath.Dir(baseCfg), defaultLocalDBFilename)
	}
	absPath, err := filepath.Abs(p)
	if err != nil {
		absPath = filepath.Clean(p)
	}
	if err := os.MkdirAll(filepath.Dir(absPath), 0o700); err != nil {
		return "", fmt.Errorf("create local db dir: %w", err)
	}
	return absPath, nil
}

// writeLocalReadyFileAtomic 以临时文件 + 0600 权限 + 原子重命名方式写入本地服务就绪文件。
func writeLocalReadyFileAtomic(path string, info localServerReadyInfo) error {
	p := strings.TrimSpace(path)
	if p == "" {
		return nil
	}
	dir := filepath.Dir(p)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create ready file dir: %w", err)
	}
	data, err := json.MarshalIndent(info, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal ready file: %w", err)
	}
	data = append(data, '\n')

	tmp, err := os.CreateTemp(dir, ".local-ready-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp ready file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()

	if runtime.GOOS != "windows" {
		if err := tmp.Chmod(0o600); err != nil {
			_ = tmp.Close()
			return fmt.Errorf("chmod temp ready file: %w", err)
		}
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp ready file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp ready file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp ready file: %w", err)
	}
	if err := os.Rename(tmpPath, p); err != nil {
		return fmt.Errorf("rename ready file: %w", err)
	}
	cleanupTmp = false
	return nil
}

// removeLocalReadyFile 在优雅退出时清理当前进程写入的就绪文件（若已被其他进程覆盖则不误删）。
func removeLocalReadyFile(path string, expectedPID int) {
	p := strings.TrimSpace(path)
	if p == "" {
		return
	}
	if expectedPID > 0 {
		if data, err := os.ReadFile(p); err == nil {
			var info localServerReadyInfo
			if json.Unmarshal(data, &info) == nil && info.PID > 0 && info.PID != expectedPID {
				return
			}
		}
	}
	_ = os.Remove(p)
}

func defaultLocalPricingConfig() pricing.CombinedConfig {
	return pricing.CombinedConfig{
		EnableLiteLLM: true,
		LiteLLM: pricing.LiteLLMConfig{
			URL: envOr("LITELLM_PRICING_URL", pricing.DefaultLiteLLMURL),
		},
		EnableOpenRouter: true,
		OpenRouter: pricing.Config{
			BaseURL: envOr("OPENROUTER_API_URL", "https://openrouter.ai/api/v1"),
			APIKey:  envOr("OPENROUTER_API_KEY", ""),
		},
	}
}

// startEmbeddedLocalServer 初始化本地 SQLite、绑定回环端口、拉起 HTTP/WS 与后台清理/价表同步循环，
// 并在就绪后立即原子写入可选的 ready 文件。
func startEmbeddedLocalServer(opts localServerOptions) (*embeddedLocalServer, error) {
	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}
	key := strings.TrimSpace(opts.Key)
	if key == "" {
		return nil, fmt.Errorf("local server requires non-empty key")
	}

	dbPath, err := resolveLocalDBPath(opts.DBPath, opts.ConfigPath)
	if err != nil {
		return nil, err
	}

	st, err := store.NewSQLite(dbPath)
	if err != nil {
		return nil, fmt.Errorf("open local sqlite store: %w", err)
	}
	st.SetMCPSecretKey(key)

	ln, boundAddr, err := listenLoopback(opts.PreferredAddr, logger)
	if err != nil {
		_ = st.Close()
		return nil, err
	}

	releaseCacheDir := filepath.Join(filepath.Dir(dbPath), "release-cache")
	srv := &server.Server{
		Key:             key,
		SecretKey:       key,
		Store:           st,
		Hub:             server.NewHub(),
		Logger:          logger,
		ReleaseCacheDir: releaseCacheDir,
	}

	httpSrv := &http.Server{
		Addr:              boundAddr,
		Handler:           srv.Routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	cleanupStop := make(chan struct{})
	cleanupDone := make(chan struct{})
	go func() {
		defer close(cleanupDone)
		srv.RunCleanupLoop(cleanupStop, defaultLocalCleanupEvery, defaultLocalHistoryTTLSec, defaultLocalHistoryMax, defaultLocalOfflineAfterSec)
	}()

	priceCfg := defaultLocalPricingConfig()
	if opts.PricingConfig != nil {
		priceCfg = *opts.PricingConfig
	}
	priceCtx, priceCancel := context.WithCancel(context.Background())
	pricingDone := make(chan struct{})
	// 模型价表同步在独立协程内异步执行，失败仅记日志并静默回落内置价表，绝不阻塞启动或退出进程。
	go func() {
		defer close(pricingDone)
		pricing.RunCombinedLoop(priceCtx, priceCfg, st, defaultLocalPricingInterval, true, func(msg string, args ...any) {
			if strings.Contains(msg, "failed") {
				logger.Warn(msg, args...)
			} else {
				logger.Info(msg, args...)
			}
		})
	}()

	go func() {
		if serveErr := httpSrv.Serve(ln); serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			logger.Error("内嵌本地服务监听异常退出", "监听地址", boundAddr, "错误", serveErr)
			if opts.OnServeError != nil {
				opts.OnServeError(serveErr)
			}
		}
	}()

	startedAt := time.Now().UTC()
	baseURL := "http://" + boundAddr
	readyPath := strings.TrimSpace(opts.ReadyFile)
	embedded := &embeddedLocalServer{
		BaseURL:     baseURL,
		ListenAddr:  boundAddr,
		DBPath:      dbPath,
		ReadyFile:   readyPath,
		StartedAt:   startedAt,
		Store:       st,
		Server:      srv,
		HTTPServer:  httpSrv,
		cleanupStop: cleanupStop,
		cleanupDone: cleanupDone,
		priceCancel: priceCancel,
		pricingDone: pricingDone,
	}

	if readyPath != "" {
		info := localServerReadyInfo{
			PID:        os.Getpid(),
			BaseURL:    baseURL,
			ListenAddr: boundAddr,
			DBPath:     dbPath,
			MachineID:  opts.MachineID,
			Version:    buildinfo.Version,
			StartedAt:  startedAt.Format(time.RFC3339),
		}
		if err := writeLocalReadyFileAtomic(readyPath, info); err != nil {
			// 就绪文件并未成功落盘，清空 ReadyFile 避免停机清理误删可能已存在的旧文件。
			embedded.ReadyFile = ""
			_ = embedded.Shutdown(nil)
			return nil, err
		}
	}

	logger.Info("内嵌本地服务已启动",
		"监听地址", boundAddr,
		"数据库", dbPath,
		"就绪文件", readyPath,
	)
	return embedded, nil
}

// Shutdown 按顺序关闭内嵌 HTTP 服务、断开残留 WebSocket、停止清理与价表循环、关闭 SQLite 并删除就绪文件。
func (e *embeddedLocalServer) Shutdown(ctx context.Context) error {
	if e == nil {
		return nil
	}
	var firstErr error
	e.shutdownOnce.Do(func() {
		if ctx == nil {
			var cancel context.CancelFunc
			ctx, cancel = context.WithTimeout(context.Background(), defaultLocalHTTPShutdownTimeout)
			defer cancel()
		}

		// 1. 停止接收新连接并等待在途 HTTP 请求在短超时内完成。
		if e.HTTPServer != nil {
			if err := e.HTTPServer.Shutdown(ctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
				firstErr = err
				_ = e.HTTPServer.Close()
			}
		}

		// 2. 主动关闭所有 WebSocket 连接，防止关库后残留读协程继续访问存储。
		if e.Server != nil && e.Server.Hub != nil {
			e.Server.Hub.CloseAll()
		}

		// 3. 停止后台清理与价表同步循环并限时等待退出。
		if e.cleanupStop != nil {
			close(e.cleanupStop)
		}
		if e.priceCancel != nil {
			e.priceCancel()
		}
		waitDoneBounded(e.cleanupDone, defaultLocalLoopWaitTimeout)
		waitDoneBounded(e.pricingDone, defaultLocalLoopWaitTimeout)

		// 4. 关闭 SQLite 存储。
		if e.Store != nil {
			if err := e.Store.Close(); err != nil && firstErr == nil {
				firstErr = err
			}
		}

		// 5. 移除当前进程的就绪文件。
		removeLocalReadyFile(e.ReadyFile, os.Getpid())
	})
	return firstErr
}

func waitDoneBounded(done <-chan struct{}, timeout time.Duration) {
	if done == nil {
		return
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
	}
}
