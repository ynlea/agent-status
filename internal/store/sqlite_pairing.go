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
	label = strings.TrimSpace(label)
	if len(label) > 120 {
		label = label[:120]
	}

	// 顺手清理早已过期或已使用的旧令牌，保持表轻量。
	_, _ = s.db.Exec(`DELETE FROM pairing_tokens WHERE expires_at < ? OR (used_at != '' AND used_at < ?)`,
		now.Format(time.RFC3339Nano), now.Add(-24*time.Hour).Format(time.RFC3339Nano))

	_, err = s.db.Exec(`
INSERT INTO pairing_tokens(token_hash, label, created_at, expires_at, used_at, used_machine_id)
VALUES(?, ?, ?, ?, '', '')`,
		hash, label, now.Format(time.RFC3339Nano), exp.Format(time.RFC3339Nano))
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
	res, err := s.db.Exec(`
UPDATE pairing_tokens
SET used_at = ?, used_machine_id = ?
WHERE token_hash = ? AND used_at = '' AND expires_at > ?`,
		now.Format(time.RFC3339Nano),
		strings.TrimSpace(machineID),
		hash,
		now.Format(time.RFC3339Nano),
	)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}
