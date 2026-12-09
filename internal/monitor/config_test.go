package monitor

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadConfigRequiresServerURLAndKey(t *testing.T) {
	dir := t.TempDir()

	t.Run("missing server_url fails in standalone mode", func(t *testing.T) {
		p := filepath.Join(dir, "missing-url.json")
		if err := os.WriteFile(p, []byte(`{"key":"secret-123","machine_id":"m1"}`), 0o600); err != nil {
			t.Fatalf("write config: %v", err)
		}
		if _, err := LoadConfig(p); err == nil {
			t.Fatal("expected LoadConfig to fail when server_url is missing")
		}
	})

	t.Run("whitespace server_url fails in standalone mode", func(t *testing.T) {
		p := filepath.Join(dir, "blank-url.json")
		if err := os.WriteFile(p, []byte(`{"server_url":"   ","key":"secret-123"}`), 0o600); err != nil {
			t.Fatalf("write config: %v", err)
		}
		if _, err := LoadConfig(p); err == nil {
			t.Fatal("expected LoadConfig to fail when server_url is whitespace")
		}
	})

	t.Run("missing key fails in standalone mode", func(t *testing.T) {
		p := filepath.Join(dir, "missing-key.json")
		if err := os.WriteFile(p, []byte(`{"server_url":"http://127.0.0.1:8080"}`), 0o600); err != nil {
			t.Fatalf("write config: %v", err)
		}
		if _, err := LoadConfig(p); err == nil {
			t.Fatal("expected LoadConfig to fail when key is missing")
		}
	})

	t.Run("valid standalone config succeeds", func(t *testing.T) {
		p := filepath.Join(dir, "valid.json")
		if err := os.WriteFile(p, []byte(`{"server_url":" http://127.0.0.1:8080 ","key":" secret-123 ","machine_id":"m1","machine_name":"Desk"}`), 0o600); err != nil {
			t.Fatalf("write config: %v", err)
		}
		cfg, err := LoadConfig(p)
		if err != nil {
			t.Fatalf("LoadConfig unexpected error: %v", err)
		}
		if cfg.ServerURL != "http://127.0.0.1:8080" {
			t.Fatalf("ServerURL=%q want trimmed URL", cfg.ServerURL)
		}
		if cfg.Key != "secret-123" {
			t.Fatalf("Key=%q want trimmed key", cfg.Key)
		}
		if cfg.CommandPollSec != 5 {
			t.Fatalf("CommandPollSec=%d want 5", cfg.CommandPollSec)
		}
		if !cfg.usageAutoDiscover {
			t.Fatal("expected usageAutoDiscover=true")
		}
	})
}

func TestLoadConfigForLocalServerAllowsEmptyServerURL(t *testing.T) {
	dir := t.TempDir()

	t.Run("allows empty server_url with valid key and strips UTF-8 BOM", func(t *testing.T) {
		p := filepath.Join(dir, "local.json")
		raw := append([]byte{0xEF, 0xBB, 0xBF}, []byte(`{
			"server_url": "",
			"key": "0123456789abcdef0123456789abcdef0123456789abcdef",
			"machine_id": "local-pc",
			"machine_name": "Local PC",
			"command_poll_sec": 0
		}`)...)
		if err := os.WriteFile(p, raw, 0o600); err != nil {
			t.Fatalf("write local config: %v", err)
		}

		cfg, err := LoadConfigForLocalServer(p)
		if err != nil {
			t.Fatalf("LoadConfigForLocalServer unexpected error: %v", err)
		}
		if cfg.ServerURL != "" {
			t.Fatalf("ServerURL=%q want empty", cfg.ServerURL)
		}
		if cfg.Key != "0123456789abcdef0123456789abcdef0123456789abcdef" {
			t.Fatalf("unexpected key: %q", cfg.Key)
		}
		if cfg.MachineID != "local-pc" || cfg.MachineName != "Local PC" {
			t.Fatalf("unexpected machine info: id=%q name=%q", cfg.MachineID, cfg.MachineName)
		}
		if cfg.CommandPollSec != 0 {
			t.Fatalf("CommandPollSec=%d want explicit 0 preserved", cfg.CommandPollSec)
		}
		if cfg.ReportIntervalSec != 60 {
			t.Fatalf("ReportIntervalSec=%d want default 60", cfg.ReportIntervalSec)
		}
		if strings.TrimSpace(cfg.MCPDataDir) == "" || strings.TrimSpace(cfg.UsageStateFile) == "" || strings.TrimSpace(cfg.QuotaStateFile) == "" {
			t.Fatalf("expected default state paths populated: mcp=%q usage=%q quota=%q", cfg.MCPDataDir, cfg.UsageStateFile, cfg.QuotaStateFile)
		}
	})

	t.Run("rejects empty key in local-server mode", func(t *testing.T) {
		p := filepath.Join(dir, "local-no-key.json")
		if err := os.WriteFile(p, []byte(`{"server_url":"","key":"   ","machine_id":"local-pc"}`), 0o600); err != nil {
			t.Fatalf("write config: %v", err)
		}
		if _, err := LoadConfigForLocalServer(p); err == nil {
			t.Fatal("expected LoadConfigForLocalServer to fail when key is empty")
		}
	})

	t.Run("LoadConfigWithOptions enforces strict default", func(t *testing.T) {
		p := filepath.Join(dir, "opts.json")
		if err := os.WriteFile(p, []byte(`{"key":"abc"}`), 0o600); err != nil {
			t.Fatalf("write config: %v", err)
		}
		if _, err := LoadConfigWithOptions(p, LoadConfigOptions{}); err == nil {
			t.Fatal("expected strict LoadConfigWithOptions to reject empty server_url")
		}
		if _, err := LoadConfigWithOptions(p, LoadConfigOptions{AllowEmptyServerURL: true}); err != nil {
			t.Fatalf("expected AllowEmptyServerURL=true to succeed: %v", err)
		}
	})
}
