//go:build !linux && !windows

package mcp

func resolveLoopbackPeerPID(_, _ string) int {
	return 0
}

func readProcessAncestors(pid int, _ int) []int {
	if pid <= 1 {
		return nil
	}
	return []int{pid}
}

func readProcessCwd(_ int) string {
	return ""
}
