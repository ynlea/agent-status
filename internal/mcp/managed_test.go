package mcp

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func reserveFreeLoopbackPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen :0: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port
}

func TestAssembleManagedCommandRejectsDocker(t *testing.T) {
	if _, _, err := AssembleManagedCommand("docker", "run", []string{"alpine"}); err == nil {
		t.Fatal("expected docker runtime to be strictly rejected")
	}
	cmd, args, err := AssembleManagedCommand(apitypes.MCPManagedRuntimeBinary, "/usr/bin/env", []string{"a"})
	if err != nil || cmd != "/usr/bin/env" || len(args) != 1 {
		t.Fatalf("unexpected binary assembly: cmd=%q args=%v err=%v", cmd, args, err)
	}
	cmd, args, err = AssembleManagedCommand(apitypes.MCPManagedRuntimeNode, "server.mjs", []string{"--port", "8080"})
	if err != nil || cmd != "node" || len(args) != 3 || args[0] != "server.mjs" {
		t.Fatalf("unexpected node script assembly: cmd=%q args=%v err=%v", cmd, args, err)
	}
}

func TestManagedProcessWakeRSSLogsPortConflictAndSleepAll(t *testing.T) {
	port := reserveFreeLoopbackPort(t)
	alwaysOnPort := reserveFreeLoopbackPort(t)
	dataDir := t.TempDir()

	autoRestartFalse := false
	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   1,
		MachineID: "test-host",
		Settings:  apitypes.DefaultMCPGatewaySettings(),
		Upstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:          "svc-ondemand",
				Scope:       apitypes.MCPScopeGlobal,
				Transport:   apitypes.MCPTransportStreamableHTTP,
				URL:         fmt.Sprintf("http://127.0.0.1:%d/mcp", port),
				Enabled:     true,
				SleepPolicy: apitypes.MCPSleepPolicyOnDemand,
				Managed: &apitypes.MCPManagedProcessConfig{
					Enabled:         true,
					Runtime:         apitypes.MCPManagedRuntimeBinary,
					Command:         os.Args[0],
					Env:             map[string]string{"QINGYA_TEST_HELPER": "managed_http", "QINGYA_HELPER_PORT": fmt.Sprintf("%d", port)},
					ReadyURL:        fmt.Sprintf("http://127.0.0.1:%d/ready", port),
					StartTimeoutSec: 10,
					StopGraceSec:    2,
					AutoRestart:     &autoRestartFalse,
				},
			},
			{
				ID:          "svc-always",
				Scope:       apitypes.MCPScopeGlobal,
				Transport:   apitypes.MCPTransportStreamableHTTP,
				URL:         fmt.Sprintf("http://127.0.0.1:%d/mcp", alwaysOnPort),
				Enabled:     true,
				SleepPolicy: apitypes.MCPSleepPolicyAlwaysOn,
				Managed: &apitypes.MCPManagedProcessConfig{
					Enabled:         true,
					Runtime:         apitypes.MCPManagedRuntimeBinary,
					Command:         os.Args[0],
					Env:             map[string]string{"QINGYA_TEST_HELPER": "managed_http", "QINGYA_HELPER_PORT": fmt.Sprintf("%d", alwaysOnPort)},
					ReadyURL:        fmt.Sprintf("http://127.0.0.1:%d/ready", alwaysOnPort),
					StartTimeoutSec: 10,
					StopGraceSec:    2,
					AutoRestart:     &autoRestartFalse,
				},
			},
		},
	}

	gw := NewGateway(GatewayOptions{
		MachineID:       "test-host",
		DataDir:         dataDir,
		InitialEnvelope: env,
	})
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = gw.DrainAndStop(ctx)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. 按需唤醒 svc-ondemand 与 svc-always
	res := gw.WakeService(ctx, "global/svc-ondemand")
	if !res.OK || res.Lifecycle == nil || res.Lifecycle.PID <= 0 {
		t.Fatalf("WakeService(svc-ondemand) failed: %+v", res)
	}
	resAlways := gw.WakeService(ctx, "global/svc-always")
	if !resAlways.OK || resAlways.Lifecycle == nil || resAlways.Lifecycle.PID <= 0 {
		t.Fatalf("WakeService(svc-always) failed: %+v", resAlways)
	}

	// 2. 进程树 RSS 采样 > 0 且总内存统计汇总生效
	mem := gw.memCache.SampleTreeBytes([]int{res.Lifecycle.PID})
	if mem <= 0 {
		t.Fatalf("expected positive RSS memory bytes for managed child pid=%d, got %d", res.Lifecycle.PID, mem)
	}
	sum := gw.MachineSummary()
	if sum.TotalMemoryBytes <= 0 {
		t.Fatalf("expected MachineSummary.TotalMemoryBytes > 0, got %d", sum.TotalMemoryBytes)
	}

	// 3. 服务日志环捕获输出且已自动脱敏敏感令牌
	deadline := time.Now().Add(2 * time.Second)
	var logs apitypes.MCPServiceLogsResult
	for time.Now().Before(deadline) {
		logs = gw.GetServiceLogs("global/svc-ondemand", 50)
		foundBoot := false
		for _, e := range logs.Entries {
			if strings.Contains(e.Line, "managed booted") {
				foundBoot = true
				if strings.Contains(e.Line, "qy_ent_deadbeef0123456789") {
					t.Fatalf("service log leaked secret token: %q", e.Line)
				}
			}
		}
		if foundBoot {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}

	// 4. SleepAll(includeAlwaysOn=false) 仅休眠 on_demand，保留 always_on
	sleepRes := gw.SleepAll(ctx, false)
	if !sleepRes.OK || sleepRes.SleptCount != 1 {
		t.Fatalf("SleepAll(includeAlwaysOn=false) expected slept=1, got %+v", sleepRes)
	}
	stOnDemand := gw.managed.StatusFor(gw.EffectiveConfig().Upstreams["global/svc-ondemand"], true)
	stAlways := gw.managed.StatusFor(gw.EffectiveConfig().Upstreams["global/svc-always"], true)
	if stOnDemand.State != apitypes.MCPLifecycleSleeping {
		t.Fatalf("expected svc-ondemand sleeping, got %s", stOnDemand.State)
	}
	if stAlways.State != apitypes.MCPLifecycleRunning {
		t.Fatalf("expected svc-always still running, got %s", stAlways.State)
	}

	// 5. SleepAll(includeAlwaysOn=true) 休眠全部服务
	sleepAllRes := gw.SleepAll(ctx, true)
	if !sleepAllRes.OK || sleepAllRes.SleptCount != 1 {
		t.Fatalf("SleepAll(includeAlwaysOn=true) expected slept=1, got %+v", sleepAllRes)
	}
	stAlways = gw.managed.StatusFor(gw.EffectiveConfig().Upstreams["global/svc-always"], true)
	if stAlways.State != apitypes.MCPLifecycleSleeping {
		t.Fatalf("expected svc-always sleeping after SleepAll(true), got %s", stAlways.State)
	}
}

func TestManagedPortPrecheckAndAutoRestartBackoff(t *testing.T) {
	// 1. 端口占用预检：外部进程占用端口时，唤醒必须失败且不得杀死外部监听者
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen occupied port: %v", err)
	}
	defer ln.Close()
	occupiedPort := ln.Addr().(*net.TCPAddr).Port

	crashPort := reserveFreeLoopbackPort(t)
	crashMarker := filepath.Join(t.TempDir(), "crashed-once")
	autoRestartTrue := true

	env := &apitypes.MCPConfigSyncEnvelope{
		Version:   1,
		MachineID: "test-host",
		Settings:  apitypes.DefaultMCPGatewaySettings(),
		Upstreams: []apitypes.MCPUpstreamTemplate{
			{
				ID:        "svc-occupied",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       fmt.Sprintf("http://127.0.0.1:%d/mcp", occupiedPort),
				Enabled:   true,
				Managed: &apitypes.MCPManagedProcessConfig{
					Enabled:  true,
					Runtime:  apitypes.MCPManagedRuntimeBinary,
					Command:  os.Args[0],
					Env:      map[string]string{"QINGYA_TEST_HELPER": "managed_http", "QINGYA_HELPER_PORT": fmt.Sprintf("%d", occupiedPort)},
					ReadyURL: fmt.Sprintf("http://127.0.0.1:%d/ready", occupiedPort),
				},
			},
			{
				ID:        "svc-flaky",
				Scope:     apitypes.MCPScopeGlobal,
				Transport: apitypes.MCPTransportStreamableHTTP,
				URL:       fmt.Sprintf("http://127.0.0.1:%d/mcp", crashPort),
				Enabled:   true,
				Managed: &apitypes.MCPManagedProcessConfig{
					Enabled:         true,
					Runtime:         apitypes.MCPManagedRuntimeBinary,
					Command:         os.Args[0],
					Env:             map[string]string{"QINGYA_TEST_HELPER": "managed_http", "QINGYA_HELPER_PORT": fmt.Sprintf("%d", crashPort), "QINGYA_HELPER_CRASH_FILE": crashMarker},
					ReadyURL:        fmt.Sprintf("http://127.0.0.1:%d/ready", crashPort),
					StartTimeoutSec: 10,
					StopGraceSec:    2,
					AutoRestart:     &autoRestartTrue,
					MaxRestarts:     3,
				},
			},
		},
	}

	gw := NewGateway(GatewayOptions{
		MachineID:       "test-host",
		DataDir:         t.TempDir(),
		InitialEnvelope: env,
	})
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = gw.DrainAndStop(ctx)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	// 端口预检拒绝
	occRes := gw.WakeService(ctx, "global/svc-occupied")
	if occRes.OK || !strings.Contains(occRes.Error, "already in use") {
		t.Fatalf("expected port precheck error, got %+v", occRes)
	}

	// 意外崩溃后 1s 指数退避自动拉起并恢复 Running
	flakyRes := gw.WakeService(ctx, "global/svc-flaky")
	if !flakyRes.OK {
		t.Fatalf("initial wake of svc-flaky failed: %+v", flakyRes)
	}
	firstPID := flakyRes.Lifecycle.PID

	deadline := time.Now().Add(6 * time.Second)
	recovered := false
	for time.Now().Before(deadline) {
		st := gw.managed.StatusFor(gw.EffectiveConfig().Upstreams["global/svc-flaky"], true)
		if st.State == apitypes.MCPLifecycleRunning && st.PID > 0 && st.PID != firstPID && st.RestartCount >= 1 {
			recovered = true
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if !recovered {
		st := gw.managed.StatusFor(gw.EffectiveConfig().Upstreams["global/svc-flaky"], true)
		t.Fatalf("expected svc-flaky to auto-restart after crash, final status=%+v", st)
	}
}
