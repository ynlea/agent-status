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
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/pkg/buildinfo"
)

const maxSelfUpdateBytes = 128 << 20 // 128 MiB

func (p *CommandController) runMonitorCommand(cmd apitypes.MachineCommand) (string, error) {
	switch cmd.Type {
	case apitypes.CommandTypeGetUsageConfig:
		snap := p.Cfg.UsageConfigSnapshot()
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeUpdateUsageConfig:
		snap := p.Cfg.ApplyUsageUpdate(
			cmd.Payload.UsageDisabledAgents,
			cmd.Payload.UsageWSLMode,
			cmd.Payload.UsageDirs,
			cmd.Payload.ClearUsageDirs,
		)
		if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
			if err := persistUsageConfigToFile(cfgPath, snap); err != nil {
				return "", fmt.Errorf("persist monitor.json: %w", err)
			}
		}
		if p.Usage != nil {
			if cmd.Payload.ResetCursors {
				if _, err := p.Usage.ResetForRescan(); err != nil {
					return "", fmt.Errorf("reset cursors: %w", err)
				}
			} else {
				p.Usage.ForceDiscover()
			}
			if p.SyncRescanForTest {
				if err := p.Usage.SyncOnce(); err != nil {
					return "", fmt.Errorf("sync usage: %w", err)
				}
			} else {
				p.Usage.TriggerAsyncSync()
			}
		}
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeRescanUsage:
		if p.Usage == nil {
			return "", fmt.Errorf("usage syncer is disabled on this monitor")
		}
		discovered, err := p.Usage.ResetForRescan()
		if err != nil {
			return "", fmt.Errorf("reset usage cursors: %w", err)
		}
		if p.SyncRescanForTest {
			if err := p.Usage.SyncOnce(); err != nil {
				return "", fmt.Errorf("rescan usage sync: %w", err)
			}
		} else {
			p.Usage.TriggerAsyncSync()
		}
		raw, err := json.Marshal(map[string]interface{}{
			"reset":            true,
			"files_discovered": discovered,
			"rescan_started":   true,
		})
		return string(raw), err

	case apitypes.CommandTypeGetStatusConfig:
		opts := SetupOptions{}
		if p.SetupOptsForTest != nil {
			opts = *p.SetupOptsForTest
		}
		snap := BuildStatusConfigSnapshot(p.Cfg, opts, nil)
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeSetupStatusHooks:
		opts := SetupOptions{}
		if p.SetupOptsForTest != nil {
			opts = *p.SetupOptsForTest
		}
		if cmd.Payload.StatusDisabledAgents != nil || len(cmd.Payload.StatusModes) > 0 || cmd.Payload.ClearStatusModes {
			disabled, modes := p.Cfg.ApplyStatusUpdate(
				cmd.Payload.StatusDisabledAgents,
				cmd.Payload.StatusModes,
				cmd.Payload.ClearStatusModes,
			)
			if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
				if err := persistStatusConfigToFile(cfgPath, disabled, modes); err != nil {
					return "", fmt.Errorf("persist status config: %w", err)
				}
			}
		}
		var results []apitypes.MonitorStatusOpResult
		installSet := map[string]struct{}{}
		if cmd.Payload.InstallAll {
			for _, info := range DetectStatusAgents(p.Cfg, opts) {
				if info.Installed && info.SupportsHook && !info.Disabled {
					installSet[info.Agent] = struct{}{}
				}
			}
		}
		for _, a := range cmd.Payload.InstallAgents {
			if slug := sanitizeAgentSlug(a); slug != "unknown" {
				installSet[slug] = struct{}{}
			}
		}
		for _, spec := range allAgentSpecs {
			if _, ok := installSet[spec.Slug]; ok {
				results = append(results, SetupStatusAgent(spec.Slug, opts))
			}
		}
		for _, a := range cmd.Payload.UninstallAgents {
			if slug := sanitizeAgentSlug(a); slug != "unknown" {
				results = append(results, UninstallStatusAgent(slug, opts))
			}
		}
		if p.State != nil {
			p.State.Reload()
		}
		snap := BuildStatusConfigSnapshot(p.Cfg, opts, results)
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeRefreshQuota:
		if p.Quota == nil {
			return "", fmt.Errorf("quota syncer is disabled on this monitor")
		}
		agent := strings.TrimSpace(cmd.Payload.QuotaAgent)
		if p.SyncRescanForTest {
			n, err := p.Quota.SyncOnce(context.Background(), agent, true)
			if err != nil {
				return "", fmt.Errorf("refresh quota: %w", err)
			}
			raw, err := json.Marshal(map[string]interface{}{
				"refreshed": true,
				"agent":     agent,
				"count":     n,
			})
			return string(raw), err
		}
		p.Quota.TriggerAsyncRefresh(agent)
		raw, err := json.Marshal(map[string]interface{}{
			"refreshed": true,
			"agent":     agent,
		})
		return string(raw), err

	case apitypes.CommandTypeGetQuotaConfig:
		var diags []apitypes.QuotaDiagnostic
		if p.Quota != nil {
			diags = p.Quota.Diagnostics()
		}
		snap := p.Cfg.QuotaConfigSnapshot(diags)
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeUpdateQuotaConfig:
		snap := p.Cfg.ApplyQuotaUpdate(cmd.Payload.QuotaDisabledAgents, cmd.Payload.QuotaIntervalSec)
		if cfgPath := strings.TrimSpace(p.Cfg.ConfigPath); cfgPath != "" {
			if err := persistQuotaConfigToFile(cfgPath, snap); err != nil {
				return "", fmt.Errorf("persist quota config: %w", err)
			}
		}
		if p.Quota != nil {
			if p.SyncRescanForTest {
				_, _ = p.Quota.SyncOnce(context.Background(), "", true)
			} else {
				p.Quota.TriggerAsyncRefresh("")
			}
			snap.Diagnostics = p.Quota.Diagnostics()
		}
		raw, err := json.Marshal(snap)
		return string(raw), err

	case apitypes.CommandTypeSelfUpdate:
		return p.executeSelfUpdate(cmd.Payload)

	default:
		return "", fmt.Errorf("unsupported monitor command: %s", cmd.Type)
	}
}

func persistUsageConfigToFile(cfgPath string, snap apitypes.MonitorUsageConfigSnapshot) error {
	rawMap := map[string]interface{}{}
	if data, err := os.ReadFile(cfgPath); err == nil {
		data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(data, &rawMap)
	}
	if len(snap.UsageDisabledAgents) == 0 {
		delete(rawMap, "usage_disabled_agents")
	} else {
		rawMap["usage_disabled_agents"] = snap.UsageDisabledAgents
	}
	if snap.UsageWSLMode == "" || snap.UsageWSLMode == WSLModeBoth {
		delete(rawMap, "usage_wsl_mode")
	} else {
		rawMap["usage_wsl_mode"] = snap.UsageWSLMode
	}
	if len(snap.UsageDirs) == 0 {
		delete(rawMap, "usage_dirs")
	} else {
		rawMap["usage_dirs"] = snap.UsageDirs
	}
	out, err := json.MarshalIndent(rawMap, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, cfgPath)
}

func persistStatusConfigToFile(cfgPath string, disabled []string, modes map[string]string) error {
	rawMap := map[string]interface{}{}
	if data, err := os.ReadFile(cfgPath); err == nil {
		data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(data, &rawMap)
	}
	if len(disabled) == 0 {
		delete(rawMap, "status_disabled_agents")
	} else {
		rawMap["status_disabled_agents"] = disabled
	}
	if len(modes) == 0 {
		delete(rawMap, "status_modes")
	} else {
		rawMap["status_modes"] = modes
	}
	out, err := json.MarshalIndent(rawMap, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, cfgPath)
}

func persistQuotaConfigToFile(cfgPath string, snap apitypes.MonitorQuotaConfigSnapshot) error {
	rawMap := map[string]interface{}{}
	if data, err := os.ReadFile(cfgPath); err == nil {
		data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(data, &rawMap)
	}
	if len(snap.QuotaDisabledAgents) == 0 {
		delete(rawMap, "quota_disabled_agents")
	} else {
		rawMap["quota_disabled_agents"] = snap.QuotaDisabledAgents
	}
	if snap.QuotaIntervalSec > 0 && snap.QuotaIntervalSec != 300 {
		rawMap["quota_interval_sec"] = snap.QuotaIntervalSec
	} else {
		delete(rawMap, "quota_interval_sec")
	}
	out, err := json.MarshalIndent(rawMap, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, cfgPath)
}

func (p *CommandController) resolveSelfUpdateURL(payload apitypes.CommandPayload) (string, error) {
	base, err := p.Rep.baseURL()
	if err != nil {
		return "", err
	}
	dl := strings.TrimSpace(payload.DownloadURL)
	if dl != "" {
		if strings.HasPrefix(dl, "/") {
			return base + dl, nil
		}
		if strings.HasPrefix(dl, "http://") || strings.HasPrefix(dl, "https://") {
			return dl, nil
		}
		return "", fmt.Errorf("invalid download_url scheme")
	}
	ver := strings.TrimSpace(payload.TargetVersion)
	if ver == "" {
		ver = "latest"
	}
	q := url.Values{}
	q.Set("version", ver)
	q.Set("os", runtime.GOOS)
	q.Set("arch", runtime.GOARCH)
	q.Set("component", "monitor")
	return base + "/api/v1/releases/download?" + q.Encode(), nil
}

func (p *CommandController) executeSelfUpdate(payload apitypes.CommandPayload) (string, error) {
	exePath := strings.TrimSpace(p.SelfUpdateExecPath)
	if exePath == "" {
		resolved, err := os.Executable()
		if err != nil {
			return "", fmt.Errorf("resolve executable: %w", err)
		}
		if realPath, err := filepath.EvalSymlinks(resolved); err == nil {
			resolved = realPath
		}
		exePath = resolved
	}

	dlURL, err := p.resolveSelfUpdateURL(payload)
	if err != nil {
		return "", err
	}
	req, err := http.NewRequest(http.MethodGet, dlURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+p.Cfg.Key)
	req.Header.Set("User-Agent", "agent-status-monitor/"+buildinfo.Version)

	client := &http.Client{Timeout: 120 * time.Second}
	if p.Rep != nil && p.Rep.Client != nil && p.Rep.Client.Transport != nil {
		client.Transport = p.Rep.Client.Transport
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("download update: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 1024))
		return "", fmt.Errorf("download update status %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	hdrSHA := strings.ToLower(strings.TrimSpace(resp.Header.Get("X-Content-SHA256")))
	payloadSHA := strings.ToLower(strings.TrimSpace(payload.SHA256))
	if payloadSHA != "" && hdrSHA != "" && payloadSHA != hdrSHA {
		return "", fmt.Errorf("checksum mismatch between command payload and server header")
	}
	expectedSHA := payloadSHA
	if expectedSHA == "" {
		expectedSHA = hdrSHA
	}
	if len(expectedSHA) != 64 {
		return "", fmt.Errorf("missing valid sha256 checksum for self_update")
	}
	if _, err := hex.DecodeString(expectedSHA); err != nil {
		return "", fmt.Errorf("invalid sha256 checksum format")
	}

	newPath := exePath + ".new"
	_ = os.Remove(newPath)
	outFile, err := os.OpenFile(newPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return "", fmt.Errorf("create staged binary: %w", err)
	}
	hasher := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(outFile, hasher), io.LimitReader(resp.Body, maxSelfUpdateBytes+1))
	syncErr := outFile.Sync()
	closeErr := outFile.Close()
	if copyErr != nil {
		_ = os.Remove(newPath)
		return "", fmt.Errorf("write staged binary: %w", copyErr)
	}
	if syncErr != nil || closeErr != nil {
		_ = os.Remove(newPath)
		return "", fmt.Errorf("flush staged binary: %v / %v", syncErr, closeErr)
	}
	if written == 0 || written > maxSelfUpdateBytes {
		_ = os.Remove(newPath)
		return "", fmt.Errorf("invalid binary size: %d bytes", written)
	}

	gotSHA := hex.EncodeToString(hasher.Sum(nil))
	if gotSHA != expectedSHA {
		_ = os.Remove(newPath)
		return "", fmt.Errorf("sha256 mismatch: expected %s got %s", expectedSHA, gotSHA)
	}

	if err := replaceBinaryWithRollback(exePath, newPath); err != nil {
		_ = os.Remove(newPath)
		return "", err
	}

	toVer := strings.TrimSpace(resp.Header.Get("X-Release-Version"))
	if toVer == "" {
		toVer = strings.TrimSpace(payload.TargetVersion)
	}
	resRaw, err := json.Marshal(map[string]interface{}{
		"updated":           true,
		"from_version":      buildinfo.Version,
		"to_version":        toVer,
		"sha256":            gotSHA,
		"bytes":             written,
		"restart_scheduled": p.OnRequestRestart != nil,
	})
	return string(resRaw), err
}

// replaceBinaryWithRollback swaps exePath with newPath atomically, restoring backup on failure.
func replaceBinaryWithRollback(exePath, newPath string) error {
	if runtime.GOOS != "windows" {
		if err := os.Chmod(newPath, 0o755); err != nil {
			return fmt.Errorf("chmod staged binary: %w", err)
		}
	}
	bakPath := exePath + ".bak"
	_ = os.Remove(bakPath)
	hadOld := false
	if _, err := os.Stat(exePath); err == nil {
		if err := os.Rename(exePath, bakPath); err != nil {
			return fmt.Errorf("backup current binary: %w", err)
		}
		hadOld = true
	}
	if err := os.Rename(newPath, exePath); err != nil {
		if hadOld {
			// 自动回滚到原二进制，确保服务不会损坏。
			_ = os.Rename(bakPath, exePath)
		}
		return fmt.Errorf("activate new binary (rolled back): %w", err)
	}
	return nil
}

// ExchangePairingToken calls POST /api/v1/pairing/exchange using a single-use pairing token.
func ExchangePairingToken(serverURL, token, machineID, machineName string) (*apitypes.ExchangePairingTokenResponse, error) {
	base := normalizeServerURL(serverURL)
	if base == "" {
		return nil, fmt.Errorf("server_url is required")
	}
	token = strings.TrimSpace(token)
	if token == "" {
		return nil, fmt.Errorf("pairing token is required")
	}
	if strings.TrimSpace(machineName) == "" {
		if host, err := os.Hostname(); err == nil {
			machineName = host
		}
	}
	if strings.TrimSpace(machineID) == "" {
		machineID = machineName
	}
	plat := "linux"
	if runtime.GOOS == "windows" {
		plat = "windows"
	}

	reqPayload := apitypes.ExchangePairingTokenRequest{
		Token:       token,
		MachineID:   machineID,
		MachineName: machineName,
		Platform:    plat,
	}
	raw, err := json.Marshal(reqPayload)
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 20 * time.Second}
	resp, err := client.Post(base+"/api/v1/pairing/exchange", "application/json", bytes.NewReader(raw))
	if err != nil {
		return nil, fmt.Errorf("pairing exchange request failed: %w", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("pairing exchange failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var out apitypes.ExchangePairingTokenResponse
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, fmt.Errorf("decode pairing exchange response: %w", err)
	}
	if strings.TrimSpace(out.Key) == "" {
		return nil, fmt.Errorf("server returned empty key")
	}
	if strings.TrimSpace(out.ServerURL) == "" {
		out.ServerURL = base
	}
	if strings.TrimSpace(out.MachineID) == "" {
		out.MachineID = machineID
	}
	if strings.TrimSpace(out.MachineName) == "" {
		out.MachineName = machineName
	}
	return &out, nil
}

// PairAndWriteConfig exchanges a pairing token and atomically writes monitor.json (UTF-8 without BOM, 0600).
func PairAndWriteConfig(cfgPath, serverURL, token, machineID, machineName string) (*apitypes.ExchangePairingTokenResponse, error) {
	exchanged, err := ExchangePairingToken(serverURL, token, machineID, machineName)
	if err != nil {
		return nil, err
	}
	plat := "linux"
	if runtime.GOOS == "windows" {
		plat = "windows"
	}
	// 优先保留已有 monitor.json 中的自定义字段（如 usage_dirs / usage_disabled_agents）。
	doc := map[string]interface{}{}
	if old, err := os.ReadFile(cfgPath); err == nil {
		old = bytes.TrimPrefix(old, []byte{0xEF, 0xBB, 0xBF})
		_ = json.Unmarshal(old, &doc)
	}
	doc["server_url"] = normalizeServerURL(serverURL)
	doc["key"] = exchanged.Key
	if strings.TrimSpace(machineID) != "" || doc["machine_id"] == nil || doc["machine_id"] == "" {
		doc["machine_id"] = exchanged.MachineID
	}
	if strings.TrimSpace(machineName) != "" || doc["machine_name"] == nil || doc["machine_name"] == "" {
		doc["machine_name"] = exchanged.MachineName
	}
	if doc["platform"] == nil || doc["platform"] == "" {
		doc["platform"] = plat
	}
	out, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	out = append(out, '\n')
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return nil, err
	}
	tmp := cfgPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o600); err != nil {
		return nil, err
	}
	if err := os.Rename(tmp, cfgPath); err != nil {
		_ = os.Remove(tmp)
		return nil, err
	}
	return exchanged, nil
}
