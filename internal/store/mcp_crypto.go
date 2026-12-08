package store

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"strings"
)

const (
	mcpEncVersionV1 = 1
	mcpEntryPrefix  = "qy_ent_"
)

var (
	mcpHKDFSalt = []byte("agent-status:mcp-secrets:v1")
	mcpHKDFInfo = []byte("aes-256-gcm-master-key")

	mcpKnownSecretPrefixes = []string{
		"github_pat_",
		"qy_ent_",
		"xoxb-",
		"xoxp-",
		"AIza",
		"ghp_",
		"gho_",
		"sk-",
	}
)

// DeriveMCPMasterKey 使用纯标准库实现 RFC 5869 HKDF-SHA256，从输入密钥材料派生 32 字节 AES-256 主密钥。
func DeriveMCPMasterKey(ikm string) ([]byte, error) {
	if strings.TrimSpace(ikm) == "" {
		return nil, ErrMCPSecretKeyNotSet
	}
	// Extract: PRK = HMAC-SHA256(salt, IKM)
	extractMAC := hmac.New(sha256.New, mcpHKDFSalt)
	_, _ = extractMAC.Write([]byte(ikm))
	prk := extractMAC.Sum(nil)

	// Expand (L = 32 <= HashLen): OKM = HMAC-SHA256(PRK, info || 0x01)
	expandMAC := hmac.New(sha256.New, prk)
	_, _ = expandMAC.Write(mcpHKDFInfo)
	_, _ = expandMAC.Write([]byte{0x01})
	okm := expandMAC.Sum(nil)
	return okm, nil
}

// EncryptMCPSecret 使用 AES-256-GCM 加密明文并绑定 AAD，每次写入均生成全新的 12 字节随机 Nonce。
func EncryptMCPSecret(masterKey []byte, aad, plaintext string) (nonceB64, ciphertextB64 string, err error) {
	if len(masterKey) != 32 {
		return "", "", ErrMCPSecretKeyNotSet
	}
	block, err := aes.NewCipher(masterKey)
	if err != nil {
		return "", "", fmt.Errorf("init aes cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", "", fmt.Errorf("init gcm: %w", err)
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", "", fmt.Errorf("generate nonce: %w", err)
	}
	ct := gcm.Seal(nil, nonce, []byte(plaintext), []byte(aad))
	return base64.StdEncoding.EncodeToString(nonce), base64.StdEncoding.EncodeToString(ct), nil
}

// DecryptMCPSecret 使用 AES-256-GCM 校验标签与 AAD 后还原明文。
func DecryptMCPSecret(masterKey []byte, aad, nonceB64, ciphertextB64 string) (string, error) {
	if len(masterKey) != 32 {
		return "", ErrMCPSecretKeyNotSet
	}
	nonce, err := base64.StdEncoding.DecodeString(strings.TrimSpace(nonceB64))
	if err != nil {
		return "", fmt.Errorf("decode nonce: %w", err)
	}
	ct, err := base64.StdEncoding.DecodeString(strings.TrimSpace(ciphertextB64))
	if err != nil {
		return "", fmt.Errorf("decode ciphertext: %w", err)
	}
	block, err := aes.NewCipher(masterKey)
	if err != nil {
		return "", fmt.Errorf("init aes cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", fmt.Errorf("init gcm: %w", err)
	}
	if len(nonce) != gcm.NonceSize() {
		return "", fmt.Errorf("invalid nonce length: %d", len(nonce))
	}
	plain, err := gcm.Open(nil, nonce, ct, []byte(aad))
	if err != nil {
		return "", fmt.Errorf("decrypt secret failed: %w", err)
	}
	return string(plain), nil
}

func mcpSecretAAD(scope, name string) string {
	return "mcp_secret:" + scope + ":" + name
}

func mcpEntryTokenAAD(tokenID string) string {
	return "mcp_entry_token:" + tokenID
}

// MaskSecret 按契约规则生成脱敏提示字符串，绝不暴露中间明文。
func MaskSecret(plain string) string {
	trimmed := strings.TrimSpace(plain)
	runes := []rune(trimmed)
	n := len(runes)
	if n <= 4 {
		return "····"
	}
	if n <= 10 {
		return "···" + string(runes[n-2:])
	}
	for _, prefix := range mcpKnownSecretPrefixes {
		if strings.HasPrefix(trimmed, prefix) {
			return prefix + "···" + string(runes[n-4:])
		}
	}
	return string(runes[:2]) + "···" + string(runes[n-4:])
}

// GenerateMCPEntryToken 生成 128-bit 熵入口令牌（qy_ent_<32-hex>）及其 SHA-256 哈希与脱敏后缀。
func GenerateMCPEntryToken() (rawToken, tokenHash, tokenSuffix string, err error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", "", "", fmt.Errorf("generate entry token: %w", err)
	}
	rawToken = mcpEntryPrefix + hex.EncodeToString(b[:])
	tokenHash = hashMCPEntryToken(rawToken)
	tokenSuffix = "···" + rawToken[len(rawToken)-4:]
	return rawToken, tokenHash, tokenSuffix, nil
}

func hashMCPEntryToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

func newMCPEntryTokenID() (string, error) {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate entry token id: %w", err)
	}
	return "tok_" + hex.EncodeToString(b[:]), nil
}
