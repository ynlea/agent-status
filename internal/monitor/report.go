package monitor

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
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
