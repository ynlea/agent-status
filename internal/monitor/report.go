package monitor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

var (
	binarySHAOnce  sync.Once
	binarySHACache string
)

// currentBinarySHA256 首次调用时计算当前运行中的监测端可执行文件 SHA256，用于升级双校验。
func currentBinarySHA256() string {
	binarySHAOnce.Do(func() {
		exe, err := os.Executable()
		if err != nil || exe == "" {
			return
		}
		if resolved, err := filepath.EvalSymlinks(exe); err == nil && resolved != "" {
			exe = resolved
		}
		f, err := os.Open(exe)
		if err != nil {
			return
		}
		defer f.Close()
		h := sha256.New()
		if _, err := io.Copy(h, f); err != nil {
			return
		}
		binarySHACache = hex.EncodeToString(h.Sum(nil))
	})
	return binarySHACache
}

type Reporter struct {
	Client *http.Client
	Cfg    *Config
	// MCPGatewaySummary 可选注入：心跳上报时自动附带本地 MCP 网关运行摘要。
	MCPGatewaySummary func() *apitypes.MCPMachineSummary
}

func NewReporter(cfg *Config) *Reporter {
	return &Reporter{
		Client: &http.Client{Timeout: 15 * time.Second},
		Cfg:    cfg,
	}
}

func (r *Reporter) platform() string {
	if r.Cfg.Platform != "" {
		return r.Cfg.Platform
	}
	switch runtime.GOOS {
	case "windows":
		return "windows"
	default:
		return "linux"
	}
}

func (r *Reporter) baseURL() (string, error) {
	url := r.Cfg.ServerURL
	if url == "" {
		return "", fmt.Errorf("empty server_url")
	}
	for len(url) > 0 && url[len(url)-1] == '/' {
		url = url[:len(url)-1]
	}
	return url, nil
}

func (r *Reporter) postJSON(path string, payload interface{}) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	base, err := r.baseURL()
	if err != nil {
		return err
	}
	httpReq, err := http.NewRequest(http.MethodPost, base+path, bytes.NewReader(raw))
	if err != nil {
		return err
	}
	httpReq.Header.Set("Authorization", "Bearer "+r.Cfg.Key)
	httpReq.Header.Set("Content-Type", "application/json")
	// usage backfill batches can be slower
	client := r.Client
	if path == "/api/v1/usage/report" {
		client = &http.Client{Timeout: 60 * time.Second}
	}
	res, err := client.Do(httpReq)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(res.Body, 4096))
	if res.StatusCode >= 300 {
		return fmt.Errorf("%s status %d: %s", path, res.StatusCode, string(body))
	}
	return nil
}

func (r *Reporter) Report(sessions []apitypes.Session) error {
	full := true
	var mcpSummary *apitypes.MCPMachineSummary
	if r.MCPGatewaySummary != nil {
		mcpSummary = r.MCPGatewaySummary()
	}
	reqBody := apitypes.ReportRequest{
		MachineID:    r.Cfg.MachineID,
		MachineName:  r.Cfg.MachineName,
		Platform:     r.platform(),
		Arch:         runtime.GOARCH,
		Version:      buildinfo.Version,
		BinarySHA256: currentBinarySHA256(),
		Sessions:     sessions,
		ReportedAt:   time.Now().UTC(),
		FullSnapshot: &full,
		MCPGateway:   mcpSummary,
	}
	return r.postJSON("/api/v1/report", reqBody)
}

// ReportUsage posts a batch of usage events.
func (r *Reporter) ReportUsage(events []apitypes.UsageEvent) error {
	return r.ReportUsageWithPatches(events, nil)
}

// ReportUsageWithPatches posts usage events and/or OTel timing-only enrichment patches.
func (r *Reporter) ReportUsageWithPatches(events []apitypes.UsageEvent, patches []apitypes.UsageTimingPatch) error {
	return r.ReportUsageFull(events, patches, nil)
}

// ReportUsageFull 上报用量事件、本地遥测计时补丁以及单会话上下文窗口构成快照。
func (r *Reporter) ReportUsageFull(events []apitypes.UsageEvent, patches []apitypes.UsageTimingPatch, snapshots []apitypes.SessionContextBreakdown) error {
	if len(events) == 0 && len(patches) == 0 && len(snapshots) == 0 {
		return nil
	}
	reqBody := apitypes.UsageReportRequest{
		MachineID:        r.Cfg.MachineID,
		MachineName:      r.Cfg.MachineName,
		Platform:         r.platform(),
		ReportedAt:       time.Now().UTC(),
		Events:           events,
		TimingPatches:    patches,
		ContextSnapshots: snapshots,
	}
	return r.postJSON("/api/v1/usage/report", reqBody)
}

// ReportQuotas posts latest subscription quota snapshots & diagnostics for this machine.
func (r *Reporter) ReportQuotas(fullSnapshot bool, snapshots []apitypes.AgentQuotaSnapshot, diagnostics []apitypes.QuotaDiagnostic) error {
	if snapshots == nil {
		snapshots = []apitypes.AgentQuotaSnapshot{}
	}
	reqBody := apitypes.QuotaReportRequest{
		MachineID:    r.Cfg.MachineID,
		MachineName:  r.Cfg.MachineName,
		Platform:     r.platform(),
		ReportedAt:   time.Now().UTC(),
		FullSnapshot: fullSnapshot,
		Snapshots:    snapshots,
		Diagnostics:  diagnostics,
	}
	return r.postJSON("/api/v1/quotas/report", reqBody)
}

func (r *Reporter) httpClient() *http.Client {
	if r != nil && r.Client != nil {
		return r.Client
	}
	return &http.Client{Timeout: 15 * time.Second}
}

func (r *Reporter) doJSONRequest(ctx context.Context, method, path string, payload, out interface{}, maxRespBytes int64) (int, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	base, err := r.baseURL()
	if err != nil {
		return 0, err
	}
	var bodyReader io.Reader
	if payload != nil {
		raw, err := json.Marshal(payload)
		if err != nil {
			return 0, err
		}
		bodyReader = bytes.NewReader(raw)
	}
	httpReq, err := http.NewRequestWithContext(ctx, method, base+path, bodyReader)
	if err != nil {
		return 0, err
	}
	httpReq.Header.Set("Authorization", "Bearer "+r.Cfg.Key)
	if payload != nil {
		httpReq.Header.Set("Content-Type", "application/json")
	}
	res, err := r.httpClient().Do(httpReq)
	if err != nil {
		return 0, err
	}
	defer res.Body.Close()

	if res.StatusCode == http.StatusNotModified {
		return res.StatusCode, nil
	}
	if maxRespBytes <= 0 {
		maxRespBytes = 8 << 20
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, maxRespBytes))
	if err != nil {
		return res.StatusCode, err
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		msg := strings.TrimSpace(string(body))
		if len(msg) > 512 {
			msg = msg[:512]
		}
		return res.StatusCode, fmt.Errorf("%s %s status %d: %s", method, path, res.StatusCode, msg)
	}
	if out != nil && len(bytes.TrimSpace(body)) > 0 {
		if err := json.Unmarshal(body, out); err != nil {
			return res.StatusCode, fmt.Errorf("decode %s response: %w", path, err)
		}
	}
	return res.StatusCode, nil
}

// SyncMCPConfig 拉取当前设备的版本化 MCP 配置同步包；服务端返回 304 时 notModified 为 true。
func (r *Reporter) SyncMCPConfig(ctx context.Context, sinceVersion int64) (*apitypes.MCPConfigSyncEnvelope, bool, error) {
	q := url.Values{}
	q.Set("machine_id", r.Cfg.MachineID)
	if sinceVersion > 0 {
		q.Set("since_version", strconv.FormatInt(sinceVersion, 10))
	}
	var env apitypes.MCPConfigSyncEnvelope
	status, err := r.doJSONRequest(ctx, http.MethodGet, "/api/v1/mcp/sync?"+q.Encode(), nil, &env, 16<<20)
	if err != nil {
		return nil, false, err
	}
	if status == http.StatusNotModified {
		return nil, true, nil
	}
	return &env, false, nil
}

// ReportMCPGateway 上报本地 MCP 网关完整运行态与紧凑调用摘要批次。
func (r *Reporter) ReportMCPGateway(ctx context.Context, req apitypes.MCPGatewayReportRequest) (apitypes.MCPGatewayReportResponse, error) {
	var resp apitypes.MCPGatewayReportResponse
	_, err := r.doJSONRequest(ctx, http.MethodPost, "/api/v1/mcp/report", req, &resp, 1<<20)
	return resp, err
}

// CommitMCPImport 提交从本机客户端配置扫描提取并确认导入的上游模板与加密密钥。
func (r *Reporter) CommitMCPImport(ctx context.Context, req apitypes.MCPImportCommitRequest) (apitypes.MCPClientImportResult, error) {
	var resp apitypes.MCPClientImportResult
	_, err := r.doJSONRequest(ctx, http.MethodPost, "/api/v1/mcp/import/commit", req, &resp, 4<<20)
	return resp, err
}

// GetMCPDeviceOverride 读取指定设备在服务端保存的 MCP 单机覆写配置。
func (r *Reporter) GetMCPDeviceOverride(ctx context.Context, machineID string) (apitypes.MCPDeviceOverride, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		mid = r.Cfg.MachineID
	}
	var ov apitypes.MCPDeviceOverride
	_, err := r.doJSONRequest(ctx, http.MethodGet, "/api/v1/mcp/machines/"+url.PathEscape(mid)+"/override", nil, &ov, 4<<20)
	return ov, err
}

// PutMCPDeviceOverride 更新指定设备在服务端保存的 MCP 单机覆写配置。
func (r *Reporter) PutMCPDeviceOverride(ctx context.Context, machineID string, ov apitypes.MCPDeviceOverride) (apitypes.MCPMutationResponse, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		mid = r.Cfg.MachineID
	}
	ov.MachineID = mid
	var resp apitypes.MCPMutationResponse
	_, err := r.doJSONRequest(ctx, http.MethodPut, "/api/v1/mcp/machines/"+url.PathEscape(mid)+"/override", ov, &resp, 4<<20)
	return resp, err
}

// EnqueueCommand 向中心服务端为指定设备入队一条运维命令（供 CLI 回退如 mcp sleep-all 使用）。
func (r *Reporter) EnqueueCommand(ctx context.Context, machineID string, req apitypes.EnqueueCommandRequest) (apitypes.EnqueueCommandResponse, error) {
	mid := strings.TrimSpace(machineID)
	if mid == "" {
		mid = r.Cfg.MachineID
	}
	var resp apitypes.EnqueueCommandResponse
	_, err := r.doJSONRequest(ctx, http.MethodPost, "/api/v1/machines/"+url.PathEscape(mid)+"/commands", req, &resp, 1<<20)
	return resp, err
}

// GetCommand 查询单条运维命令的执行状态与结果。
func (r *Reporter) GetCommand(ctx context.Context, commandID string) (apitypes.MachineCommand, error) {
	var cmd apitypes.MachineCommand
	_, err := r.doJSONRequest(ctx, http.MethodGet, "/api/v1/commands/"+url.PathEscape(strings.TrimSpace(commandID)), nil, &cmd, 2<<20)
	return cmd, err
}
