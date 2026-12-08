//go:build darwin

package mcp

import (
	"context"
	"os/exec"
	"time"
)

func detectOSSystemProxy() detectedSystemProxyRaw {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "scutil", "--proxy").Output()
	if err != nil {
		return detectedSystemProxyRaw{Source: "none"}
	}
	return parseScutilProxyOutput(string(out))
}
