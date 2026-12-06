package server

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
	"github.com/ynlea/agent-status/scripts"
)

var utf8BOM = []byte{0xEF, 0xBB, 0xBF}

func (s *Server) resolvePublicBaseURL(r *http.Request) string {
	if u := strings.TrimRight(strings.TrimSpace(s.PublicURL), "/"); u != "" {
		return u
	}
	scheme := "http"
	if proto := strings.TrimSpace(r.Header.Get("X-Forwarded-Proto")); proto != "" {
		if i := strings.IndexByte(proto, ','); i >= 0 {
			proto = proto[:i]
		}
		if p := strings.ToLower(strings.TrimSpace(proto)); p == "http" || p == "https" {
			scheme = p
		}
	} else if r.TLS != nil {
		scheme = "https"
	}
	host := strings.TrimSpace(r.Header.Get("X-Forwarded-Host"))
	if host != "" {
		if i := strings.IndexByte(host, ','); i >= 0 {
			host = strings.TrimSpace(host[:i])
		}
	}
	if host == "" {
		host = strings.TrimSpace(r.Host)
	}
	if host == "" {
		host = "127.0.0.1:8080"
	}
	return scheme + "://" + strings.TrimRight(host, "/")
}

func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\"'\"'") + "'"
}

func psSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "''") + "'"
}

func buildPairingCommands(baseURL, token string) (linuxCmd, windowsCmd string) {
	baseURL = strings.TrimRight(strings.TrimSpace(baseURL), "/")
	installSH := baseURL + "/api/v1/install.sh"
	linuxCmd = fmt.Sprintf(
		"curl -fsSL %s | bash -s -- --server %s --pair-token %s --from-server",
		shellSingleQuote(installSH),
		shellSingleQuote(baseURL),
		shellSingleQuote(token),
	)
	windowsCmd = fmt.Sprintf(
		"$s=%s; irm \"$s/api/v1/install.ps1\" -OutFile \"$env:TEMP\\as-install.ps1\"; & \"$env:TEMP\\as-install.ps1\" -Server $s -PairToken %s -FromServer",
		psSingleQuote(baseURL),
		psSingleQuote(token),
	)
	return linuxCmd, windowsCmd
}

func (s *Server) handleCreatePairingToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.CreatePairingTokenRequest
	if r.Body != nil {
		// 空请求体也允许，默认生成 10 分钟配对码。
		_ = json.NewDecoder(r.Body).Decode(&req)
	}
	ttl := 10 * time.Minute
	if req.TTLSeconds > 0 {
		ttl = time.Duration(req.TTLSeconds) * time.Second
	}
	rawToken, expiresAt, err := s.Store.CreatePairingToken(ttl, req.Label)
	if err != nil {
		s.log().Error("生成配对令牌失败", "错误", err)
		writeErr(w, http.StatusInternalServerError, "pairing_error", "failed to create pairing token")
		return
	}
	baseURL := s.resolvePublicBaseURL(r)
	linuxCmd, windowsCmd := buildPairingCommands(baseURL, rawToken)
	actualTTL := int(time.Until(expiresAt).Round(time.Second).Seconds())
	if actualTTL < 1 {
		actualTTL = int(ttl.Seconds())
	}
	s.log().Info("已签发一次性配对令牌", "标签", strings.TrimSpace(req.Label), "过期时间", expiresAt.Format(time.RFC3339))
	writeJSON(w, http.StatusOK, apitypes.PairingTokenResponse{
		Token:      rawToken,
		Label:      strings.TrimSpace(req.Label),
		ExpiresAt:  expiresAt,
		TTLSeconds: actualTTL,
		ServerURL:  baseURL,
		LinuxCmd:   linuxCmd,
		WindowsCmd: windowsCmd,
	})
}

func (s *Server) handleExchangePairingToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	var req apitypes.ExchangePairingTokenRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	token := strings.TrimSpace(req.Token)
	if token == "" {
		writeErr(w, http.StatusBadRequest, "invalid_request", "token required")
		return
	}
	ok, err := s.Store.ConsumePairingToken(token, req.MachineID)
	if err != nil {
		s.log().Error("核销配对令牌失败", "错误", err)
		writeErr(w, http.StatusInternalServerError, "pairing_error", "failed to exchange pairing token")
		return
	}
	if !ok {
		s.log().Warn("配对令牌无效或已过期/已使用", "设备标识", req.MachineID)
		writeErr(w, http.StatusUnauthorized, "invalid_pairing_token", "pairing token is invalid, expired, or already used")
		return
	}
	baseURL := s.resolvePublicBaseURL(r)
	s.log().Info("设备已完成配对换取密钥",
		"设备标识", req.MachineID,
		"设备名称", req.MachineName,
		"平台", req.Platform,
	)
	writeJSON(w, http.StatusOK, apitypes.ExchangePairingTokenResponse{
		ServerURL:   baseURL,
		Key:         s.Key,
		MachineID:   strings.TrimSpace(req.MachineID),
		MachineName: strings.TrimSpace(req.MachineName),
	})
}

func (s *Server) handleInstallSH(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	w.Header().Set("Content-Type", "text/x-shellscript; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodGet {
		_, _ = w.Write(scripts.InstallSH)
	}
}

func (s *Server) handleInstallPS1(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodGet {
		// Windows PowerShell 5.1 解析本地 .ps1 文件时，缺少 UTF-8 BOM 会按系统默认编码（如 GBK）解析并报错。
		if !bytes.HasPrefix(scripts.InstallPS1, utf8BOM) {
			_, _ = w.Write(utf8BOM)
		}
		_, _ = w.Write(scripts.InstallPS1)
	}
}
