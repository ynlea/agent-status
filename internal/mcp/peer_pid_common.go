package mcp

import (
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	peerPIDCacheTTL     = 5 * time.Second
	peerPIDCacheMaxSize = 64
	maxAncestorDepth    = 12
)

type peerPIDInfo struct {
	PID       int
	Ancestors []int
	ExpiresAt time.Time
}

// peerPIDCache 为同回环 TCP 连接缓存反查得到的客户端 PID 与父进程链，避免 keep-alive 高频调用重复扫描系统表。
type peerPIDCache struct {
	mu      sync.Mutex
	entries map[string]peerPIDInfo
	resolve func(remoteAddr, localAddr string) (int, []int)
}

func newPeerPIDCache(resolve func(remoteAddr, localAddr string) (int, []int)) *peerPIDCache {
	if resolve == nil {
		resolve = resolveLoopbackPeerPIDAndAncestors
	}
	return &peerPIDCache{
		entries: make(map[string]peerPIDInfo, 16),
		resolve: resolve,
	}
}

func (c *peerPIDCache) Lookup(remoteAddr, localAddr string) (int, []int) {
	if c == nil {
		return 0, nil
	}
	rAddr := strings.TrimSpace(remoteAddr)
	lAddr := strings.TrimSpace(localAddr)
	if rAddr == "" {
		return 0, nil
	}
	key := rAddr + "|" + lAddr
	now := time.Now()

	c.mu.Lock()
	if ent, ok := c.entries[key]; ok && now.Before(ent.ExpiresAt) {
		anc := append([]int(nil), ent.Ancestors...)
		c.mu.Unlock()
		return ent.PID, anc
	}
	c.mu.Unlock()

	pid, ancestors := c.resolve(rAddr, lAddr)

	c.mu.Lock()
	if len(c.entries) >= peerPIDCacheMaxSize {
		for k, v := range c.entries {
			if !now.Before(v.ExpiresAt) {
				delete(c.entries, k)
			}
		}
		if len(c.entries) >= peerPIDCacheMaxSize {
			clear(c.entries)
		}
	}
	c.entries[key] = peerPIDInfo{
		PID:       pid,
		Ancestors: append([]int(nil), ancestors...),
		ExpiresAt: now.Add(peerPIDCacheTTL),
	}
	c.mu.Unlock()
	return pid, ancestors
}

func resolveLoopbackPeerPIDAndAncestors(remoteAddr, localAddr string) (int, []int) {
	pid := resolveLoopbackPeerPID(remoteAddr, localAddr)
	if pid <= 1 {
		return 0, nil
	}
	return pid, readProcessAncestors(pid, maxAncestorDepth)
}

func parseLoopbackAddrPort(addr string) (netip.Addr, uint16, bool) {
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return netip.Addr{}, 0, false
	}
	port64, err := strconv.ParseUint(portStr, 10, 16)
	if err != nil || port64 == 0 {
		return netip.Addr{}, 0, false
	}
	ip, err := netip.ParseAddr(strings.Trim(host, "[]"))
	if err != nil || !ip.IsLoopback() {
		return netip.Addr{}, 0, false
	}
	return ip.Unmap(), uint16(port64), true
}

func parseOptionalPort(addr string) uint16 {
	_, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return 0
	}
	port64, err := strconv.ParseUint(portStr, 10, 16)
	if err != nil {
		return 0
	}
	return uint16(port64)
}
