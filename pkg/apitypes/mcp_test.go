package apitypes

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestMCPValidationHelpers(t *testing.T) {
	if NormalizeMCPTransport("HTTP") != MCPTransportStreamableHTTP {
		t.Fatalf("expected HTTP to normalize to streamable_http")
	}
	if !ValidMCPTransport("stdio") || !ValidMCPTransport("streamable_http") || !ValidMCPTransport("sse") || !ValidMCPTransport("http") {
		t.Fatalf("expected standard MCP transports to be valid")
	}
	if ValidMCPTransport("grpc") {
		t.Fatalf("expected grpc transport to be invalid")
	}

	if !ValidMCPManagedRuntime("binary") || !ValidMCPManagedRuntime("python") || !ValidMCPManagedRuntime("node") || !ValidMCPManagedRuntime("script") {
		t.Fatalf("expected local managed runtimes to be valid")
	}
	if ValidMCPManagedRuntime("docker") {
		t.Fatalf("docker must not be accepted as a managed runtime")
	}

	if !ValidMCPSlug("context7") || !ValidMCPSlug("my-proj_1") {
		t.Fatalf("expected valid slugs to pass")
	}
	if ValidMCPSlug("") || ValidMCPSlug("global") || ValidMCPSlug("__global__") || ValidMCPSlug("BadSlug") || ValidMCPSlug("-bad") {
		t.Fatalf("expected invalid slugs to fail")
	}

	if got := MCPServiceID("", "github"); got != "global/github" {
		t.Fatalf("unexpected service id: %s", got)
	}
	sc, name, ok := ParseMCPServiceID("proj-a/db")
	if !ok || sc != "proj-a" || name != "db" {
		t.Fatalf("unexpected parsed service id: %q %q %v", sc, name, ok)
	}

	if len(MCPPresetClientIDs) != 16 {
		t.Fatalf("expected 16 preset clients, got %d", len(MCPPresetClientIDs))
	}
}

func TestMCPCommandsRegistered(t *testing.T) {
	mcpCmds := []string{
		CommandTypeMCPSyncConfig,
		CommandTypeMCPGetStatus,
		CommandTypeMCPScanClients,
		CommandTypeMCPPreviewClient,
		CommandTypeMCPApplyClient,
		CommandTypeMCPListSnapshots,
		CommandTypeMCPGetSnapshot,
		CommandTypeMCPRestoreSnapshot,
		CommandTypeMCPDeleteSnapshots,
		CommandTypeMCPImportClients,
		CommandTypeMCPTestUpstream,
		CommandTypeMCPTestTool,
		CommandTypeMCPReplayCall,
		CommandTypeMCPGetCallDetail,
		CommandTypeMCPGetServiceLogs,
		CommandTypeMCPClearServiceLogs,
		CommandTypeMCPWakeService,
		CommandTypeMCPSleepService,
		CommandTypeMCPSleepAllServices,
		CommandTypeMCPFlushPrefixCache,
	}
	for _, cmd := range mcpCmds {
		if !ValidMonitorCommandType(cmd) {
			t.Fatalf("command %q must be accepted by ValidMonitorCommandType", cmd)
		}
		if !ValidCommandType(cmd) {
			t.Fatalf("command %q must be accepted by ValidCommandType", cmd)
		}
	}
}

func TestMCPBackwardCompatibleJSON(t *testing.T) {
	// 确保未设置 MCPGateway / MCP 字段时 JSON 严格 omitempty，不破坏旧版监测端和客户端。
	m := Machine{
		MachineID:   "m1",
		MachineName: "dev",
		Platform:    "linux",
		Online:      true,
		LastSeenAt:  time.Unix(1700000000, 0).UTC(),
	}
	raw, err := json.Marshal(m)
	if err != nil {
		t.Fatalf("marshal machine: %v", err)
	}
	if strings.Contains(string(raw), "mcp_gateway") {
		t.Fatalf("expected mcp_gateway to be omitted when nil: %s", string(raw))
	}

	p := CommandPayload{TargetVersion: "v1.0.0"}
	rawP, err := json.Marshal(p)
	if err != nil {
		t.Fatalf("marshal command payload: %v", err)
	}
	if strings.Contains(string(rawP), `"mcp"`) {
		t.Fatalf("expected mcp payload to be omitted when nil: %s", string(rawP))
	}

	// 验证嵌套 MCP 摘要与命令载荷可正常序列化与反序列化。
	m.MCPGateway = &MCPMachineSummary{
		Enabled:        true,
		State:          MCPGatewayStateRunning,
		ListenAddr:     "127.0.0.1:18790",
		EndpointURL:    "http://127.0.0.1:18790/mcp",
		ServerKey:      MCPDefaultServerKey,
		ConfigVersion:  7,
		ActiveSessions: 3,
		InFlightCalls:  1,
	}
	raw, err = json.Marshal(m)
	if err != nil {
		t.Fatalf("marshal machine with mcp_gateway: %v", err)
	}
	var decoded Machine
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal machine: %v", err)
	}
	if decoded.MCPGateway == nil || decoded.MCPGateway.ActiveSessions != 3 || decoded.MCPGateway.ConfigVersion != 7 {
		t.Fatalf("unexpected decoded MCPGateway: %+v", decoded.MCPGateway)
	}
}
