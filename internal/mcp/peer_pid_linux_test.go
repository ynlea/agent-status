//go:build linux

package mcp

import (
	"bufio"
	"strings"
	"testing"
)

func TestParseProcNetTCPForInodeLinux(t *testing.T) {
	sampleV4 := strings.Join([]string{
		"  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode",
		"   0: 0100007F:B26E 0100007F:4966 01 00000000:00000000 00:00000000 00000000  1000        0 987654 1 0000000000000000 20 4 0 10 -1",
		"   1: 0100007F:4966 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111111 1 0000000000000000 100 0 0 10 0",
	}, "\n")
	// 0xB26E = 45678, 0x4966 = 18790
	if got := parseProcNetTCPForInode(bufio.NewScanner(strings.NewReader(sampleV4)), 45678, 18790); got != "987654" {
		t.Fatalf("IPv4 inode = %q, want 987654", got)
	}

	sampleV6 := strings.Join([]string{
		"  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode",
		"   0: 00000000000000000000000001000000:C350 00000000000000000000000001000000:4966 01 00000000:00000000 00:00000000 00000000  1000        0 654321 1 0000000000000000 20 4 0 10 -1",
	}, "\n")
	// 0xC350 = 50000, 0x4966 = 18790
	if got := parseProcNetTCPForInode(bufio.NewScanner(strings.NewReader(sampleV6)), 50000, 18790); got != "654321" {
		t.Fatalf("IPv6 inode = %q, want 654321", got)
	}
}
