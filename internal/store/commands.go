package store

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// Default command timeouts (seconds).
const (
	CommandQueuedTimeoutSec  = 120
	CommandRunningTimeoutSec = 60
	CommandLeaseSec          = 60
)

func newCommandID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("cmd-%d", time.Now().UnixNano())
	}
	return "cmd-" + hex.EncodeToString(b[:])
}

func validateEnqueue(machineID string, req apitypes.EnqueueCommandRequest) error {
	if strings.TrimSpace(machineID) == "" {
		return fmt.Errorf("machine_id required")
	}
	if !apitypes.ValidCommandType(req.Type) {
		return fmt.Errorf("unsupported command type")
	}
	app := strings.TrimSpace(req.App)
	if app != "" && app != apitypes.CommandAppMonitor {
		return fmt.Errorf("app must be monitor")
	}
	if req.Type == apitypes.CommandTypeUpdateUsageConfig && req.Payload.UsageWSLMode != nil {
		mode := strings.ToLower(strings.TrimSpace(*req.Payload.UsageWSLMode))
		switch mode {
		case "", "both", "native-only", "wsl-only", "wsl-first", "native-first", "auto", "off", "native", "wsl":
		default:
			return fmt.Errorf("usage_wsl_mode must be both|native-only|wsl-only|wsl-first|native-first")
		}
	}
	return nil
}

func truncateResultJSON(raw string) string {
	raw = strings.TrimSpace(raw)
	const maxLen = 65536
	if len(raw) > maxLen {
		return raw[:maxLen]
	}
	return raw
}

func sanitizeResultStatus(status string) (string, error) {
	switch status {
	case apitypes.CommandStatusSucceeded, apitypes.CommandStatusFailed:
		return status, nil
	default:
		return "", fmt.Errorf("status must be succeeded|failed")
	}
}
