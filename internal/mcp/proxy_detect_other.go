//go:build !windows && !darwin && !linux

package mcp

func detectOSSystemProxy() detectedSystemProxyRaw {
	return detectedSystemProxyRaw{Source: "none"}
}
