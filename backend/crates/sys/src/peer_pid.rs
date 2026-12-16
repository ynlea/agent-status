use std::net::{IpAddr, SocketAddr};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use foldhash::{HashMap, HashMapExt};

use crate::process::read_process_ancestors;

const PEER_CACHE_TTL: Duration = Duration::from_secs(5);
const PEER_CACHE_MAX_ENTRIES: usize = 64;
const MAX_ANCESTOR_DEPTH: usize = 12;

/// 本机回环 TCP 连接对端客户端的进程标识与祖先链。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerProcessInfo {
    pub pid: u32,
    pub ancestors: Vec<u32>,
}

/// 回环套接字对端 PID 反查抽象接口（便于单元测试注入确定性实现）。
pub trait PeerCredResolver: Send + Sync {
    fn resolve_peer(
        &self,
        remote: SocketAddr,
        local: Option<SocketAddr>,
    ) -> Option<PeerProcessInfo>;
}

#[derive(Debug, Clone)]
struct CachedEntry {
    info: Option<PeerProcessInfo>,
    expires_at: Instant,
}

/// 带短周期有界缓存的操作系统原生回环对端进程识别器。
#[derive(Debug)]
pub struct OsPeerCredResolver {
    cache: Mutex<HashMap<(SocketAddr, u16), CachedEntry>>,
}

impl Default for OsPeerCredResolver {
    fn default() -> Self {
        Self::new()
    }
}

impl OsPeerCredResolver {
    pub fn new() -> Self {
        Self {
            cache: Mutex::new(HashMap::with_capacity(16)),
        }
    }
}

impl PeerCredResolver for OsPeerCredResolver {
    fn resolve_peer(
        &self,
        remote: SocketAddr,
        local: Option<SocketAddr>,
    ) -> Option<PeerProcessInfo> {
        if !is_loopback_ip(remote.ip()) || remote.port() == 0 {
            return None;
        }
        if let Some(loc) = local {
            if !is_loopback_ip(loc.ip()) {
                return None;
            }
        }
        let gateway_port = local.map_or(0, |l| l.port());
        let cache_key = (remote, gateway_port);
        let now = Instant::now();

        if let Ok(guard) = self.cache.lock() {
            if let Some(entry) = guard.get(&cache_key) {
                if now < entry.expires_at {
                    return entry.info.clone();
                }
            }
        }

        let resolved = platform::resolve_loopback_peer_pid(remote, gateway_port).and_then(|pid| {
            if pid <= 1 {
                None
            } else {
                let ancestors = read_process_ancestors(pid, MAX_ANCESTOR_DEPTH);
                Some(PeerProcessInfo { pid, ancestors })
            }
        });

        if let Ok(mut guard) = self.cache.lock() {
            if guard.len() >= PEER_CACHE_MAX_ENTRIES {
                guard.retain(|_, v| now < v.expires_at);
                if guard.len() >= PEER_CACHE_MAX_ENTRIES {
                    guard.clear();
                }
            }
            guard.insert(
                cache_key,
                CachedEntry {
                    info: resolved.clone(),
                    expires_at: now + PEER_CACHE_TTL,
                },
            );
        }

        resolved
    }
}

pub(crate) fn is_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => {
            v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use std::fs::{self, File};
    use std::io::{BufRead, BufReader};
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

    use super::is_loopback_ip;

    pub(super) fn resolve_loopback_peer_pid(remote: SocketAddr, gateway_port: u16) -> Option<u32> {
        let client_port = remote.port();
        let is_v4 = matches!(remote.ip(), IpAddr::V4(_))
            || matches!(remote.ip(), IpAddr::V6(v6) if v6.to_ipv4_mapped().is_some());

        let inode = if is_v4 {
            find_socket_inode("/proc/net/tcp", client_port, gateway_port)
                .or_else(|| find_socket_inode("/proc/net/tcp6", client_port, gateway_port))?
        } else {
            find_socket_inode("/proc/net/tcp6", client_port, gateway_port)?
        };

        find_pid_by_socket_inode(&inode, std::process::id())
    }

    fn find_socket_inode(
        proc_net_path: &str,
        client_port: u16,
        gateway_port: u16,
    ) -> Option<String> {
        let file = File::open(proc_net_path).ok()?;
        let mut reader = BufReader::new(file);
        let mut line = String::with_capacity(256);
        let mut is_header = true;

        loop {
            line.clear();
            let bytes = reader.read_line(&mut line).ok()?;
            if bytes == 0 {
                break;
            }
            if is_header {
                is_header = false;
                continue;
            }
            let mut fields = line.split_whitespace();
            let _sl = fields.next()?;
            let local_tok = fields.next()?;
            let rem_tok = fields.next()?;
            let state = fields.next()?;
            if state != "01" {
                continue;
            }
            let _queues = fields.next()?;
            let _timer = fields.next()?;
            let _retrans = fields.next()?;
            let _uid = fields.next()?;
            let _timeout = fields.next()?;
            let inode = fields.next()?;

            let Some((loc_ip, loc_port)) = parse_proc_net_hex_addr(local_tok) else {
                continue;
            };
            let Some((rem_ip, rem_port)) = parse_proc_net_hex_addr(rem_tok) else {
                continue;
            };
            if !is_loopback_ip(loc_ip) || !is_loopback_ip(rem_ip) {
                continue;
            }
            if loc_port == client_port && (gateway_port == 0 || rem_port == gateway_port) {
                let trimmed = inode.trim();
                if !trimmed.is_empty() && trimmed != "0" {
                    return Some(trimmed.to_owned());
                }
            }
        }
        None
    }

    fn parse_proc_net_hex_addr(token: &str) -> Option<(IpAddr, u16)> {
        let (ip_hex, port_hex) = token.split_once(':')?;
        let port = u16::from_str_radix(port_hex, 16).ok()?;
        match ip_hex.len() {
            8 => {
                let raw = u32::from_str_radix(ip_hex, 16).ok()?;
                let host_bytes = raw.to_ne_bytes();
                let v4_le =
                    Ipv4Addr::new(host_bytes[0], host_bytes[1], host_bytes[2], host_bytes[3]);
                if v4_le.is_loopback() {
                    return Some((IpAddr::V4(v4_le), port));
                }
                let be_bytes = raw.to_be_bytes();
                Some((
                    IpAddr::V4(Ipv4Addr::new(
                        be_bytes[0],
                        be_bytes[1],
                        be_bytes[2],
                        be_bytes[3],
                    )),
                    port,
                ))
            }
            32 => {
                let mut out = [0_u8; 16];
                for word_idx in 0..4 {
                    let start = word_idx * 8;
                    let chunk = ip_hex.get(start..start + 8)?;
                    let word = u32::from_str_radix(chunk, 16).ok()?;
                    let bytes = word.to_ne_bytes();
                    let dst = out.get_mut(word_idx * 4..word_idx * 4 + 4)?;
                    dst.copy_from_slice(&bytes);
                }
                let v6 = Ipv6Addr::from(out);
                Some((IpAddr::V6(v6), port))
            }
            _ => None,
        }
    }

    fn find_pid_by_socket_inode(inode: &str, self_pid: u32) -> Option<u32> {
        let target = format!("socket:[{inode}]");
        let entries = fs::read_dir("/proc").ok()?;
        for ent in entries.flatten() {
            let file_name = ent.file_name();
            let Some(name_str) = file_name.to_str() else {
                continue;
            };
            let Ok(pid) = name_str.parse::<u32>() else {
                continue;
            };
            if pid <= 1 || pid == self_pid {
                continue;
            }
            let fd_dir = ent.path().join("fd");
            let Ok(fds) = fs::read_dir(fd_dir) else {
                continue;
            };
            for fd in fds.flatten() {
                if let Ok(link) = fs::read_link(fd.path()) {
                    if link.to_str() == Some(target.as_str()) {
                        return Some(pid);
                    }
                }
            }
        }
        None
    }
}

#[cfg(all(unix, not(target_os = "linux")))]
mod platform {
    use std::net::SocketAddr;
    use std::process::Command;

    pub(super) fn resolve_loopback_peer_pid(
        remote: SocketAddr,
        gateway_port: u16,
    ) -> Option<u32> {
        let client_port = remote.port();
        let self_pid = std::process::id();
        let out = Command::new("lsof")
            .args([
                "-nP",
                "-iTCP",
                "-sTCP:ESTABLISHED",
                "-F",
                "pn",
            ])
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let mut cur_pid: Option<u32> = None;
        let client_suffix = format!(":{client_port}->");
        let gw_suffix = if gateway_port > 0 {
            format!(":{gateway_port}")
        } else {
            String::new()
        };

        for line in text.lines() {
            if let Some(rest) = line.strip_prefix('p') {
                cur_pid = rest.trim().parse::<u32>().ok();
            } else if let Some(name) = line.strip_prefix('n') {
                let Some(pid) = cur_pid else {
                    continue;
                };
                if pid <= 1 || pid == self_pid {
                    continue;
                }
                let is_loopback_conn = name.contains("127.0.0.1") || name.contains("[::1]");
                if is_loopback_conn
                    && name.contains(&client_suffix)
                    && (gw_suffix.is_empty() || name.ends_with(&gw_suffix))
                {
                    return Some(pid);
                }
            }
        }
        None
    }
}

#[cfg(windows)]
mod platform {
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

    use windows_sys::Win32::Foundation::ERROR_INSUFFICIENT_BUFFER;
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GetExtendedTcpTable, MIB_TCP_STATE_ESTAB, TCP_TABLE_OWNER_PID_CONNECTIONS,
    };
    use windows_sys::Win32::Networking::WinSock::{AF_INET, AF_INET6};

    use super::is_loopback_ip;

    pub(super) fn resolve_loopback_peer_pid(remote: SocketAddr, gateway_port: u16) -> Option<u32> {
        let client_port = remote.port();
        let self_pid = std::process::id();
        let is_v4 = matches!(remote.ip(), IpAddr::V4(_))
            || matches!(remote.ip(), IpAddr::V6(v6) if v6.to_ipv4_mapped().is_some());

        if is_v4 {
            find_tcp4_peer_pid(client_port, gateway_port, self_pid)
                .or_else(|| find_tcp6_peer_pid(client_port, gateway_port, self_pid))
        } else {
            find_tcp6_peer_pid(client_port, gateway_port, self_pid)
        }
    }

    fn query_extended_tcp_table(af: u32) -> Option<Vec<u8>> {
        let mut size: u32 = 0;
        // SAFETY: 首次传入空缓冲区指针与有效 `&mut size` 用于探测所需表字节长度。
        #[expect(
            unsafe_code,
            reason = "调用 Win32 GetExtendedTcpTable 探测 TCP 连接表缓冲区大小"
        )]
        let rc = unsafe {
            GetExtendedTcpTable(
                core::ptr::null_mut(),
                &mut size,
                0,
                af,
                TCP_TABLE_OWNER_PID_CONNECTIONS,
                0,
            )
        };
        if rc != ERROR_INSUFFICIENT_BUFFER || size < 4 {
            return None;
        }
        let alloc_len = usize::try_from(size).ok()?.saturating_add(1024);
        let mut buf = vec![0_u8; alloc_len];
        let mut actual_size = u32::try_from(buf.len()).ok()?;
        // SAFETY: `buf` 已分配 `actual_size` 字节可写连续内存，调用成功后截断至实际写入长度。
        #[expect(
            unsafe_code,
            reason = "调用 Win32 GetExtendedTcpTable 读取含所属进程 PID 的 TCP 连接表"
        )]
        let rc2 = unsafe {
            GetExtendedTcpTable(
                buf.as_mut_ptr().cast(),
                &mut actual_size,
                0,
                af,
                TCP_TABLE_OWNER_PID_CONNECTIONS,
                0,
            )
        };
        if rc2 != 0 {
            return None;
        }
        let used = usize::try_from(actual_size).ok()?;
        if used > buf.len() {
            return None;
        }
        buf.truncate(used);
        Some(buf)
    }

    fn read_le_u32(buf: &[u8], offset: usize) -> Option<u32> {
        let slice = buf.get(offset..offset + 4)?;
        let arr: [u8; 4] = slice.try_into().ok()?;
        Some(u32::from_le_bytes(arr))
    }

    const fn ntohs_port(raw: u32) -> u16 {
        (((raw & 0xff) << 8) | ((raw >> 8) & 0xff)) as u16
    }

    fn find_tcp4_peer_pid(client_port: u16, gateway_port: u16, self_pid: u32) -> Option<u32> {
        let buf = query_extended_tcp_table(u32::from(AF_INET))?;
        let count = usize::try_from(read_le_u32(&buf, 0)?).ok()?;
        let row_size = 24_usize;
        let estab = u32::try_from(MIB_TCP_STATE_ESTAB).unwrap_or(5);

        for idx in 0..count {
            let off = 4_usize.saturating_add(idx.saturating_mul(row_size));
            if off.saturating_add(row_size) > buf.len() {
                break;
            }
            if read_le_u32(&buf, off)? != estab {
                continue;
            }
            let loc_bytes: [u8; 4] = buf.get(off + 4..off + 8)?.try_into().ok()?;
            let loc_ip = IpAddr::V4(Ipv4Addr::from(loc_bytes));
            let loc_port = ntohs_port(read_le_u32(&buf, off + 8)?);
            let rem_bytes: [u8; 4] = buf.get(off + 12..off + 16)?.try_into().ok()?;
            let rem_ip = IpAddr::V4(Ipv4Addr::from(rem_bytes));
            let rem_port = ntohs_port(read_le_u32(&buf, off + 16)?);
            let pid = read_le_u32(&buf, off + 20)?;

            if !is_loopback_ip(loc_ip) || !is_loopback_ip(rem_ip) || pid <= 1 || pid == self_pid {
                continue;
            }
            if loc_port == client_port && (gateway_port == 0 || rem_port == gateway_port) {
                return Some(pid);
            }
        }
        None
    }

    fn find_tcp6_peer_pid(client_port: u16, gateway_port: u16, self_pid: u32) -> Option<u32> {
        let buf = query_extended_tcp_table(u32::from(AF_INET6))?;
        let count = usize::try_from(read_le_u32(&buf, 0)?).ok()?;
        let row_size = 56_usize;
        let estab = u32::try_from(MIB_TCP_STATE_ESTAB).unwrap_or(5);

        for idx in 0..count {
            let off = 4_usize.saturating_add(idx.saturating_mul(row_size));
            if off.saturating_add(row_size) > buf.len() {
                break;
            }
            if read_le_u32(&buf, off + 48)? != estab {
                continue;
            }
            let loc_arr: [u8; 16] = buf.get(off..off + 16)?.try_into().ok()?;
            let rem_arr: [u8; 16] = buf.get(off + 24..off + 40)?.try_into().ok()?;
            let loc_ip = IpAddr::V6(Ipv6Addr::from(loc_arr));
            let rem_ip = IpAddr::V6(Ipv6Addr::from(rem_arr));
            let loc_port = ntohs_port(read_le_u32(&buf, off + 20)?);
            let rem_port = ntohs_port(read_le_u32(&buf, off + 44)?);
            let pid = read_le_u32(&buf, off + 52)?;

            if !is_loopback_ip(loc_ip) || !is_loopback_ip(rem_ip) || pid <= 1 || pid == self_pid {
                continue;
            }
            if loc_port == client_port && (gateway_port == 0 || rem_port == gateway_port) {
                return Some(pid);
            }
        }
        None
    }
}
