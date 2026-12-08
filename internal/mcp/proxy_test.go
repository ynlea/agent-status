package mcp

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestProxyParsersCrossPlatform(t *testing.T) {
	// Windows single address + <local> override
	winSingle := parseWindowsProxyServer("127.0.0.1:7897", "localhost;*.corp.local;<local>")
	if !winSingle.Detected || winSingle.Source != "windows_registry" || winSingle.HTTPSURL != "http://127.0.0.1:7897" {
		t.Fatalf("unexpected win single proxy: %+v", winSingle)
	}
	if !strings.Contains(winSingle.NoProxy, "*.corp.local") {
		t.Fatalf("expected *.corp.local in no_proxy, got %q", winSingle.NoProxy)
	}

	// Windows per-scheme ProxyServer
	winMulti := parseWindowsProxyServer("http=127.0.0.1:7890;https=127.0.0.1:7891;socks=127.0.0.1:7892", "")
	if !winMulti.Detected || winMulti.HTTPURL != "http://127.0.0.1:7890" || winMulti.HTTPSURL != "http://127.0.0.1:7891" || winMulti.SOCKSURL != "socks5://127.0.0.1:7892" {
		t.Fatalf("unexpected win multi proxy: %+v", winMulti)
	}

	// macOS scutil --proxy
	macOut := `
<dictionary> {
  ExceptionsList : <array> {
    0 : *.local
    1 : 169.254/16
  }
  HTTPEnable : 1
  HTTPPort : 7890
  HTTPProxy : 127.0.0.1
  HTTPSEnable : 1
  HTTPSPort : 7890
  HTTPSProxy : 127.0.0.1
  SOCKSEnable : 1
  SOCKSPort : 7891
  SOCKSProxy : 127.0.0.1
}
`
	mac := parseScutilProxyOutput(macOut)
	if !mac.Detected || mac.Source != "macos_scutil" || mac.HTTPSURL != "http://127.0.0.1:7890" || mac.SOCKSURL != "socks5://127.0.0.1:7891" {
		t.Fatalf("unexpected macOS proxy: %+v", mac)
	}
	if !strings.Contains(mac.NoProxy, "*.local") {
		t.Fatalf("expected *.local in macOS no_proxy, got %q", mac.NoProxy)
	}

	// KDE kioslaverc
	kdeIni := `
[Proxy Settings]
ProxyType=1
httpProxy=http://127.0.0.1 7890
httpsProxy=http://127.0.0.1 7890
NoProxyFor=localhost,10.0.0.0/8
`
	kde := parseKDEKioslaverc(kdeIni)
	if !kde.Detected || kde.Source != "kde_kioslaverc" || kde.HTTPSURL != "http://127.0.0.1:7890" {
		t.Fatalf("unexpected KDE proxy: %+v", kde)
	}
}

func TestMergeProcessEnvWithProxyAndBypass(t *testing.T) {
	t.Setenv("HTTP_PROXY", "http://127.0.0.1:9999")
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:9999")
	t.Setenv("NODE_USE_ENV_PROXY", "1")

	toMap := func(env []string) map[string]string {
		m := make(map[string]string, len(env))
		for _, e := range env {
			if k, v, ok := strings.Cut(e, "="); ok {
				m[k] = v
			}
		}
		return m
	}

	// 1. Custom proxy injects HTTP_PROXY/HTTPS_PROXY/NO_PROXY + NODE_USE_ENV_PROXY=1,
	//    while service-level env overrides win.
	custom := ResolveEffectiveProxy(&apitypes.MCPProxyConfig{
		Mode:    apitypes.MCPProxyModeCustom,
		URL:     "http://127.0.0.1:7890",
		NoProxy: "internal.lan",
	})
	envMap := toMap(MergeProcessEnvWithProxy(custom, map[string]string{
		"HTTPS_PROXY": "http://127.0.0.1:8888",
	}))
	if envMap["HTTP_PROXY"] != "http://127.0.0.1:7890" {
		t.Fatalf("expected HTTP_PROXY from gateway, got %q", envMap["HTTP_PROXY"])
	}
	if envMap["HTTPS_PROXY"] != "http://127.0.0.1:8888" {
		t.Fatalf("expected service-level HTTPS_PROXY override, got %q", envMap["HTTPS_PROXY"])
	}
	if envMap["NODE_USE_ENV_PROXY"] != "1" {
		t.Fatalf("expected NODE_USE_ENV_PROXY=1, got %q", envMap["NODE_USE_ENV_PROXY"])
	}
	if !strings.Contains(envMap["NO_PROXY"], "localhost") || !strings.Contains(envMap["NO_PROXY"], "internal.lan") {
		t.Fatalf("unexpected NO_PROXY: %q", envMap["NO_PROXY"])
	}

	// 2. Direct mode strips inherited proxy variables.
	direct := ResolveEffectiveProxy(&apitypes.MCPProxyConfig{Mode: apitypes.MCPProxyModeDirect})
	directMap := toMap(MergeProcessEnvWithProxy(direct))
	if directMap["HTTP_PROXY"] != "" || directMap["HTTPS_PROXY"] != "" || directMap["NODE_USE_ENV_PROXY"] != "" {
		t.Fatalf("direct mode should strip proxy env vars, got http=%q https=%q node=%q",
			directMap["HTTP_PROXY"], directMap["HTTPS_PROXY"], directMap["NODE_USE_ENV_PROXY"])
	}

	// 3. HTTP proxy decision func bypasses loopback and no_proxy hosts, proxies external hosts.
	proxyFn := BuildHTTPProxyFunc(custom)
	loopReq, _ := http.NewRequest(http.MethodGet, "http://127.0.0.1:18790/mcp", nil)
	if u, err := proxyFn(loopReq); err != nil || u != nil {
		t.Fatalf("loopback must bypass proxy, got u=%v err=%v", u, err)
	}
	lanReq, _ := http.NewRequest(http.MethodGet, "https://api.internal.lan/v1", nil)
	if u, err := proxyFn(lanReq); err != nil || u != nil {
		t.Fatalf("no_proxy domain must bypass proxy, got u=%v err=%v", u, err)
	}
	extReq, _ := http.NewRequest(http.MethodGet, "https://mcp.context7.com/mcp", nil)
	if u, err := proxyFn(extReq); err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("external host should use custom proxy, got u=%v err=%v", u, err)
	}
}

func TestProxyConnectivityAndRedaction(t *testing.T) {
	if got := RedactProxyURL("http://alice:supersecret@127.0.0.1:7890"); strings.Contains(got, "supersecret") || !strings.Contains(got, "***") {
		t.Fatalf("expected password redacted, got %q", got)
	}

	var proxyHits atomic.Int32
	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		proxyHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer proxySrv.Close()

	// Note: target host must be non-loopback so loopback bypass does not skip our mock proxy.
	res := TestProxyConnectivity(context.Background(), &apitypes.MCPProxyConfig{
		Mode: apitypes.MCPProxyModeCustom,
		URL:  proxySrv.URL,
	}, "http://example.invalid/health")
	if !res.OK || res.StatusCode != http.StatusOK || proxyHits.Load() != 1 {
		t.Fatalf("expected proxy test OK via mock proxy, got %+v hits=%d", res, proxyHits.Load())
	}

	// Verify RuntimeFingerprint changes when proxy policy changes.
	tpl := apitypes.MCPUpstreamTemplate{
		ID:        "context7",
		Transport: apitypes.MCPTransportStdio,
		Command:   "npx",
	}
	fpDirect := RuntimeFingerprint(tpl, "", ResolveEffectiveProxy(&apitypes.MCPProxyConfig{Mode: apitypes.MCPProxyModeDirect}).Fingerprint())
	fpCustom := RuntimeFingerprint(tpl, "", ResolveEffectiveProxy(&apitypes.MCPProxyConfig{Mode: apitypes.MCPProxyModeCustom, URL: proxySrv.URL}).Fingerprint())
	if fpDirect == fpCustom {
		t.Fatalf("RuntimeFingerprint should change when proxy config changes")
	}

	// Verify custom proxy URL parses cleanly for socks5.
	socks := ResolveEffectiveProxy(&apitypes.MCPProxyConfig{
		Mode: apitypes.MCPProxyModeCustom,
		URL:  "socks5://127.0.0.1:7891",
	})
	fn := BuildHTTPProxyFunc(socks)
	req := &http.Request{URL: &url.URL{Scheme: "https", Host: "mcp.context7.com"}}
	if pu, err := fn(req); err != nil || pu == nil || pu.Scheme != "socks5" {
		t.Fatalf("expected socks5 proxy URL, got pu=%v err=%v", pu, err)
	}
}
