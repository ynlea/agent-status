//go:build windows

package mcp

import (
	"encoding/binary"
	"net/netip"
	"os"
	"syscall"
	"unsafe"
)

var (
	iphlpapiDLL           = syscall.NewLazyDLL("iphlpapi.dll")
	procGetExtendedTcpTbl = iphlpapiDLL.NewProc("GetExtendedTcpTable")
)

const (
	winAFINET                     = 2
	winAFINET6                    = 23
	winTCPTableOwnerPIDConnection = 4
	winMIBTCPStateEstab           = 5
	winErrorInsufficientBuffer    = 122
)

// resolveLoopbackPeerPID 在 Windows 上调用 GetExtendedTcpTable 反查本机回环 TCP 连接所属进程 PID。
func resolveLoopbackPeerPID(remoteAddr, localAddr string) int {
	clientIP, clientPort, ok := parseLoopbackAddrPort(remoteAddr)
	if !ok {
		return 0
	}
	gatewayPort := parseOptionalPort(localAddr)
	selfPID := uint32(os.Getpid())

	if clientIP.Is4() {
		if pid := findWindowsTCP4PeerPID(clientPort, gatewayPort, selfPID); pid > 1 {
			return pid
		}
		return findWindowsTCP6PeerPID(clientPort, gatewayPort, selfPID)
	}
	return findWindowsTCP6PeerPID(clientPort, gatewayPort, selfPID)
}

func queryWindowsExtendedTCPTable(af uint32) []byte {
	var size uint32
	r1, _, _ := procGetExtendedTcpTbl.Call(
		0,
		uintptr(unsafe.Pointer(&size)),
		0,
		uintptr(af),
		uintptr(winTCPTableOwnerPIDConnection),
		0,
	)
	if r1 != winErrorInsufficientBuffer || size < 4 {
		return nil
	}
	buf := make([]byte, size+1024)
	size = uint32(len(buf))
	r1, _, _ = procGetExtendedTcpTbl.Call(
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(unsafe.Pointer(&size)),
		0,
		uintptr(af),
		uintptr(winTCPTableOwnerPIDConnection),
		0,
	)
	if r1 != 0 {
		return nil
	}
	return buf[:size]
}

func ntohsPort(raw uint32) uint16 {
	return uint16((raw&0xff)<<8 | (raw>>8)&0xff)
}

func findWindowsTCP4PeerPID(clientPort, gatewayPort uint16, selfPID uint32) int {
	buf := queryWindowsExtendedTCPTable(winAFINET)
	if len(buf) < 4 {
		return 0
	}
	count := int(binary.LittleEndian.Uint32(buf[0:4]))
	const rowSize = 24 // MIB_TCPROW_OWNER_PID: 6 * uint32
	for i := 0; i < count; i++ {
		off := 4 + i*rowSize
		if off+rowSize > len(buf) {
			break
		}
		state := binary.LittleEndian.Uint32(buf[off : off+4])
		if state != winMIBTCPStateEstab {
			continue
		}
		locIP := netip.AddrFrom4([4]byte{buf[off+4], buf[off+5], buf[off+6], buf[off+7]})
		locPort := ntohsPort(binary.LittleEndian.Uint32(buf[off+8 : off+12]))
		remIP := netip.AddrFrom4([4]byte{buf[off+12], buf[off+13], buf[off+14], buf[off+15]})
		remPort := ntohsPort(binary.LittleEndian.Uint32(buf[off+16 : off+20]))
		pid := binary.LittleEndian.Uint32(buf[off+20 : off+24])
		if !locIP.IsLoopback() || !remIP.IsLoopback() || pid <= 1 || pid == selfPID {
			continue
		}
		if locPort == clientPort && (gatewayPort == 0 || remPort == gatewayPort) {
			return int(pid)
		}
	}
	return 0
}

func findWindowsTCP6PeerPID(clientPort, gatewayPort uint16, selfPID uint32) int {
	buf := queryWindowsExtendedTCPTable(winAFINET6)
	if len(buf) < 4 {
		return 0
	}
	count := int(binary.LittleEndian.Uint32(buf[0:4]))
	const rowSize = 56 // MIB_TCP6ROW_OWNER_PID: 16+4+4 + 16+4+4 + 4+4
	for i := 0; i < count; i++ {
		off := 4 + i*rowSize
		if off+rowSize > len(buf) {
			break
		}
		state := binary.LittleEndian.Uint32(buf[off+48 : off+52])
		if state != winMIBTCPStateEstab {
			continue
		}
		var l16, r16 [16]byte
		copy(l16[:], buf[off:off+16])
		copy(r16[:], buf[off+24:off+40])
		locIP := netip.AddrFrom16(l16).Unmap()
		remIP := netip.AddrFrom16(r16).Unmap()
		locPort := ntohsPort(binary.LittleEndian.Uint32(buf[off+20 : off+24]))
		remPort := ntohsPort(binary.LittleEndian.Uint32(buf[off+44 : off+48]))
		pid := binary.LittleEndian.Uint32(buf[off+52 : off+56])
		if !locIP.IsLoopback() || !remIP.IsLoopback() || pid <= 1 || pid == selfPID {
			continue
		}
		if locPort == clientPort && (gatewayPort == 0 || remPort == gatewayPort) {
			return int(pid)
		}
	}
	return 0
}

func readProcessAncestors(pid int, maxDepth int) []int {
	if pid <= 1 || maxDepth <= 0 {
		return nil
	}
	snap, err := syscall.CreateToolhelp32Snapshot(syscall.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return []int{pid}
	}
	defer syscall.CloseHandle(snap)

	var entry syscall.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	if err := syscall.Process32First(snap, &entry); err != nil {
		return []int{pid}
	}
	ppids := make(map[int]int, 128)
	for {
		ppids[int(entry.ProcessID)] = int(entry.ParentProcessID)
		if err := syscall.Process32Next(snap, &entry); err != nil {
			break
		}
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
		ppid := ppids[cur]
		if ppid <= 1 {
			break
		}
		cur = ppid
	}
	return out
}

func readProcessCwd(_ int) string {
	return ""
}
