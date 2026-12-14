//! 30 代理预设路径、跨环境（原生/Orca/WSL/项目）目标发现、白名单路径安全防护与滚动快照管理。

pub mod discovery;
pub mod env;
pub mod path_safety;
pub mod presets;
pub mod snapshots;
