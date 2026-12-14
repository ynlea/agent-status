use std::path::PathBuf;

use thiserror::Error;

#[derive(Debug, Error)]
pub enum SysError {
    #[error("I/O 操作失败 ({context}): {source}")]
    Io {
        context: &'static str,
        #[source]
        source: std::io::Error,
    },

    #[error("检测到符号链接循环引用: {0}")]
    SymlinkLoop(PathBuf),

    #[error("符号链接跳转层数超过安全上限 ({max_hops}): {path}")]
    SymlinkDepthExceeded { path: PathBuf, max_hops: usize },

    #[error("原子写入目标路径不能是目录: {0}")]
    TargetIsDirectory(PathBuf),

    #[error("无法在同目录分配唯一临时文件: {0}")]
    TempFileExhausted(PathBuf),

    #[error("跨进程文件锁已被其他进程持有: {0}")]
    LockContended(PathBuf),

    #[error("无效的可执行文件路径")]
    InvalidExecutablePath,
}
