/// Windows PowerShell 5.1 需要显式 UTF-8 BOM 才能正确解析含中文输出的 `.ps1` 安装脚本。
pub const UTF8_BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];

/// 编译期直接嵌入仓库权威 `scripts/install.sh`，确保单二进制与仓库脚本永远一致。
pub const INSTALL_SH_BYTES: &[u8] = include_bytes!("../../../../scripts/install.sh");

/// 编译期直接嵌入仓库权威 `scripts/install.ps1`（源文件本身已带 UTF-8 BOM）。
pub const INSTALL_PS1_BYTES: &[u8] = include_bytes!("../../../../scripts/install.ps1");

/// 返回 Linux 一键安装与配对脚本字节切片。
pub fn install_sh_bytes() -> &'static [u8] {
    INSTALL_SH_BYTES
}

/// 返回强制带 UTF-8 BOM（`\xEF\xBB\xBF`）的 Windows PowerShell 安装脚本字节序列。
pub fn install_ps1_with_bom() -> Vec<u8> {
    if INSTALL_PS1_BYTES.starts_with(&UTF8_BOM) {
        return INSTALL_PS1_BYTES.to_vec();
    }
    let mut out = Vec::with_capacity(UTF8_BOM.len() + INSTALL_PS1_BYTES.len());
    out.extend_from_slice(&UTF8_BOM);
    out.extend_from_slice(INSTALL_PS1_BYTES);
    out
}

/// 构造 Linux / Windows 设备的安全转义一次性配对安装命令。
pub fn build_pairing_commands(base_url: &str, token: &str) -> (String, String) {
    let clean_base = base_url.trim().trim_end_matches('/');
    let install_sh = format!("{clean_base}/api/v2/install.sh");
    let sh_quote = |s: &str| format!("'{}'", s.replace('\'', "'\"'\"'"));
    let ps_quote = |s: &str| format!("'{}'", s.replace('\'', "''"));

    let linux_cmd = format!(
        "curl -fsSL {} | bash -s -- --server {} --pair-token {} --from-server",
        sh_quote(&install_sh),
        sh_quote(clean_base),
        sh_quote(token),
    );
    let windows_cmd = format!(
        "$s={}; irm \"$s/api/v2/install.ps1\" -OutFile \"$env:TEMP\\qy-install.ps1\"; & \"$env:TEMP\\qy-install.ps1\" -Server $s -PairToken {} -FromServer",
        ps_quote(clean_base),
        ps_quote(token),
    );
    (linux_cmd, windows_cmd)
}

#[cfg(test)]
mod tests {
    use super::{install_ps1_with_bom, install_sh_bytes, UTF8_BOM};

    #[test]
    fn embedded_install_scripts_are_valid_and_ps1_starts_with_bom() {
        let sh = install_sh_bytes();
        assert!(sh.starts_with(b"#!/"));

        let ps1 = install_ps1_with_bom();
        assert!(ps1.starts_with(&UTF8_BOM));
        assert!(!ps1.get(3..).unwrap_or_default().starts_with(&UTF8_BOM));
    }
}
