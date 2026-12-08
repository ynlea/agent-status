//go:build !linux && !windows

package mcp

import (
	"bufio"
	"bytes"
	"os/exec"
	"strconv"
	"strings"
)

func captureProcessTreeSnapshot() *processTreeSnapshot {
	snap := &processTreeSnapshot{
		alive:    make(map[int]struct{}, 128),
		children: make(map[int][]int, 128),
		rssBytes: make(map[int]int64, 128),
	}
	out, err := exec.Command("ps", "-axo", "pid=,ppid=,rss=").Output()
	if err != nil {
		return snap
	}
	scanner := bufio.NewScanner(bytes.NewReader(out))
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 3 {
			continue
		}
		pid, err1 := strconv.Atoi(fields[0])
		ppid, err2 := strconv.Atoi(fields[1])
		rssKB, err3 := strconv.ParseInt(fields[2], 10, 64)
		if err1 != nil || err2 != nil || err3 != nil || pid <= 0 {
			continue
		}
		snap.alive[pid] = struct{}{}
		if ppid > 0 {
			snap.children[ppid] = append(snap.children[ppid], pid)
		}
		if rssKB >= 0 {
			snap.rssBytes[pid] = rssKB * 1024
		}
	}
	return snap
}

func readProcessMemoryBytes(snap *processTreeSnapshot, pid int) (int64, bool) {
	if snap == nil || pid <= 0 {
		return 0, false
	}
	v, ok := snap.rssBytes[pid]
	return v, ok
}
