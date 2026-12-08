//go:build linux

package mcp

import (
	"bufio"
	"encoding/hex"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// resolveLoopbackPeerPID 在 Linux 上免提权读取 /proc/net/tcp{,6} 与当前用户的 /proc/<pid>/fd，
// 反查建立指定回环 TCP 连接的客户端进程 PID。
func resolveLoopbackPeerPID(remoteAddr, localAddr string) int {
	clientIP, clientPort, ok := parseLoopbackAddrPort(remoteAddr)
	if !ok {
		return 0
	}
	gatewayPort := parseOptionalPort(localAddr)

	var inode string
	if clientIP.Is4() {
		inode = findLinuxLoopbackSocketInode("/proc/net/tcp", clientPort, gatewayPort)
		if inode == "" {
			// 双栈监听时 IPv4 客户端连接可能以 ::ffff:127.0.0.1 形式记录在 /proc/net/tcp6
			inode = findLinuxLoopbackSocketInode("/proc/net/tcp6", clientPort, gatewayPort)
		}
	} else {
		inode = findLinuxLoopbackSocketInode("/proc/net/tcp6", clientPort, gatewayPort)
	}
	if inode == "" || inode == "0" {
		return 0
	}
	return findLinuxPIDBySocketInode(inode, os.Getpid())
}

func findLinuxLoopbackSocketInode(procNetPath string, clientPort, gatewayPort uint16) string {
	f, err := os.Open(procNetPath)
	if err != nil {
		return ""
	}
	defer f.Close()
	return parseProcNetTCPForInode(bufio.NewScanner(f), clientPort, gatewayPort)
}

func parseProcNetTCPForInode(scanner *bufio.Scanner, clientPort, gatewayPort uint16) string {
	firstLine := true
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if firstLine {
			firstLine = false
			continue
		}
		fields := strings.Fields(line)
		// sl local_address rem_address st tx_queue:rx_queue tr:tm->when retrnsmt uid timeout inode
		if len(fields) < 10 {
			continue
		}
		if fields[3] != "01" { // 仅匹配 ESTABLISHED
			continue
		}
		locIP, locPort, ok1 := parseProcNetHexAddr(fields[1])
		remIP, remPort, ok2 := parseProcNetHexAddr(fields[2])
		if !ok1 || !ok2 {
			continue
		}
		if !locIP.IsLoopback() || !remIP.IsLoopback() {
			continue
		}
		if locPort != clientPort {
			continue
		}
		if gatewayPort != 0 && remPort != gatewayPort {
			continue
		}
		inode := strings.TrimSpace(fields[9])
		if inode != "" && inode != "0" {
			return inode
		}
	}
	return ""
}

func parseProcNetHexAddr(token string) (netip.Addr, uint16, bool) {
	colon := strings.IndexByte(token, ':')
	if colon <= 0 || colon+1 >= len(token) {
		return netip.Addr{}, 0, false
	}
	ipHex := token[:colon]
	portHex := token[colon+1:]
	port64, err := strconv.ParseUint(portHex, 16, 16)
	if err != nil {
		return netip.Addr{}, 0, false
	}
	raw, err := hex.DecodeString(ipHex)
	if err != nil {
		return netip.Addr{}, 0, false
	}
	switch len(raw) {
	case 4:
		// 小端机器上 /proc/net/tcp 按 32 位主机字节序输出（127.0.0.1 -> 0100007F）
		le := netip.AddrFrom4([4]byte{raw[3], raw[2], raw[1], raw[0]})
		if le.IsLoopback() {
			return le, uint16(port64), true
		}
		be := netip.AddrFrom4([4]byte{raw[0], raw[1], raw[2], raw[3]})
		return be, uint16(port64), true
	case 16:
		// /proc/net/tcp6 按 4 个 32 位主机字节序字输出
		var b [16]byte
		for word := 0; word < 4; word++ {
			off := word * 4
			b[off+0] = raw[off+3]
			b[off+1] = raw[off+2]
			b[off+2] = raw[off+1]
			b[off+3] = raw[off+0]
		}
		ip := netip.AddrFrom16(b).Unmap()
		if ip.IsLoopback() {
			return ip, uint16(port64), true
		}
		var bBE [16]byte
		copy(bBE[:], raw)
		return netip.AddrFrom16(bBE).Unmap(), uint16(port64), true
	default:
		return netip.Addr{}, 0, false
	}
}

func findLinuxPIDBySocketInode(inode string, selfPID int) int {
	target := fmt.Sprintf("socket:[%s]", inode)
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return 0
	}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		pid, err := strconv.Atoi(ent.Name())
		if err != nil || pid <= 1 || pid == selfPID {
			continue
		}
		fdDir := filepath.Join("/proc", ent.Name(), "fd")
		fds, err := os.ReadDir(fdDir)
		if err != nil {
			continue
		}
		for _, fd := range fds {
			link, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
			if err == nil && link == target {
				return pid
			}
		}
	}
	return 0
}

func readProcessAncestors(pid int, maxDepth int) []int {
	if pid <= 1 || maxDepth <= 0 {
		return nil
	}
	out := make([]int, 0, maxDepth)
	seen := make(map[int]struct{}, maxDepth)
	cur := pid
	for depth := 0; depth < maxDepth && cur > 1; depth++ {
		if _, dup := seen[cur]; dup {
			break
		}
		seen[cur] = struct{}{}
		out = append(out, cur)
		ppid, ok := readLinuxParentPID(cur)
		if !ok || ppid <= 1 {
			break
		}
		cur = ppid
	}
	return out
}

func readLinuxParentPID(pid int) (int, bool) {
	raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, false
	}
	s := string(raw)
	rp := strings.LastIndexByte(s, ')')
	if rp < 0 || rp+2 >= len(s) {
		return 0, false
	}
	fields := strings.Fields(s[rp+2:])
	// fields[0] = state, fields[1] = ppid
	if len(fields) < 2 {
		return 0, false
	}
	ppid, err := strconv.Atoi(fields[1])
	if err != nil {
		return 0, false
	}
	return ppid, true
}

// readProcessCwd 在 Linux 上读取 /proc/<pid>/cwd 获取客户端进程的工作目录。
func readProcessCwd(pid int) string {
	if pid <= 1 {
		return ""
	}
	cwd, err := os.Readlink(fmt.Sprintf("/proc/%d/cwd", pid))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(cwd)
}
