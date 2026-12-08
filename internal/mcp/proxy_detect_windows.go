//go:build windows

package mcp

import "golang.org/x/sys/windows/registry"

func detectOSSystemProxy() detectedSystemProxyRaw {
	k, err := registry.OpenKey(
		registry.CURRENT_USER,
		`Software\Microsoft\Windows\CurrentVersion\Internet Settings`,
		registry.QUERY_VALUE,
	)
	if err != nil {
		return detectedSystemProxyRaw{Source: "none"}
	}
	defer k.Close()

	enabled, _, err := k.GetIntegerValue("ProxyEnable")
	if err != nil || enabled == 0 {
		return detectedSystemProxyRaw{Source: "none"}
	}
	server, _, _ := k.GetStringValue("ProxyServer")
	override, _, _ := k.GetStringValue("ProxyOverride")
	return parseWindowsProxyServer(server, override)
}
