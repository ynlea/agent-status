//go:build linux

package mcp

import (
	"context"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

func detectOSSystemProxy() detectedSystemProxyRaw {
	if gnome := detectGNOMEProxy(); gnome.Detected {
		return gnome
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		if b, err := os.ReadFile(filepath.Join(home, ".config", "kioslaverc")); err == nil {
			if kde := parseKDEKioslaverc(string(b)); kde.Detected {
				return kde
			}
		}
	}
	return detectedSystemProxyRaw{Source: "none"}
}

func detectGNOMEProxy() detectedSystemProxyRaw {
	if _, err := exec.LookPath("gsettings"); err != nil {
		return detectedSystemProxyRaw{Source: "none"}
	}
	readKey := func(schema, key string) string {
		ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
		defer cancel()
		out, err := exec.CommandContext(ctx, "gsettings", "get", schema, key).Output()
		if err != nil {
			return ""
		}
		return strings.Trim(strings.TrimSpace(string(out)), "'\"")
	}
	if !strings.EqualFold(readKey("org.gnome.system.proxy", "mode"), "manual") {
		return detectedSystemProxyRaw{Source: "none"}
	}
	buildAddr := func(sub, scheme string) string {
		host := readKey("org.gnome.system.proxy."+sub, "host")
		port := readKey("org.gnome.system.proxy."+sub, "port")
		if host == "" || port == "" || port == "0" {
			return ""
		}
		return normalizeProxyAddress(net.JoinHostPort(host, port), scheme)
	}
	rawIgnore := readKey("org.gnome.system.proxy", "ignore-hosts")
	rawIgnore = strings.Trim(rawIgnore, "[]")
	rawIgnore = strings.ReplaceAll(rawIgnore, "'", "")
	res := detectedSystemProxyRaw{
		Source:   "gnome_gsettings",
		HTTPURL:  buildAddr("http", "http"),
		HTTPSURL: buildAddr("https", "http"),
		SOCKSURL: buildAddr("socks", "socks5"),
		NoProxy:  mergeNoProxyLists(rawIgnore),
	}
	res.Detected = res.primaryURL() != ""
	if !res.Detected {
		res.Source = "none"
	}
	return res
}
