/// 常见中间命令外壳名称；解析钩子宿主进程时需向上跳过短生命周期外壳，绑定到真正的常驻代理进程。
const SHELL_WRAPPERS: [&str; 12] = [
    "sh", "bash", "zsh", "dash", "ash", "fish", "csh", "tcsh", "ksh", "env", "cmd", "pwsh",
];

fn base_exe_name(comm: &str) -> String {
    let trimmed = comm.trim();
    let tail = trimmed
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(trimmed)
        .trim()
        .to_ascii_lowercase();
    tail.strip_suffix(".exe").unwrap_or(&tail).to_owned()
}

fn is_shell_wrapper(base_comm: &str) -> bool {
    base_comm == "powershell" || SHELL_WRAPPERS.contains(&base_comm)
}

/// 检查指定操作系统进程号是否仍然存活。
pub fn is_pid_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    platform::is_pid_alive_impl(pid)
}

/// 从起始父进程号向上回溯进程树（最多 6 层），跳过 `sh -c` / `cmd.exe` 等中间外壳，定位真实宿主代理进程号。
pub fn resolve_hook_owner_pid(start_pid: u32, agent_hint: &str) -> Option<u32> {
    if start_pid <= 1 {
        return None;
    }
    platform::resolve_owner_pid_impl(start_pid, agent_hint)
}

/// 读取指定进程的祖先进程链（含自身，最多 `max_depth` 层），供 MCP 对端套接字会话关联使用。
pub fn read_process_ancestors(pid: u32, max_depth: usize) -> Vec<u32> {
    if pid <= 1 || max_depth == 0 {
        return Vec::new();
    }
    platform::read_ancestors_impl(pid, max_depth)
}

/// 采集当前系统的进程父子关系快照，返回 `(pid, ppid, optional_rss_bytes)` 列表，供跨平台进程树内存统计使用。
pub fn snapshot_process_table() -> Vec<(u32, u32, Option<i64>)> {
    platform::snapshot_process_table_impl()
}

/// 读取单个进程的驻留内存占用（字节）；不支持或进程已退出时返回 `None`。
pub fn read_process_memory_bytes(pid: u32) -> Option<i64> {
    if pid == 0 {
        return None;
    }
    platform::read_process_memory_bytes_impl(pid)
}

/// 读取指定进程的当前工作目录（Linux `/proc/<pid>/cwd`，macOS `lsof`）。
pub fn read_process_cwd(pid: u32) -> Option<String> {
    if pid <= 1 {
        return None;
    }
    platform::read_process_cwd_impl(pid)
}

pub(crate) fn walk_owner_pid<F>(start_pid: u32, agent_hint: &str, mut lookup: F) -> Option<u32>
where
    F: FnMut(u32) -> Option<(u32, String)>,
{
    if start_pid <= 1 {
        return None;
    }
    let want = agent_hint.trim().to_ascii_lowercase();
    let mut cur = start_pid;
    let mut first_non_shell: Option<u32> = None;

    for _ in 0..6 {
        if cur <= 1 {
            break;
        }
        let Some((ppid, comm)) = lookup(cur) else {
            break;
        };
        let norm = base_exe_name(&comm);
        if !want.is_empty() && (norm.contains(&want) || (want == "antigravity" && norm == "agy")) {
            return Some(cur);
        }
        if !is_shell_wrapper(&norm) && first_non_shell.is_none() {
            first_non_shell = Some(cur);
        }
        if ppid <= 1 || ppid == cur {
            break;
        }
        cur = ppid;
    }
    first_non_shell
}

#[cfg(unix)]
mod platform {
    use super::walk_owner_pid;

    pub(super) fn is_pid_alive_impl(pid: u32) -> bool {
        let Ok(raw_pid) = libc::pid_t::try_from(pid) else {
            return false;
        };
        if raw_pid <= 0 {
            return false;
        }
        // SAFETY: `kill(pid, 0)` 仅向内核查询目标进程是否存在及当前用户信号权限，不传递任何内存指针且不会发送真实信号。
        #[expect(unsafe_code, reason = "调用 POSIX kill(pid, 0) 探测进程存活状态")]
        let rc = unsafe { libc::kill(raw_pid, 0) };
        if rc == 0 {
            return true;
        }
        std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
    }

    pub(super) fn get_parent_pid() -> u32 {
        // SAFETY: `getppid` 为无参线程安全系统调用，不涉及任何指针解引用。
        #[expect(unsafe_code, reason = "读取当前钩子进程的直接父进程 PID")]
        let ppid = unsafe { libc::getppid() };
        u32::try_from(ppid).unwrap_or(0)
    }

    #[cfg(target_os = "linux")]
    pub(super) fn read_linux_parent_and_comm(pid: u32) -> Option<(u32, String)> {
        let stat_path = format!("/proc/{pid}/stat");
        let raw = std::fs::read_to_string(stat_path).ok()?;
        // 进程名可能包含空格或括号，必须以首个 '(' 与最后一个 ')' 为界切分。
        let lp = raw.find('(')?;
        let rp = raw.rfind(')')?;
        if rp <= lp {
            return None;
        }
        let comm = raw.get(lp + 1..rp)?.to_owned();
        let rest = raw.get(rp + 1..)?.trim_start();
        let mut fields = rest.split_whitespace();
        let _state = fields.next()?;
        let ppid = fields.next()?.parse::<u32>().ok()?;
        Some((ppid, comm))
    }

    #[cfg(not(target_os = "linux"))]
    fn read_unix_parent_and_comm(pid: u32) -> Option<(u32, String)> {
        let out = std::process::Command::new("ps")
            .args(["-o", "ppid=,comm=", "-p", &pid.to_string()])
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let line = String::from_utf8_lossy(&out.stdout);
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return None;
        }
        let mut parts = trimmed.split_whitespace();
        let ppid = parts.next()?.parse::<u32>().ok()?;
        let comm = parts.collect::<Vec<_>>().join(" ");
        Some((ppid, comm))
    }

    pub(super) fn resolve_owner_pid_impl(start_pid: u32, agent_hint: &str) -> Option<u32> {
        let seed = if start_pid <= 1 {
            get_parent_pid()
        } else {
            start_pid
        };
        if seed <= 1 {
            return None;
        }
        #[cfg(target_os = "linux")]
        {
            walk_owner_pid(seed, agent_hint, read_linux_parent_and_comm)
        }
        #[cfg(not(target_os = "linux"))]
        {
            walk_owner_pid(seed, agent_hint, read_unix_parent_and_comm)
                .or_else(|| is_pid_alive_impl(seed).then_some(seed))
        }
    }

    pub(super) fn read_ancestors_impl(pid: u32, max_depth: usize) -> Vec<u32> {
        #[cfg(target_os = "linux")]
        {
            let mut out = Vec::with_capacity(max_depth.min(12));
            let mut cur = pid;
            for _ in 0..max_depth {
                if cur <= 1 || out.contains(&cur) {
                    break;
                }
                out.push(cur);
                let Some((ppid, _)) = read_linux_parent_and_comm(cur) else {
                    break;
                };
                if ppid <= 1 {
                    break;
                }
                cur = ppid;
            }
            out
        }
        #[cfg(not(target_os = "linux"))]
        {
            let mut out = Vec::with_capacity(max_depth.min(12));
            let mut cur = pid;
            for _ in 0..max_depth {
                if cur <= 1 || out.contains(&cur) {
                    break;
                }
                out.push(cur);
                let Some((ppid, _)) = read_unix_parent_and_comm(cur) else {
                    break;
                };
                if ppid <= 1 {
                    break;
                }
                cur = ppid;
            }
            out
        }
    }

    pub(super) fn snapshot_process_table_impl() -> Vec<(u32, u32, Option<i64>)> {
        #[cfg(target_os = "linux")]
        {
            let mut out = Vec::with_capacity(128);
            let Ok(entries) = std::fs::read_dir("/proc") else {
                return out;
            };
            for entry in entries.flatten() {
                let name = entry.file_name();
                let Some(name_str) = name.to_str() else {
                    continue;
                };
                let Ok(pid) = name_str.parse::<u32>() else {
                    continue;
                };
                if pid == 0 {
                    continue;
                }
                let stat_path = entry.path().join("stat");
                let Ok(stat_str) = std::fs::read_to_string(stat_path) else {
                    continue;
                };
                let Some(rparen) = stat_str.rfind(')') else {
                    continue;
                };
                let Some(rest) = stat_str.get(rparen + 1..) else {
                    continue;
                };
                let mut fields = rest.split_whitespace();
                let _state = fields.next();
                let Some(ppid_str) = fields.next() else {
                    continue;
                };
                let Ok(ppid) = ppid_str.parse::<u32>() else {
                    continue;
                };
                out.push((pid, ppid, None));
            }
            out
        }
        #[cfg(not(target_os = "linux"))]
        {
            let Ok(out) = std::process::Command::new("ps")
                .args(["-eo", "pid=,ppid=,rss="])
                .output()
            else {
                return Vec::new();
            };
            if !out.status.success() {
                return Vec::new();
            }
            let text = String::from_utf8_lossy(&out.stdout);
            let mut rows = Vec::with_capacity(128);
            for line in text.lines() {
                let mut parts = line.split_whitespace();
                let Some(pid) = parts.next().and_then(|s| s.parse::<u32>().ok()) else {
                    continue;
                };
                let Some(ppid) = parts.next().and_then(|s| s.parse::<u32>().ok()) else {
                    continue;
                };
                let rss = parts
                    .next()
                    .and_then(|s| s.parse::<i64>().ok())
                    .filter(|&kb| kb >= 0)
                    .map(|kb| kb.saturating_mul(1024));
                if pid > 0 {
                    rows.push((pid, ppid, rss));
                }
            }
            rows
        }
    }

    pub(super) fn read_process_memory_bytes_impl(pid: u32) -> Option<i64> {
        #[cfg(target_os = "linux")]
        {
            use std::io::{BufRead, BufReader};
            let file = std::fs::File::open(format!("/proc/{pid}/status")).ok()?;
            let mut reader = BufReader::new(file);
            let mut line = String::with_capacity(128);
            let mut rss_anon: Option<i64> = None;
            let mut vm_rss: Option<i64> = None;

            let parse_kb = |l: &str| -> Option<i64> {
                let (_, val) = l.split_once(':')?;
                let first = val.split_whitespace().next()?;
                let kb = first.parse::<i64>().ok()?;
                (kb >= 0).then_some(kb)
            };

            loop {
                line.clear();
                let n = reader.read_line(&mut line).ok()?;
                if n == 0 {
                    break;
                }
                if line.starts_with("RssAnon:") {
                    if let Some(kb) = parse_kb(&line) {
                        rss_anon = Some(kb.saturating_mul(1024));
                    }
                } else if line.starts_with("VmRSS:") {
                    if let Some(kb) = parse_kb(&line) {
                        vm_rss = Some(kb.saturating_mul(1024));
                    }
                }
                if rss_anon.is_some() && vm_rss.is_some() {
                    break;
                }
            }
            match (rss_anon, vm_rss) {
                (Some(anon), _) if anon > 0 => Some(anon),
                (_, Some(rss)) => Some(rss),
                _ => None,
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            let out = std::process::Command::new("ps")
                .args(["-o", "rss=", "-p", &pid.to_string()])
                .output()
                .ok()?;
            if !out.status.success() {
                return None;
            }
            let kb = String::from_utf8_lossy(&out.stdout)
                .trim()
                .parse::<i64>()
                .ok()?;
            (kb >= 0).then_some(kb.saturating_mul(1024))
        }
    }

    pub(super) fn read_process_cwd_impl(pid: u32) -> Option<String> {
        #[cfg(target_os = "linux")]
        {
            let link = std::fs::read_link(format!("/proc/{pid}/cwd")).ok()?;
            link.to_str().map(str::to_owned)
        }
        #[cfg(not(target_os = "linux"))]
        {
            let out = std::process::Command::new("lsof")
                .args(["-a", "-d", "cwd", "-Fn", "-p", &pid.to_string()])
                .output()
                .ok()?;
            if !out.status.success() {
                return None;
            }
            let text = String::from_utf8_lossy(&out.stdout);
            for line in text.lines() {
                if let Some(path) = line.strip_prefix('n') {
                    let trimmed = path.trim();
                    if !trimmed.is_empty() {
                        return Some(trimmed.to_owned());
                    }
                }
            }
            None
        }
    }

    pub(crate) fn current_parent_pid() -> u32 {
        get_parent_pid()
    }
}

#[cfg(windows)]
mod platform {
    use foldhash::{HashMap, HashMapExt};
    use windows_sys::Win32::Foundation::{
        CloseHandle, GetLastError, ERROR_ACCESS_DENIED, INVALID_HANDLE_VALUE, STILL_ACTIVE,
    };
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
        TH32CS_SNAPPROCESS,
    };
    use windows_sys::Win32::System::ProcessStatus::{
        K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS,
    };
    use windows_sys::Win32::System::Threading::{
        GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    use super::walk_owner_pid;

    pub(super) fn is_pid_alive_impl(pid: u32) -> bool {
        // SAFETY: `OpenProcess` 仅请求只读的有限查询句柄，返回的句柄在本函数末尾立即 `CloseHandle` 释放。
        #[expect(unsafe_code, reason = "调用 Win32 OpenProcess 查询目标进程存活状态")]
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if handle.is_null() {
            // SAFETY: `GetLastError` 读取当前线程最近一次 Win32 错误码，无内存安全风险。
            #[expect(
                unsafe_code,
                reason = "调用 Win32 GetLastError 区分权限拒绝与进程不存在"
            )]
            let err = unsafe { GetLastError() };
            return err == ERROR_ACCESS_DENIED;
        }

        let mut exit_code: u32 = 0;
        // SAFETY: `handle` 已确认为非空有效进程句柄，`&mut exit_code` 为栈上对齐的有效 `u32` 可写指针。
        #[expect(unsafe_code, reason = "调用 Win32 GetExitCodeProcess 并关闭句柄")]
        let ok = unsafe {
            let res = GetExitCodeProcess(handle, &mut exit_code);
            let _ = CloseHandle(handle);
            res
        };
        ok != 0 && exit_code == (STILL_ACTIVE as u32)
    }

    fn snapshot_process_tree() -> HashMap<u32, (u32, String)> {
        // SAFETY: `CreateToolhelp32Snapshot` 创建只读系统进程快照，失败返回 `INVALID_HANDLE_VALUE`。
        #[expect(unsafe_code, reason = "调用 Win32 Toolhelp32 快照枚举父进程链")]
        let snap = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
        if snap == INVALID_HANDLE_VALUE || snap.is_null() {
            return HashMap::new();
        }

        let mut map = HashMap::with_capacity(128);
        let mut entry: PROCESSENTRY32W = PROCESSENTRY32W {
            dwSize: u32::try_from(core::mem::size_of::<PROCESSENTRY32W>()).unwrap_or(0),
            cntUsage: 0,
            th32ProcessID: 0,
            th32DefaultHeapID: 0,
            th32ModuleID: 0,
            cntThreads: 0,
            th32ParentProcessID: 0,
            pcPriClassBase: 0,
            dwFlags: 0,
            szExeFile: [0; 260],
        };

        // SAFETY: `snap` 为有效快照句柄，`entry.dwSize` 已按 Win32 契约初始化为结构体字节大小。
        #[expect(unsafe_code, reason = "遍历 Toolhelp32 进程条目并在退出前关闭快照句柄")]
        unsafe {
            if Process32FirstW(snap, &mut entry) != 0 {
                loop {
                    let nul_pos = entry
                        .szExeFile
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(entry.szExeFile.len());
                    let slice = entry.szExeFile.get(..nul_pos).unwrap_or(&[]);
                    let exe = String::from_utf16_lossy(slice);
                    map.insert(entry.th32ProcessID, (entry.th32ParentProcessID, exe));
                    if Process32NextW(snap, &mut entry) == 0 {
                        break;
                    }
                }
            }
            let _ = CloseHandle(snap);
        }
        map
    }

    pub(super) fn resolve_owner_pid_impl(start_pid: u32, agent_hint: &str) -> Option<u32> {
        let tree = snapshot_process_tree();
        if tree.is_empty() {
            return None;
        }
        let seed = if start_pid <= 1 {
            tree.get(&std::process::id()).map_or(0, |(ppid, _)| *ppid)
        } else {
            start_pid
        };
        walk_owner_pid(seed, agent_hint, |pid| tree.get(&pid).cloned())
    }

    pub(super) fn read_ancestors_impl(pid: u32, max_depth: usize) -> Vec<u32> {
        let tree = snapshot_process_tree();
        if tree.is_empty() {
            return vec![pid];
        }
        let mut out = Vec::with_capacity(max_depth.min(12));
        let mut cur = pid;
        for _ in 0..max_depth {
            if cur <= 1 || out.contains(&cur) {
                break;
            }
            out.push(cur);
            let Some((ppid, _)) = tree.get(&cur) else {
                break;
            };
            if *ppid <= 1 {
                break;
            }
            cur = *ppid;
        }
        out
    }

    pub(super) fn snapshot_process_table_impl() -> Vec<(u32, u32, Option<i64>)> {
        snapshot_process_tree()
            .into_iter()
            .filter(|(pid, _)| *pid > 0)
            .map(|(pid, (ppid, _))| (pid, ppid, None))
            .collect()
    }

    pub(super) fn read_process_memory_bytes_impl(pid: u32) -> Option<i64> {
        // SAFETY: `OpenProcess` 仅请求只读有限查询权限，句柄在本函数内立即关闭。
        #[expect(unsafe_code, reason = "调用 Win32 OpenProcess 读取目标进程内存占用")]
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if handle.is_null() {
            return None;
        }
        let mut counters: PROCESS_MEMORY_COUNTERS = PROCESS_MEMORY_COUNTERS {
            cb: u32::try_from(core::mem::size_of::<PROCESS_MEMORY_COUNTERS>()).unwrap_or(0),
            PageFaultCount: 0,
            PeakWorkingSetSize: 0,
            WorkingSetSize: 0,
            QuotaPeakPagedPoolUsage: 0,
            QuotaPagedPoolUsage: 0,
            QuotaPeakNonPagedPoolUsage: 0,
            QuotaNonPagedPoolUsage: 0,
            PagefileUsage: 0,
            PeakPagefileUsage: 0,
        };
        // SAFETY: `handle` 为有效只读进程句柄，`counters.cb` 已按 Win32 契约初始化为结构体字节大小。
        #[expect(unsafe_code, reason = "调用 Win32 K32GetProcessMemoryInfo 读取工作集内存并关闭句柄")]
        let ok = unsafe {
            let res = K32GetProcessMemoryInfo(handle, &mut counters, counters.cb);
            let _ = CloseHandle(handle);
            res
        };
        if ok == 0 {
            return None;
        }
        i64::try_from(counters.WorkingSetSize).ok()
    }

    pub(super) fn read_process_cwd_impl(_pid: u32) -> Option<String> {
        None
    }

    pub(crate) fn current_parent_pid() -> u32 {
        let tree = snapshot_process_tree();
        tree.get(&std::process::id()).map_or(0, |(ppid, _)| *ppid)
    }
}

/// 返回当前进程的直接父进程号（无法获取时返回 `0`）。
pub fn current_parent_pid() -> u32 {
    platform::current_parent_pid()
}
