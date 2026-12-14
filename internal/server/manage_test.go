package server

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSessionHistoryEndpoint(t *testing.T) {
	st := store.NewMemory(50)
	now := time.Now().UTC()
	st.ApplyReport(apitypes.ReportRequest{
		MachineID:   "m1",
		MachineName: "host-a",
		Platform:    "linux",
		ReportedAt:  now,
		Sessions: []apitypes.Session{{
			Agent:       "claude",
			SessionID:   "s1",
			DisplayName: "排查数据库锁竞争",
			Cwd:         "/srv/app",
			State:       apitypes.StateDone,
			UpdatedAt:   now,
		}},
	})
	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m1",
		MachineName: "host-a",
		Platform:    "linux",
		ReportedAt:  now,
		Events: []apitypes.UsageEvent{{
			DedupeKey:    "k1",
			Agent:        "claude",
			Model:        "claude-sonnet-4-5",
			SessionID:    "s1",
			OccurredAt:   now,
			InputTokens:  1200,
			OutputTokens: 300,
			IsTurnStart:  true,
		}},
	})

	srv := &Server{Key: "sec-key", Store: st, Hub: NewHub()}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 鉴权检查
	r0, err := http.Get(ts.URL + "/api/v1/sessions/history")
	if err != nil {
		t.Fatal(err)
	}
	r0.Body.Close()
	if r0.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", r0.StatusCode)
	}

	// 正常分页检索
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/sessions/history?q=%E6%95%B0%E6%8D%AE%E5%BA%93&limit=10&sort=real_usage", nil)
	req.Header.Set("Authorization", "Bearer sec-key")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("status=%d", res.StatusCode)
	}
	var got apitypes.SessionHistoryResponse
	if err := json.NewDecoder(res.Body).Decode(&got); err != nil {
		t.Fatal(err)
	}
	if got.Total != 1 || len(got.Items) != 1 || got.Items[0].SessionID != "s1" || got.Items[0].RealUsage != 1500 {
		t.Fatalf("unexpected history response: %+v", got)
	}

	// 非法参数返回 400
	badReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/sessions/history?limit=-5", nil)
	badReq.Header.Set("Authorization", "Bearer sec-key")
	badRes, err := http.DefaultClient.Do(badReq)
	if err != nil {
		t.Fatal(err)
	}
	badRes.Body.Close()
	if badRes.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on negative limit, got %d", badRes.StatusCode)
	}
}

func TestPairingTokenLifecycleAndInstallScripts(t *testing.T) {
	srv := &Server{
		Key:       "super-secret-master-key",
		Store:     store.NewMemory(50),
		Hub:       NewHub(),
		PublicURL: "https://status.internal.local",
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 1. 生成配对令牌（需鉴权），确认命令行中绝不包含主密钥。
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/pairing-tokens", strings.NewReader(`{"label":"gpu-node","ttl_seconds":600}`))
	req.Header.Set("Authorization", "Bearer super-secret-master-key")
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("create pairing status=%d", res.StatusCode)
	}
	var tokResp apitypes.PairingTokenResponse
	if err := json.NewDecoder(res.Body).Decode(&tokResp); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(tokResp.Token, "pt_") {
		t.Fatalf("unexpected token format: %q", tokResp.Token)
	}
	if strings.Contains(tokResp.LinuxCmd, srv.Key) || strings.Contains(tokResp.WindowsCmd, srv.Key) {
		t.Fatalf("pairing commands must never expose master key!")
	}
	if !strings.Contains(tokResp.LinuxCmd, "--pair-token") || !strings.Contains(tokResp.WindowsCmd, "-PairToken") {
		t.Fatalf("missing pair token flags in commands: linux=%q win=%q", tokResp.LinuxCmd, tokResp.WindowsCmd)
	}

	// 2. 用配对令牌免主密钥换取密钥（成功一次）。
	exBody, _ := json.Marshal(apitypes.ExchangePairingTokenRequest{
		Token:       tokResp.Token,
		MachineID:   "gpu-01",
		MachineName: "gpu-01",
		Platform:    "linux",
	})
	exRes, err := http.Post(ts.URL+"/api/v1/pairing/exchange", "application/json", bytes.NewReader(exBody))
	if err != nil {
		t.Fatal(err)
	}
	defer exRes.Body.Close()
	if exRes.StatusCode != http.StatusOK {
		t.Fatalf("exchange status=%d", exRes.StatusCode)
	}
	var exGot apitypes.ExchangePairingTokenResponse
	if err := json.NewDecoder(exRes.Body).Decode(&exGot); err != nil {
		t.Fatal(err)
	}
	if exGot.Key != srv.Key {
		t.Fatalf("exchanged key=%q want %q", exGot.Key, srv.Key)
	}

	// 3. 同一令牌二次兑换必须被拒绝（401）。
	exRes2, err := http.Post(ts.URL+"/api/v1/pairing/exchange", "application/json", bytes.NewReader(exBody))
	if err != nil {
		t.Fatal(err)
	}
	exRes2.Body.Close()
	if exRes2.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on reused pairing token, got %d", exRes2.StatusCode)
	}

	// 4. 服务端直出嵌入式安装脚本（无外网环境可用）。
	for _, ep := range []struct {
		path    string
		substrs []string
	}{
		{"/api/v1/install.sh", []string{"--pair-token", "Restart=always", "AGENT_STATUS_SUPERVISED=1"}},
		{"/api/v1/install.ps1", []string{"-PairToken", "agent-status.cmd", "AGENT_STATUS_PID_FILE"}},
	} {
		r, err := http.Get(ts.URL + ep.path)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(r.Body)
		r.Body.Close()
		if r.StatusCode != http.StatusOK {
			t.Fatalf("%s status=%d", ep.path, r.StatusCode)
		}
		for _, sub := range ep.substrs {
			if !strings.Contains(string(b), sub) {
				t.Fatalf("%s missing %q", ep.path, sub)
			}
		}
		if ep.path == "/api/v1/install.ps1" {
			bom := []byte{0xEF, 0xBB, 0xBF}
			if !bytes.HasPrefix(b, bom) {
				t.Fatalf("%s missing UTF-8 BOM required by Windows PowerShell 5.1", ep.path)
			}
			if bytes.HasPrefix(b[len(bom):], bom) {
				t.Fatalf("%s has duplicate UTF-8 BOM", ep.path)
			}
		}
	}
}

func TestReleaseProxyLocalDirAndChecksum(t *testing.T) {
	srcDir := t.TempDir()
	cacheDir := t.TempDir()

	binPayload := []byte("#!/bin/sh\necho monitor-v0.9.9\n")
	sumBytes := sha256.Sum256(binPayload)
	sumHex := hex.EncodeToString(sumBytes[:])

	if err := os.WriteFile(filepath.Join(srcDir, "latest.json"), []byte(`{"tag":"v0.9.9","notes":"## v0.9.9\n- 测试说明"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(srcDir, "agent-status-monitor-linux-amd64"), binPayload, 0o755); err != nil {
		t.Fatal(err)
	}
	apkPayload := []byte("PK-fake-apk-bytes")
	apkSumArr := sha256.Sum256(apkPayload)
	apkSumHex := hex.EncodeToString(apkSumArr[:])
	if err := os.WriteFile(filepath.Join(srcDir, "qingya-android-release.apk"), apkPayload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(srcDir, "sha256sums.txt"), []byte(sumHex+"  agent-status-monitor-linux-amd64\n"+apkSumHex+"  qingya-android-release.apk\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	srv := &Server{
		Key:             "rel-key",
		Store:           store.NewMemory(50),
		Hub:             NewHub(),
		ReleaseBaseURL:  srcDir,
		ReleaseCacheDir: cacheDir,
	}
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 1. /api/v1/releases/latest
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/releases/latest", nil)
	req.Header.Set("Authorization", "Bearer rel-key")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("latest status=%d", res.StatusCode)
	}
	var info apitypes.ReleaseInfoResponse
	if err := json.NewDecoder(res.Body).Decode(&info); err != nil {
		t.Fatal(err)
	}
	if info.Tag != "v0.9.9" || len(info.Assets) != 1 || info.Assets[0].SHA256 != sumHex {
		t.Fatalf("unexpected release info: %+v", info)
	}
	if info.Notes == "" || len(info.AppAssets) != 1 || info.AppAssets[0].OS != "android" || info.AppAssets[0].SHA256 != apkSumHex {
		t.Fatalf("unexpected app assets/notes: %+v", info)
	}

	// 1.5 客户端 APK 本地镜像下载验证
	apkReq, _ := http.NewRequest(http.MethodGet, ts.URL+info.AppAssets[0].ProxyPath, nil)
	apkReq.Header.Set("Authorization", "Bearer rel-key")
	apkRes, err := http.DefaultClient.Do(apkReq)
	if err != nil {
		t.Fatal(err)
	}
	apkGot, _ := io.ReadAll(apkRes.Body)
	apkRes.Body.Close()
	if apkRes.StatusCode != http.StatusOK || !bytes.Equal(apkGot, apkPayload) || apkRes.Header.Get("X-Content-SHA256") != apkSumHex {
		t.Fatalf("apk download failed: status=%d sha=%q", apkRes.StatusCode, apkRes.Header.Get("X-Content-SHA256"))
	}

	// 2. /api/v1/releases/download 校验哈希与缓存落盘
	dlReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/releases/download?version=latest&os=linux&arch=amd64", nil)
	dlReq.Header.Set("Authorization", "Bearer rel-key")
	dlRes, err := http.DefaultClient.Do(dlReq)
	if err != nil {
		t.Fatal(err)
	}
	gotBody, _ := io.ReadAll(dlRes.Body)
	dlRes.Body.Close()
	if dlRes.StatusCode != http.StatusOK {
		t.Fatalf("download status=%d", dlRes.StatusCode)
	}
	if !bytes.Equal(gotBody, binPayload) {
		t.Fatalf("downloaded body mismatch")
	}
	if dlRes.Header.Get("X-Content-SHA256") != sumHex || dlRes.Header.Get("X-Release-Version") != "v0.9.9" {
		t.Fatalf("headers sha=%q ver=%q", dlRes.Header.Get("X-Content-SHA256"), dlRes.Header.Get("X-Release-Version"))
	}

	// 3. 删除源目录资产后仍能命中磁盘缓存
	_ = os.Remove(filepath.Join(srcDir, "agent-status-monitor-linux-amd64"))
	dlReq2, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/releases/download?version=v0.9.9&os=linux&arch=amd64", nil)
	dlReq2.Header.Set("Authorization", "Bearer rel-key")
	dlRes2, err := http.DefaultClient.Do(dlReq2)
	if err != nil {
		t.Fatal(err)
	}
	gotBody2, _ := io.ReadAll(dlRes2.Body)
	dlRes2.Body.Close()
	if dlRes2.StatusCode != http.StatusOK || !bytes.Equal(gotBody2, binPayload) {
		t.Fatalf("cached download failed: status=%d", dlRes2.StatusCode)
	}

	// 4. 非法路径/平台参数拒绝（400）
	for _, bad := range []string{
		"/api/v1/releases/download?version=../etc/passwd&os=linux&arch=amd64",
		"/api/v1/releases/download?version=v0.9.9&os=darwin&arch=amd64",
		"/api/v1/releases/download?version=v0.9.9&os=linux&arch=mips",
	} {
		r, _ := http.NewRequest(http.MethodGet, ts.URL+bad, nil)
		r.Header.Set("Authorization", "Bearer rel-key")
		resp, err := http.DefaultClient.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("expected 400 for %s, got %d", bad, resp.StatusCode)
		}
	}
}

func TestReleaseProxyGitHubModeDirectRedirectAndDigest(t *testing.T) {
	wantBin := []byte("MOCK-GH-MONITOR-BINARY-v1.2.3\n")
	sumArr := sha256.Sum256(wantBin)
	wantSHA := hex.EncodeToString(sumArr[:])
	wantAssetURL := "https://github.com/ynlea/agent-status/releases/download/v1.2.3/agent-status-monitor-linux-amd64"

	fakeGHAPI := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/repos/ynlea/agent-status/releases/latest" {
			t.Errorf("unexpected github api path: %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"tag_name":     "v1.2.3",
			"body":         "## v1.2.3",
			"published_at": time.Now().UTC(),
			"assets": []map[string]any{
				{
					"name":                 "agent-status-monitor-linux-amd64",
					"size":                 len(wantBin),
					"digest":               "sha256:" + wantSHA,
					"browser_download_url": wantAssetURL,
				},
				{
					"name":                 "sha256sums.txt",
					"size":                 128,
					"browser_download_url": "http://127.0.0.1:1/should-not-be-fetched",
				},
			},
		})
	}))
	defer fakeGHAPI.Close()

	srv := &Server{
		Key:             "rel-gh-key",
		Store:           store.NewMemory(20),
		Hub:             NewHub(),
		ReleaseCacheDir: t.TempDir(),
	}
	srv.getReleaseProxy().githubAPIBase = fakeGHAPI.URL
	ts := httptest.NewServer(srv.Routes())
	defer ts.Close()

	// 1. /api/v1/releases/latest 应直接解析 GitHub API 的 digest 字段并输出 download_url，无需再拉取 sha256sums.txt。
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/releases/latest", nil)
	req.Header.Set("Authorization", "Bearer rel-gh-key")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var info apitypes.ReleaseInfoResponse
	if err := json.NewDecoder(res.Body).Decode(&info); err != nil {
		res.Body.Close()
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK || info.Tag != "v1.2.3" || len(info.Assets) != 1 {
		t.Fatalf("unexpected latest response: status=%d info=%+v", res.StatusCode, info)
	}
	if info.Assets[0].SHA256 != wantSHA || info.Assets[0].DownloadURL != wantAssetURL {
		t.Fatalf("expected sha=%s url=%s, got %+v", wantSHA, wantAssetURL, info.Assets[0])
	}

	// 2. GitHub 模式下 /api/v1/releases/download 必须直接返回 302 跳转至 GitHub 直链，不经服务端下载文件。
	noFollow := &http.Client{
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	for _, query := range []string{
		"/api/v1/releases/download?version=v1.2.3&os=linux&arch=amd64",
		"/api/v1/releases/download?version=latest&os=linux&arch=amd64",
	} {
		dlReq, _ := http.NewRequest(http.MethodGet, ts.URL+query, nil)
		dlReq.Header.Set("Authorization", "Bearer rel-gh-key")
		dlRes, err := noFollow.Do(dlReq)
		if err != nil {
			t.Fatal(err)
		}
		dlRes.Body.Close()
		if dlRes.StatusCode != http.StatusFound {
			t.Fatalf("%s expected 302 Found, got %d", query, dlRes.StatusCode)
		}
		if loc := dlRes.Header.Get("Location"); loc != wantAssetURL {
			t.Fatalf("%s expected Location=%q, got %q", query, wantAssetURL, loc)
		}
		if ver := dlRes.Header.Get("X-Release-Version"); ver != "v1.2.3" {
			t.Fatalf("%s expected X-Release-Version=v1.2.3, got %q", query, ver)
		}
		if sha := dlRes.Header.Get("X-Content-SHA256"); sha != wantSHA {
			t.Fatalf("%s expected X-Content-SHA256=%q, got %q", query, wantSHA, sha)
		}
	}
}
