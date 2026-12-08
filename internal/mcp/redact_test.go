package mcp

import (
	"encoding/json"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestSensitivePayloadKeyRulesAndExemptions(t *testing.T) {
	mustRedact := []string{
		"apiKey", "api_key", "API-KEY", "password", "userPasswd", "clientSecret",
		"Authorization", "Cookie", "credential_id", "privateKey", "access_token",
		"refreshToken", "user_pwd", "github_pat", "session_jwt",
	}
	for _, k := range mustRedact {
		if !IsSensitivePayloadKey(k) {
			t.Errorf("expected key %q to be sensitive", k)
		}
	}

	mustPreserve := []string{
		"tokens", "progress_token", "progressToken", "estimated_tokens",
		"input_tokens", "token_count", "tokenCount", "token_limit", "tokens_used",
		"query", "path", "project_id",
	}
	for _, k := range mustPreserve {
		if IsSensitivePayloadKey(k) {
			t.Errorf("expected non-secret metric/progress key %q NOT to be redacted", k)
		}
	}
}

func TestRedactURLArgsAndErrorText(t *testing.T) {
	// URL userinfo + query + JDBC DSN
	gotURL := RedactURL("jdbc:postgresql://admin:superpass@db.local:5432/app;password=topsecret?ssl=true&api_key=abc123", MaskDisplay, false, true)
	if strings.Contains(gotURL, "superpass") || strings.Contains(gotURL, "topsecret") || strings.Contains(gotURL, "abc123") {
		t.Fatalf("URL secret leaked: %s", gotURL)
	}
	if !strings.Contains(gotURL, "ssl=true") {
		t.Fatalf("non-secret query param unexpectedly redacted in display mode: %s", gotURL)
	}

	// preserveTemplate=true 保留占位符
	tplURL := RedactURL("https://user:${secret:DB_PASS}@example.com?token=${secret:API_TOK}", MaskDisplay, false, true)
	if !strings.Contains(tplURL, "${secret:DB_PASS}") || !strings.Contains(tplURL, "${secret:API_TOK}") {
		t.Fatalf("template placeholder should be preserved in display mode: %s", tplURL)
	}

	// CLI 参数脱敏
	args := RedactArgs([]string{"-p", "my-pass", "--api-token=sk-1234567890abcdef", "https://u:pw@host/x?key=secret123"}, MaskRedacted, false)
	joined := strings.Join(args, " ")
	for _, leak := range []string{"my-pass", "sk-1234567890abcdef", "pw", "secret123"} {
		if strings.Contains(joined, leak) {
			t.Fatalf("arg secret %q leaked in %q", leak, joined)
		}
	}

	// 三阶段错误文本脱敏 + 已知动态密钥
	red := NewRedactor([]string{"custom-known-secret-value-999"})
	rawErr := `request failed to https://u:pass123@api.test/v1?foo=bar&token=t1 Authorization: Bearer qy_ent_0123456789abcdef Cookie: sid=abc; theme=dark key=ghp_1234567890abcdef extra=custom-known-secret-value-999`
	out := red.RedactErrorText(rawErr)
	for _, leak := range []string{"pass123", "bar", "t1", "qy_ent_0123456789abcdef", "sid=abc", "theme=dark", "ghp_1234567890abcdef", "custom-known-secret-value-999"} {
		if strings.Contains(out, leak) {
			t.Fatalf("secret %q leaked in RedactErrorText: %s", leak, out)
		}
	}
	if !strings.Contains(out, "Bearer <REDACTED>") {
		t.Fatalf("expected Bearer prefix preserved: %s", out)
	}
}

func TestPreparePayloadForStorageAndTruncationLimits(t *testing.T) {
	payload := map[string]any{
		"apiKey":         "secret-12345",
		"progress_token": "prog-42",
		"token_count":    128,
		"message":        "leaked token sk-abcdef1234567890 in text",
		"nested": map[string]any{
			"password": "hidden",
			"safe":     "ok",
		},
	}
	redJSON, origBytes, truncated := PreparePayloadForStorage(payload, []string{"dyn-secret-xyz987"})
	if truncated || origBytes == 0 {
		t.Fatalf("unexpected truncation=%v origBytes=%d", truncated, origBytes)
	}
	var parsed map[string]any
	if err := json.Unmarshal([]byte(redJSON), &parsed); err != nil {
		t.Fatalf("invalid json: %v", err)
	}
	if parsed["apiKey"] != MaskPayload {
		t.Fatalf("apiKey = %v, want %s", parsed["apiKey"], MaskPayload)
	}
	if parsed["progress_token"] != "prog-42" {
		t.Fatalf("progress_token should be preserved, got %v", parsed["progress_token"])
	}
	if strings.Contains(redJSON, "sk-abcdef1234567890") || strings.Contains(redJSON, "hidden") {
		t.Fatalf("secret leaked in stored payload: %s", redJSON)
	}

	// 超大字符串载荷测试（> 64 KiB 预截断窗口与 32 KiB 最终上限）
	huge := map[string]any{
		"blob": strings.Repeat("中", 30000), // 90 KB UTF-8
	}
	cutJSON, hugeOrig, hugeTrunc := PreparePayloadForStorage(huge, nil)
	if !hugeTrunc {
		t.Fatal("expected huge payload to be marked truncated")
	}
	if len(cutJSON) > MaxCallPayloadBytes {
		t.Fatalf("cutJSON len=%d exceeds MaxCallPayloadBytes=%d", len(cutJSON), MaxCallPayloadBytes)
	}
	if !utf8.ValidString(cutJSON) {
		t.Fatal("cutJSON is not valid UTF-8")
	}
	if hugeOrig < 90000 {
		t.Fatalf("expected originalBytes >= 90000, got %d", hugeOrig)
	}

	// 1 KiB 错误截断
	err1k := TruncateError1KB(strings.Repeat("错", 600), nil)
	if len(err1k) > MaxErrorBytes || !utf8.ValidString(err1k) {
		t.Fatalf("TruncateError1KB invalid: len=%d valid=%v", len(err1k), utf8.ValidString(err1k))
	}
}
