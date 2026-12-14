package monitor_test

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/monitor"
	"github.com/ynlea/agent-status/internal/server"
	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestMonitorRemoteOpsAndSelfUpdate(t *testing.T) {
	relSrcDir := t.TempDir()
	relCacheDir := t.TempDir()

	// 为当前运行 OS/Arch 准备模拟新版监测端二进制。
	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	assetName := "agent-status-monitor-" + runtime.GOOS + "-" + runtime.GOARCH + ext
	newBinContent := []byte("MOCK-NEW-MONITOR-BINARY-v9.9.9\n")
	sumArr := sha256.Sum256(newBinContent)
	newBinSHA := hex.EncodeToString(sumArr[:])

	if err := os.WriteFile(filepath.Join(relSrcDir, "latest.json"), []byte(`{"tag":"v9.9.9"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relSrcDir, assetName), newBinContent, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relSrcDir, "sha256sums.txt"), []byte(newBinSHA+"  "+assetName+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	st := store.NewMemory(50)
	srv := &server.Server{
		Key:             "test-secret-key",
		Store:           st,
		Hub:             server.NewHub(),
		ReleaseBaseURL:  relSrcDir,
		ReleaseCacheDir: relCacheDir,
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 准备临时 monitor.json、用量日志与伪造当前二进制。
	workDir := t.TempDir()
	cfgPath := filepath.Join(workDir, "monitor.json")
	claudeDir := filepath.Join(workDir, "claude-projects", "demo")
	if err := os.MkdirAll(claudeDir, 0o755); err != nil {
		t.Fatal(err)
	}
	sampleJSONL := `{"type":"assistant","uuid":"u1","sessionId":"s-remote","timestamp":"2026-12-01T10:00:00Z","message":{"id":"msg1","model":"claude-sonnet-4-5","usage":{"input_tokens":300,"output_tokens":100}}}` + "\n"
	if err := os.WriteFile(filepath.Join(claudeDir, "s-remote.jsonl"), []byte(sampleJSONL), 0o644); err != nil {
		t.Fatal(err)
	}

	if err := os.WriteFile(cfgPath, []byte(`{"server_url":"`+ts.URL+`","key":"test-secret-key","machine_id":"m-ops","machine_name":"ops-node","claude_projects_dir":"`+filepath.ToSlash(filepath.Join(workDir, "claude-projects"))+`","usage_state_file":"`+filepath.ToSlash(filepath.Join(workDir, "cursors.json"))+`"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := &monitor.Config{
		ServerURL:         ts.URL,
		Key:               "test-secret-key",
		MachineID:         "m-ops",
		MachineName:       "ops-node",
		ClaudeProjectsDir: filepath.Join(workDir, "claude-projects"),
		UsageStateFile:    filepath.Join(workDir, "cursors.json"),
		ConfigPath:        cfgPath,
		CommandPollSec:    1,
	}
	rep := monitor.NewReporter(cfg)
	us := monitor.NewUsageSyncer(cfg, rep, nil)

	fakeExe := filepath.Join(workDir, "agent-status-monitor"+ext)
	origContent := []byte("OLD-MONITOR-BINARY-v0.1.0\n")
	if err := os.WriteFile(fakeExe, origContent, 0o755); err != nil {
		t.Fatal(err)
	}

	var restarted atomic.Bool
	pc := &monitor.CommandController{
		Cfg:                cfg,
		Rep:                rep,
		Usage:              us,
		SelfUpdateExecPath: fakeExe,
		SyncRescanForTest:  true,
		OnRequestRestart:   func() { restarted.Store(true) },
	}

	// 启动 CommandController 后台循环（WebSocket + 轮询）。
	stop := make(chan struct{})
	defer close(stop)
	go pc.RunLoop(stop)

	waitCmd := func(id string) apitypes.MachineCommand {
		t.Helper()
		deadline := time.Now().Add(8 * time.Second)
		for time.Now().Before(deadline) {
			c, err := st.GetCommand(id)
			if err == nil && apitypes.CommandTerminal(c.Status) {
				return c
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatalf("command %s timed out waiting for terminal status", id)
		return apitypes.MachineCommand{}
	}

	// 1. get_usage_config
	cGet, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeGetUsageConfig,
	})
	if err != nil {
		t.Fatal(err)
	}
	doneGet := waitCmd(cGet.ID)
	if doneGet.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("get_usage_config failed: %+v", doneGet)
	}
	var snap apitypes.MonitorUsageConfigSnapshot
	if err := json.Unmarshal([]byte(doneGet.ResultJSON), &snap); err != nil {
		t.Fatalf("unmarshal get_usage_config result: %v (%s)", err, doneGet.ResultJSON)
	}
	if snap.OS != runtime.GOOS || snap.Arch != runtime.GOARCH {
		t.Fatalf("unexpected snapshot: %+v", snap)
	}

	// 2. rescan_usage -> 触发全量重扫并将样本事件上传至服务端
	cRescan, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeRescanUsage,
	})
	if err != nil {
		t.Fatal(err)
	}
	doneRescan := waitCmd(cRescan.ID)
	if doneRescan.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("rescan_usage failed: %+v", doneRescan)
	}
	hist := st.ListSessionHistory(apitypes.SessionHistoryQuery{MachineID: "m-ops", RollupSubagents: true})
	if hist.Total != 1 || hist.Items[0].SessionID != "s-remote" {
		t.Fatalf("expected rescan to upload s-remote, got %+v", hist)
	}

	// 3. update_usage_config -> 禁用 pi 与 omp，验证持久化到 monitor.json 且保留原字段
	disabled := []string{"pi", "omp"}
	wslMode := "native-only"
	cUpd, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeUpdateUsageConfig,
		Payload: apitypes.CommandPayload{
			UsageDisabledAgents: &disabled,
			UsageWSLMode:        &wslMode,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	doneUpd := waitCmd(cUpd.ID)
	if doneUpd.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("update_usage_config failed: %+v", doneUpd)
	}
	if !cfg.UsageAgentDisabled("pi") || !cfg.UsageAgentDisabled("omp") || cfg.UsageAgentDisabled("claude") {
		t.Fatalf("disabled agents not applied in memory")
	}
	reloaded, err := monitor.LoadConfig(cfgPath)
	if err != nil {
		t.Fatalf("reload persisted monitor.json: %v", err)
	}
	if !reloaded.UsageAgentDisabled("pi") || reloaded.EffectiveWSLMode() != monitor.WSLModeNativeOnly || reloaded.Key != "test-secret-key" {
		t.Fatalf("persisted config mismatch: %+v", reloaded)
	}

	// 4. self_update 校验失败（错误的 SHA256）：必须拒绝且保留原二进制
	cBadUpd, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v9.9.9",
			SHA256:        "0000000000000000000000000000000000000000000000000000000000000000",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	doneBad := waitCmd(cBadUpd.ID)
	if doneBad.Status != apitypes.CommandStatusFailed {
		t.Fatalf("expected failed on sha256 mismatch, got %+v", doneBad)
	}
	curBytes, _ := os.ReadFile(fakeExe)
	if string(curBytes) != string(origContent) {
		t.Fatalf("binary modified despite sha256 mismatch!")
	}

	// 4.5 self_update 预检失败：模拟新程序无法通过自检，必须中止且保留原二进制
	cBadPre, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v9.9.9",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	doneBadPre := waitCmd(cBadPre.ID)
	if doneBadPre.Status != apitypes.CommandStatusFailed || doneBadPre.Stage != apitypes.CommandStageVerifying {
		t.Fatalf("expected failed at verifying stage when precheck fails, got %+v", doneBadPre)
	}
	curBytes, _ = os.ReadFile(fakeExe)
	if string(curBytes) != string(origContent) {
		t.Fatalf("binary modified despite precheck failure!")
	}

	// 5. self_update 正常升级：校验 SHA256 + 预检通过 -> 原子替换 -> 生成 .bak/.upgrade.json -> 进入 awaiting_online -> 触发重启回调 -> 新版本心跳上线确认完成
	pc.SelfUpdatePrecheckForTest = func(string) error { return nil }
	cSelf, err := st.EnqueueCommand("m-ops", apitypes.EnqueueCommandRequest{
		App:  apitypes.CommandAppMonitor,
		Type: apitypes.CommandTypeSelfUpdate,
		Payload: apitypes.CommandPayload{
			TargetVersion: "v9.9.9",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	// 等待进入 awaiting_online 阶段（尚未收到新版心跳前不得提前标为 succeeded）
	awaitDeadline := time.Now().Add(8 * time.Second)
	var awaitingCmd apitypes.MachineCommand
	for time.Now().Before(awaitDeadline) {
		c, err := st.GetCommand(cSelf.ID)
		if err == nil && c.Stage == apitypes.CommandStageAwaitingOnline {
			awaitingCmd = c
			break
		}
		if err == nil && apitypes.CommandTerminal(c.Status) {
			t.Fatalf("self_update ended prematurely: %+v", c)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if awaitingCmd.Status != apitypes.CommandStatusRunning || awaitingCmd.Stage != apitypes.CommandStageAwaitingOnline {
		t.Fatalf("expected running+awaiting_online, got %+v", awaitingCmd)
	}
	updatedBytes, _ := os.ReadFile(fakeExe)
	if string(updatedBytes) != string(newBinContent) {
		t.Fatalf("expected replaced binary content, got %q", string(updatedBytes))
	}
	bakBytes, _ := os.ReadFile(fakeExe + ".bak")
	if string(bakBytes) != string(origContent) {
		t.Fatalf("expected .bak to hold original binary, got %q", string(bakBytes))
	}
	if marker, err := monitor.LoadUpgradeMarker(fakeExe); err != nil || marker == nil || marker.CommandID != cSelf.ID {
		t.Fatalf("expected upgrade marker for %s, got marker=%+v err=%v", cSelf.ID, marker, err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for !restarted.Load() && time.Now().Before(deadline) {
		time.Sleep(30 * time.Millisecond)
	}
	if !restarted.Load() {
		t.Fatalf("expected OnRequestRestart to be called after self_update")
	}
	// 模拟新版本启动后向服务端上报心跳，服务端自动推进升级任务为 succeeded
	if confirmed, ok := st.ConfirmSelfUpdateOnline("m-ops", "v9.9.9", newBinSHA, time.Now().UTC()); !ok || confirmed == nil || confirmed.Status != apitypes.CommandStatusSucceeded {
		t.Fatalf("expected ConfirmSelfUpdateOnline to complete upgrade, got ok=%v cmd=%+v", ok, confirmed)
	}
}

func TestPairAndWriteConfig(t *testing.T) {
	st := store.NewMemory(20)
	srv := &server.Server{
		Key:   "pair-master-key",
		Store: st,
		Hub:   server.NewHub(),
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	tok, _, err := st.CreatePairingToken(5*time.Minute, "edge-box")
	if err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(t.TempDir(), "sub", "monitor.json")
	res, err := monitor.PairAndWriteConfig(cfgPath, ts.URL, tok, "edge-01", "边缘节点")
	if err != nil {
		t.Fatalf("PairAndWriteConfig: %v", err)
	}
	if res.Key != "pair-master-key" {
		t.Fatalf("got key=%q", res.Key)
	}
	loaded, err := monitor.LoadConfig(cfgPath)
	if err != nil {
		t.Fatalf("LoadConfig after pair: %v", err)
	}
	if loaded.Key != "pair-master-key" || loaded.MachineID != "edge-01" || loaded.MachineName != "边缘节点" {
		t.Fatalf("loaded=%+v", loaded)
	}
	// 同一配对码第二次使用必须失败。
	if _, err := monitor.PairAndWriteConfig(cfgPath, ts.URL, tok, "edge-01", "边缘节点"); err == nil {
		t.Fatalf("expected error on reused pairing token")
	}
}

func TestSelfUpdateDownloadURLSecurity(t *testing.T) {
	goodBin := []byte("VALID-EXTERNAL-BINARY-v2.0.0\n")
	goodSumArr := sha256.Sum256(goodBin)
	goodSHA := hex.EncodeToString(goodSumArr[:])
	forgedSHA := strings.Repeat("a", 64)

	var extAuthMu sync.Mutex
	var extAuthSeen []string
	extHTTPS := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		extAuthMu.Lock()
		extAuthSeen = append(extAuthSeen, r.Header.Get("Authorization"))
		extAuthMu.Unlock()
		// 外部服务故意伪造 X-Content-SHA256，验证监测端既不信任它也不携带 Authorization。
		w.Header().Set("X-Content-SHA256", forgedSHA)
		w.Header().Set("X-Release-Version", "v9.9.9-forged")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(goodBin)
	}))
	defer extHTTPS.Close()

	extHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("plain HTTP external download_url must never be contacted: %s", r.URL.String())
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(goodBin)
	}))
	defer extHTTP.Close()

	runOneCmd := func(t *testing.T, serverHandler http.Handler, payload apitypes.CommandPayload) (apitypes.CommandResultRequest, []byte) {
		t.Helper()
		var (
			resMu   sync.Mutex
			resDone = make(chan apitypes.CommandResultRequest, 1)
			pulled  atomic.Bool
		)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch {
			case r.URL.Path == "/api/v1/commands/pull":
				if pulled.Swap(true) {
					_ = json.NewEncoder(w).Encode(apitypes.CommandsPullResponse{Commands: []apitypes.MachineCommand{}})
					return
				}
				_ = json.NewEncoder(w).Encode(apitypes.CommandsPullResponse{
					Commands: []apitypes.MachineCommand{{
						ID:        "cmd-sec-1",
						MachineID: "m-sec",
						App:       apitypes.CommandAppMonitor,
						Type:      apitypes.CommandTypeSelfUpdate,
						Payload:   payload,
					}},
				})
				return
			case strings.HasSuffix(r.URL.Path, "/progress"):
				w.WriteHeader(http.StatusOK)
				return
			case strings.HasSuffix(r.URL.Path, "/result"):
				var req apitypes.CommandResultRequest
				_ = json.NewDecoder(r.Body).Decode(&req)
				resMu.Lock()
				select {
				case resDone <- req:
				default:
				}
				resMu.Unlock()
				w.WriteHeader(http.StatusOK)
				return
			default:
				if serverHandler != nil {
					serverHandler.ServeHTTP(w, r)
					return
				}
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		workDir := t.TempDir()
		fakeExe := filepath.Join(workDir, "agent-status-monitor")
		orig := []byte("ORIGINAL-BIN\n")
		if err := os.WriteFile(fakeExe, orig, 0o755); err != nil {
			t.Fatal(err)
		}
		cfg := &monitor.Config{
			ServerURL:      srv.URL,
			Key:            "super-secret-api-key",
			MachineID:      "m-sec",
			MachineName:    "SecBox",
			CommandPollSec: 1,
		}
		rep := monitor.NewReporter(cfg)
		// 复用 TLS 测试服务端 Transport 以便验证 HTTPS 外部地址。
		rep.Client = &http.Client{
			Timeout:   10 * time.Second,
			Transport: extHTTPS.Client().Transport,
		}
		cc := &monitor.CommandController{
			Cfg:                       cfg,
			Rep:                       rep,
			SelfUpdateExecPath:        fakeExe,
			SelfUpdatePrecheckForTest: func(string) error { return nil },
		}
		stop := make(chan struct{})
		go cc.RunLoop(stop)
		defer close(stop)

		select {
		case res := <-resDone:
			finalBytes, _ := os.ReadFile(fakeExe)
			return res, finalBytes
		case <-time.After(6 * time.Second):
			t.Fatalf("timeout waiting for command result")
			return apitypes.CommandResultRequest{}, nil
		}
	}

	t.Run("rejects_external_http", func(t *testing.T) {
		res, bin := runOneCmd(t, nil, apitypes.CommandPayload{
			DownloadURL: extHTTP.URL + "/monitor.bin",
			SHA256:      goodSHA,
		})
		if res.Status != apitypes.CommandStatusFailed {
			t.Fatalf("expected failed for external http://, got %+v", res)
		}
		if string(bin) != "ORIGINAL-BIN\n" {
			t.Fatalf("binary must remain unchanged")
		}
	})

	t.Run("rejects_external_https_without_payload_sha256", func(t *testing.T) {
		res, bin := runOneCmd(t, nil, apitypes.CommandPayload{
			DownloadURL: extHTTPS.URL + "/monitor.bin",
		})
		if res.Status != apitypes.CommandStatusFailed {
			t.Fatalf("expected failed when external https lacks payload.SHA256, got %+v", res)
		}
		if string(bin) != "ORIGINAL-BIN\n" {
			t.Fatalf("binary must remain unchanged")
		}
	})

	t.Run("external_https_with_payload_sha256_strips_auth_and_ignores_header_sha", func(t *testing.T) {
		extAuthMu.Lock()
		extAuthSeen = nil
		extAuthMu.Unlock()

		res, bin := runOneCmd(t, nil, apitypes.CommandPayload{
			DownloadURL:   extHTTPS.URL + "/monitor.bin",
			TargetVersion: "v2.0.0",
			SHA256:        goodSHA,
		})
		if res.Status != apitypes.CommandStatusSucceeded {
			t.Fatalf("expected succeeded for external https with explicit sha256, got %+v", res)
		}
		if string(bin) != string(goodBin) {
			t.Fatalf("expected replaced binary")
		}
		extAuthMu.Lock()
		seen := append([]string(nil), extAuthSeen...)
		extAuthMu.Unlock()
		if len(seen) == 0 {
			t.Fatalf("expected external https server to receive request")
		}
		for _, hdr := range seen {
			if hdr != "" {
				t.Fatalf("API key leaked to external host in Authorization header: %q", hdr)
			}
		}
	})

	t.Run("same_origin_release_download_sends_auth_and_trusts_header_sha", func(t *testing.T) {
		var gotAuth string
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/api/v1/releases/download" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			gotAuth = r.Header.Get("Authorization")
			w.Header().Set("X-Content-SHA256", goodSHA)
			w.Header().Set("X-Release-Version", "v2.0.0")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(goodBin)
		})
		res, bin := runOneCmd(t, handler, apitypes.CommandPayload{
			DownloadURL: "/api/v1/releases/download?version=v2.0.0",
		})
		if res.Status != apitypes.CommandStatusSucceeded {
			t.Fatalf("expected succeeded for same-origin release download, got %+v", res)
		}
		if gotAuth != "Bearer super-secret-api-key" {
			t.Fatalf("expected Authorization header on same-origin release download, got %q", gotAuth)
		}
		if string(bin) != string(goodBin) {
			t.Fatalf("expected replaced binary")
		}
	})

	t.Run("rejects_same_origin_path_traversal_and_protocol_relative", func(t *testing.T) {
		for _, badURL := range []string{
			"//evil.example/api/v1/releases/download?v=1",
			"/api/v1/releases/download/../../other",
			"/api/v1/other",
		} {
			res, _ := runOneCmd(t, nil, apitypes.CommandPayload{
				DownloadURL: badURL,
			})
			if res.Status != apitypes.CommandStatusFailed {
				t.Fatalf("expected failed for bad download_url %q, got %+v", badURL, res)
			}
		}
	})

	t.Run("redirect_to_external_strips_auth_and_distrusts_header_sha", func(t *testing.T) {
		extAuthMu.Lock()
		extAuthSeen = nil
		extAuthMu.Unlock()

		redirHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, extHTTPS.URL+"/redirected.bin", http.StatusFound)
		})
		// Without payload.SHA256, redirect to external host must fail (cannot trust external X-Content-SHA256).
		resFail, _ := runOneCmd(t, redirHandler, apitypes.CommandPayload{
			DownloadURL: "/api/v1/releases/download?version=v2.0.0",
		})
		if resFail.Status != apitypes.CommandStatusFailed {
			t.Fatalf("expected failed when redirected externally without payload.SHA256, got %+v", resFail)
		}
		// With explicit payload.SHA256, redirect to HTTPS succeeds while stripping Authorization.
		resOK, _ := runOneCmd(t, redirHandler, apitypes.CommandPayload{
			DownloadURL: "/api/v1/releases/download?version=v2.0.0",
			SHA256:      goodSHA,
		})
		if resOK.Status != apitypes.CommandStatusSucceeded {
			t.Fatalf("expected succeeded when redirected to external https with payload.SHA256, got %+v", resOK)
		}
		extAuthMu.Lock()
		seen := append([]string(nil), extAuthSeen...)
		extAuthMu.Unlock()
		for _, hdr := range seen {
			if hdr != "" {
				t.Fatalf("Authorization leaked across redirect to external host: %q", hdr)
			}
		}
	})
}

func TestSelfUpdateDirectDownloadRedirectAndFallback(t *testing.T) {
	ext := ""
	if runtime.GOOS == "windows" {
		ext = ".exe"
	}
	assetName := "agent-status-monitor-" + runtime.GOOS + "-" + runtime.GOARCH + ext
	goodBin := []byte("DIRECT-DOWNLOAD-VALID-MONITOR-v2.1.0\n")
	goodSumArr := sha256.Sum256(goodBin)
	goodSHA := hex.EncodeToString(goodSumArr[:])
	badSHA := strings.Repeat("b", 64)

	var (
		ghMode      atomic.Int32 // 0=ok, 1=500, 2=corrupt
		ghHits      atomic.Int32
		proxyHits   atomic.Int32
		authLeakErr atomic.Value
	)
	recordAuthCheck := func(r *http.Request) {
		if h := r.Header.Get("Authorization"); h != "" {
			authLeakErr.Store("leaked Authorization: " + h)
		}
	}

	fakeGH := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		recordAuthCheck(r)
		ghHits.Add(1)
		switch ghMode.Load() {
		case 1:
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = w.Write([]byte("upstream github error"))
			return
		case 2:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("CORRUPTED-BINARY-CONTENT"))
			return
		default:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(goodBin)
		}
	}))
	defer fakeGH.Close()

	fakeProxy := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		recordAuthCheck(r)
		proxyHits.Add(1)
		wantSuffix := "/" + fakeGH.URL + "/ynlea/agent-status/releases/download/v2.1.0/" + assetName
		if r.URL.Path != wantSuffix {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(goodBin)
	}))
	defer fakeProxy.Close()

	fakeGHAPI := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		recordAuthCheck(r)
		if r.URL.Path != "/repos/ynlea/agent-status/releases/tags/v2.1.0" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"tag_name": "v2.1.0",
			"assets": []map[string]any{
				{
					"name":                 assetName,
					"digest":               "sha256:" + goodSHA,
					"browser_download_url": fakeGH.URL + "/ynlea/agent-status/releases/download/v2.1.0/" + assetName,
				},
			},
		})
	}))
	defer fakeGHAPI.Close()

	// 合并多个 httptest TLS 服务的证书到单一 Transport（同一测试包内它们共享 Go 默认测试根证书，但显式合并更稳妥）。
	sharedTransport := fakeGH.Client().Transport.(*http.Transport).Clone()
	sharedTransport.TLSClientConfig.InsecureSkipVerify = true

	runCase := func(t *testing.T, dlHandler http.Handler, payload apitypes.CommandPayload, proxies []string) (apitypes.CommandResultRequest, []byte) {
		t.Helper()
		var (
			resDone = make(chan apitypes.CommandResultRequest, 1)
			pulled  atomic.Bool
		)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch {
			case r.URL.Path == "/api/v1/commands/pull":
				if pulled.Swap(true) {
					_ = json.NewEncoder(w).Encode(apitypes.CommandsPullResponse{Commands: []apitypes.MachineCommand{}})
					return
				}
				_ = json.NewEncoder(w).Encode(apitypes.CommandsPullResponse{
					Commands: []apitypes.MachineCommand{{
						ID:        "cmd-direct-1",
						MachineID: "m-direct",
						App:       apitypes.CommandAppMonitor,
						Type:      apitypes.CommandTypeSelfUpdate,
						Payload:   payload,
					}},
				})
				return
			case strings.HasSuffix(r.URL.Path, "/progress"):
				w.WriteHeader(http.StatusOK)
				return
			case strings.HasSuffix(r.URL.Path, "/result"):
				var req apitypes.CommandResultRequest
				_ = json.NewDecoder(r.Body).Decode(&req)
				select {
				case resDone <- req:
				default:
				}
				w.WriteHeader(http.StatusOK)
				return
			case r.URL.Path == "/api/v1/releases/download":
				dlHandler.ServeHTTP(w, r)
				return
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		workDir := t.TempDir()
		fakeExe := filepath.Join(workDir, "agent-status-monitor"+ext)
		if err := os.WriteFile(fakeExe, []byte("OLD-BIN\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		cfg := &monitor.Config{
			ServerURL:      srv.URL,
			Key:            "direct-test-key",
			MachineID:      "m-direct",
			MachineName:    "DirectBox",
			CommandPollSec: 1,
		}
		rep := monitor.NewReporter(cfg)
		rep.Client = &http.Client{
			Timeout:   10 * time.Second,
			Transport: sharedTransport,
		}
		pList := append([]string(nil), proxies...)
		cc := &monitor.CommandController{
			Cfg:                            cfg,
			Rep:                            rep,
			SelfUpdateExecPath:             fakeExe,
			SelfUpdatePrecheckForTest:      func(string) error { return nil },
			SelfUpdateGitHubBaseForTest:    fakeGH.URL,
			SelfUpdateGitHubAPIBaseForTest: fakeGHAPI.URL,
			SelfUpdateGHProxiesForTest:     &pList,
		}
		stop := make(chan struct{})
		go cc.RunLoop(stop)
		defer close(stop)

		select {
		case res := <-resDone:
			finalBytes, _ := os.ReadFile(fakeExe)
			return res, finalBytes
		case <-time.After(8 * time.Second):
			t.Fatalf("timeout waiting for command result")
			return apitypes.CommandResultRequest{}, nil
		}
	}

	targetGHAssetURL := fakeGH.URL + "/ynlea/agent-status/releases/download/v2.1.0/" + assetName

	t.Run("server_302_with_trusted_sha_downloads_directly", func(t *testing.T) {
		ghMode.Store(0)
		ghHits.Store(0)
		proxyHits.Store(0)

		dlHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("X-Release-Version", "v2.1.0")
			w.Header().Set("X-Content-SHA256", goodSHA)
			http.Redirect(w, r, targetGHAssetURL, http.StatusFound)
		})
		res, bin := runCase(t, dlHandler, apitypes.CommandPayload{TargetVersion: "v2.1.0"}, []string{fakeProxy.URL + "/"})
		if res.Status != apitypes.CommandStatusSucceeded {
			t.Fatalf("expected succeeded, got %+v", res)
		}
		if string(bin) != string(goodBin) {
			t.Fatalf("binary not replaced")
		}
		if ghHits.Load() != 1 || proxyHits.Load() != 0 {
			t.Fatalf("expected direct github hit=1 proxy=0, got gh=%d proxy=%d", ghHits.Load(), proxyHits.Load())
		}
	})

	t.Run("direct_github_corrupt_or_error_falls_back_to_proxy", func(t *testing.T) {
		for _, mode := range []int32{1, 2} {
			ghMode.Store(mode)
			ghHits.Store(0)
			proxyHits.Store(0)

			dlHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("X-Release-Version", "v2.1.0")
				http.Redirect(w, r, targetGHAssetURL, http.StatusFound)
			})
			res, bin := runCase(t, dlHandler, apitypes.CommandPayload{
				TargetVersion: "v2.1.0",
				SHA256:        goodSHA,
			}, []string{fakeProxy.URL + "/"})
			if res.Status != apitypes.CommandStatusSucceeded {
				t.Fatalf("mode=%d expected proxy fallback succeeded, got %+v", mode, res)
			}
			if string(bin) != string(goodBin) {
				t.Fatalf("mode=%d binary not replaced", mode)
			}
			if ghHits.Load() < 1 || proxyHits.Load() != 1 {
				t.Fatalf("mode=%d expected gh>=1 proxy=1, got gh=%d proxy=%d", mode, ghHits.Load(), proxyHits.Load())
			}
		}
	})

	t.Run("legacy_server_502_falls_back_to_direct_github_and_api_digest", func(t *testing.T) {
		ghMode.Store(0)
		ghHits.Store(0)
		proxyHits.Store(0)

		dlHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusBadGateway)
			_, _ = w.Write([]byte("upstream timeout"))
		})
		res, bin := runCase(t, dlHandler, apitypes.CommandPayload{
			TargetVersion: "v2.1.0",
		}, []string{fakeProxy.URL + "/"})
		if res.Status != apitypes.CommandStatusSucceeded {
			t.Fatalf("expected legacy 502 fallback succeeded, got %+v", res)
		}
		if string(bin) != string(goodBin) {
			t.Fatalf("binary not replaced")
		}
		if ghHits.Load() != 1 {
			t.Fatalf("expected direct github download hit=1, got %d", ghHits.Load())
		}
	})

	t.Run("rejects_conflicting_server_302_sha_header", func(t *testing.T) {
		ghMode.Store(0)
		dlHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("X-Release-Version", "v2.1.0")
			w.Header().Set("X-Content-SHA256", badSHA)
			http.Redirect(w, r, targetGHAssetURL, http.StatusFound)
		})
		res, bin := runCase(t, dlHandler, apitypes.CommandPayload{
			TargetVersion: "v2.1.0",
			SHA256:        goodSHA,
		}, []string{fakeProxy.URL + "/"})
		if res.Status != apitypes.CommandStatusFailed || res.Stage != apitypes.CommandStageVerifying {
			t.Fatalf("expected verifying failure on sha conflict, got %+v", res)
		}
		if string(bin) != "OLD-BIN\n" {
			t.Fatalf("binary must remain unchanged")
		}
	})

	if leaked := authLeakErr.Load(); leaked != nil {
		t.Fatalf("%v", leaked)
	}
}
