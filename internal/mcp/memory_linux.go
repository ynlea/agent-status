//go:build linux

package mcp

import (
	"bufio"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

func captureProcessTreeSnapshot() *processTreeSnapshot {
	snap := &processTreeSnapshot{
		alive:    make(map[int]struct{}, 128),
		children: make(map[int][]int, 128),
	}
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return snap
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || pid <= 0 {
			continue
		}
		statBytes, err := os.ReadFile(filepath.Join("/proc", entry.Name(), "stat"))
		if err != nil {
			continue
		}
		statStr := string(statBytes)
		// comm 字段可包含空格和括号，必须定位最后一个 ')'
		rparen := strings.LastIndexByte(statStr, ')')
		if rparen < 0 || rparen+2 >= len(statStr) {
			continue
		}
		fields := strings.Fields(statStr[rparen+2:])
		if len(fields) < 2 {
			continue
		}
		// fields[0] 为 state，fields[1] 为 ppid
		ppid, err := strconv.Atoi(fields[1])
		if err != nil {
			continue
		}
		snap.alive[pid] = struct{}{}
		if ppid > 0 {
			snap.children[ppid] = append(snap.children[ppid], pid)
		}
	}
	return snap
}

func readProcessMemoryBytes(_ *processTreeSnapshot, pid int) (int64, bool) {
	if pid <= 0 {
		return 0, false
	}
	f, err := os.Open(filepath.Join("/proc", strconv.Itoa(pid), "status"))
	if err != nil {
		return 0, false
	}
	defer f.Close()

	var rssAnon, vmRSS int64
	var hasAnon, hasVmRSS bool
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := scanner.Text()
		if strings.HasPrefix(line, "RssAnon:") {
			if kb, ok := parseProcKB(line); ok {
				rssAnon = kb * 1024
				hasAnon = true
			}
		} else if strings.HasPrefix(line, "VmRSS:") {
			if kb, ok := parseProcKB(line); ok {
				vmRSS = kb * 1024
				hasVmRSS = true
			}
		}
		if hasAnon && hasVmRSS {
			break
		}
	}
	// 优先使用 RssAnon（> 0 时），回落 VmRSS（与 Zevan 保持一致）
	if hasAnon && rssAnon > 0 {
		return rssAnon, true
	}
	if hasVmRSS {
		return vmRSS, true
	}
	return 0, false
}

func parseProcKB(line string) (int64, bool) {
	_, val, found := strings.Cut(line, ":")
	if !found {
		return 0, false
	}
	fields := strings.Fields(val)
	if len(fields) == 0 {
		return 0, false
	}
	n, err := strconv.ParseInt(fields[0], 10, 64)
	if err != nil || n < 0 {
		return 0, false
	}
	return n, true
}
