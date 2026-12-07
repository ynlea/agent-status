package store

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"strings"
	"time"
)

const (
	defaultPairingTTL = 10 * time.Minute
	minPairingTTL     = 60 * time.Second
	maxPairingTTL     = 60 * time.Minute
)

func clampPairingTTL(ttl time.Duration) time.Duration {
	if ttl <= 0 {
		return defaultPairingTTL
	}
	if ttl < minPairingTTL {
		return minPairingTTL
	}
	if ttl > maxPairingTTL {
		return maxPairingTTL
	}
	return ttl
}

func generatePairingToken() (string, error) {
	var b [24]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate pairing token: %w", err)
	}
	return "pt_" + base64.RawURLEncoding.EncodeToString(b[:]), nil
}

func hashPairingToken(raw string) string {
	sum := sha256.Sum256([]byte(strings.TrimSpace(raw)))
	return hex.EncodeToString(sum[:])
}

func (s *SQLiteStore) CreatePairingToken(ttl time.Duration, label string) (string, time.Time, error) {
	ttl = clampPairingTTL(ttl)
	raw, err := generatePairingToken()
	if err != nil {
		return "", time.Time{}, err
	}
	now := time.Now().UTC()
	exp := now.Add(ttl)
	hash := hashPairingToken(raw)
	label = truncateUTF8Bytes(strings.TrimSpace(label), 120)

	// 顺手清理早已过期或已使用的旧令牌，保持表轻量。
	nowStr := formatSQLiteTime(now)
	oldCut := formatSQLiteTime(now.Add(-24 * time.Hour))
	_, _ = s.db.Exec(`DELETE FROM pairing_tokens WHERE `+sqliteNormTSExpr("expires_at")+` < ? OR (used_at != '' AND `+sqliteNormTSExpr("used_at")+` < ?)`,
		nowStr, oldCut)

	_, err = s.db.Exec(`
INSERT INTO pairing_tokens(token_hash, label, created_at, expires_at, used_at, used_machine_id)
VALUES(?, ?, ?, ?, '', '')`,
		hash, label, nowStr, formatSQLiteTime(exp))
	if err != nil {
		return "", time.Time{}, err
	}
	return raw, exp, nil
}

func (s *SQLiteStore) ConsumePairingToken(rawToken, machineID string) (bool, error) {
	rawToken = strings.TrimSpace(rawToken)
	if rawToken == "" {
		return false, nil
	}
	now := time.Now().UTC()
	hash := hashPairingToken(rawToken)
	nowStr := formatSQLiteTime(now)
	res, err := s.db.Exec(`
UPDATE pairing_tokens
SET used_at = ?, used_machine_id = ?
WHERE token_hash = ? AND used_at = '' AND `+sqliteNormTSExpr("expires_at")+` > ?`,
		nowStr,
		strings.TrimSpace(machineID),
		hash,
		nowStr,
	)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}
