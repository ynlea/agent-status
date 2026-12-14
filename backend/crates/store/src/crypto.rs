//! RFC 5869 `HKDF-SHA256` 主密钥派生、`AES-256-GCM` 域分离加解密与安全脱敏工具。

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use hkdf::Hkdf;
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::{Digest, Sha256};

use crate::StoreError;

pub const ENC_VERSION_V1: i64 = 1;
pub const MCP_ENTRY_PREFIX: &str = "qy_ent_";
pub const PAIRING_TOKEN_PREFIX: &str = "pt_";

pub const HKDF_SALT: &[u8] = b"agent-status:mcp-secrets:v1";
pub const HKDF_INFO: &[u8] = b"aes-256-gcm-master-key";

const KNOWN_SECRET_PREFIXES: [&str; 8] = [
    "github_pat_",
    "qy_ent_",
    "xoxb-",
    "xoxp-",
    "AIza",
    "ghp_",
    "gho_",
    "sk-",
];

/// 按 RFC 5869 HKDF-SHA256 从输入密钥材料派生 32 字节 AES-256 主密钥，与 Go 侧字节级完全一致。
pub fn derive_master_key(ikm: &str) -> Result<[u8; 32], StoreError> {
    if ikm.trim().is_empty() {
        return Err(StoreError::SecretKeyMissing);
    }
    let hk = Hkdf::<Sha256>::new(Some(HKDF_SALT), ikm.as_bytes());
    let mut okm = [0_u8; 32];
    hk.expand(HKDF_INFO, &mut okm)
        .map_err(|e| StoreError::Crypto(format!("hkdf expand failed: {e}")))?;
    Ok(okm)
}

/// 使用 AES-256-GCM 绑定域分离 AAD 加密明文，每次写入生成全新 12 字节随机 Nonce。
pub fn encrypt_secret(
    master_key: &[u8; 32],
    aad: &str,
    plaintext: &str,
) -> Result<(String, String), StoreError> {
    let cipher = Aes256Gcm::new_from_slice(master_key)
        .map_err(|e| StoreError::Crypto(format!("init aes-256-gcm failed: {e}")))?;
    let mut nonce_bytes = [0_u8; 12];
    OsRng.fill_bytes(&mut nonce_bytes);
    let nonce = Nonce::from_slice(&nonce_bytes);
    let ct = cipher
        .encrypt(
            nonce,
            Payload {
                msg: plaintext.as_bytes(),
                aad: aad.as_bytes(),
            },
        )
        .map_err(|e| StoreError::Crypto(format!("encrypt secret failed: {e}")))?;
    Ok((STANDARD.encode(nonce_bytes), STANDARD.encode(ct)))
}

/// 校验 AES-256-GCM 标签与域分离 AAD 后还原明文。
pub fn decrypt_secret(
    master_key: &[u8; 32],
    aad: &str,
    nonce_b64: &str,
    ciphertext_b64: &str,
) -> Result<String, StoreError> {
    let nonce_bytes = STANDARD
        .decode(nonce_b64.trim())
        .map_err(|e| StoreError::Crypto(format!("decode nonce failed: {e}")))?;
    if nonce_bytes.len() != 12 {
        return Err(StoreError::Crypto(format!(
            "invalid nonce length: {}",
            nonce_bytes.len()
        )));
    }
    let ct_bytes = STANDARD
        .decode(ciphertext_b64.trim())
        .map_err(|e| StoreError::Crypto(format!("decode ciphertext failed: {e}")))?;
    let cipher = Aes256Gcm::new_from_slice(master_key)
        .map_err(|e| StoreError::Crypto(format!("init aes-256-gcm failed: {e}")))?;
    let plain = cipher
        .decrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload {
                msg: &ct_bytes,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|e| StoreError::Crypto(format!("decrypt secret failed: {e}")))?;
    String::from_utf8(plain)
        .map_err(|e| StoreError::Crypto(format!("decrypted plaintext invalid utf8: {e}")))
}

pub fn mcp_secret_aad(scope: &str, name: &str) -> String {
    format!("mcp_secret:{scope}:{name}")
}

pub fn mcp_entry_token_aad(token_id: &str) -> String {
    format!("mcp_entry_token:{token_id}")
}

pub fn skill_source_token_aad(source_id: &str) -> String {
    format!("skill_source_token:{source_id}")
}

/// 生成符合契约的不可逆脱敏提示字符串，绝不暴露中间明文。
pub fn mask_secret(plain: &str) -> String {
    let trimmed = plain.trim();
    let chars: Vec<char> = trimmed.chars().collect();
    let n = chars.len();
    if n <= 4 {
        return String::from("····");
    }
    if n <= 10 {
        let last2: String = chars.iter().skip(n.saturating_sub(2)).collect();
        return format!("···{last2}");
    }
    let last4: String = chars.iter().skip(n.saturating_sub(4)).collect();
    for prefix in KNOWN_SECRET_PREFIXES {
        let plen = prefix.chars().count();
        if trimmed.starts_with(prefix) && n > plen + 4 {
            return format!("{prefix}···{last4}");
        }
    }
    let first2: String = chars.iter().take(2).collect();
    format!("{first2}···{last4}")
}

pub fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hex::encode(hasher.finalize())
}

/// 生成 128-bit 熵入口令牌（`qy_ent_<32hex>`）及其 SHA-256 哈希与脱敏后缀。
pub fn generate_mcp_entry_token() -> (String, String, String) {
    let mut bytes = [0_u8; 16];
    OsRng.fill_bytes(&mut bytes);
    let hex_part = hex::encode(bytes);
    let raw_token = format!("{MCP_ENTRY_PREFIX}{hex_part}");
    let token_hash = sha256_hex(raw_token.as_bytes());
    let suffix = hex_part
        .get(hex_part.len().saturating_sub(4)..)
        .unwrap_or(&hex_part);
    let token_suffix = format!("···{suffix}");
    (raw_token, token_hash, token_suffix)
}

pub fn new_mcp_entry_token_id() -> String {
    let mut bytes = [0_u8; 8];
    OsRng.fill_bytes(&mut bytes);
    format!("tok_{}", hex::encode(bytes))
}

pub fn new_skill_source_id() -> String {
    let mut bytes = [0_u8; 8];
    OsRng.fill_bytes(&mut bytes);
    format!("src_{}", hex::encode(bytes))
}

pub fn new_command_id() -> String {
    let mut bytes = [0_u8; 16];
    OsRng.fill_bytes(&mut bytes);
    format!("cmd-{}", hex::encode(bytes))
}

pub fn new_machine_id() -> String {
    let mut bytes = [0_u8; 8];
    OsRng.fill_bytes(&mut bytes);
    format!("m_{}", hex::encode(bytes))
}

/// 生成 192-bit 熵一次性设备配对令牌（`pt_<base64url>`）及其 SHA-256 哈希。
pub fn generate_pairing_token() -> (String, String) {
    let mut bytes = [0_u8; 24];
    OsRng.fill_bytes(&mut bytes);
    let raw = format!("{PAIRING_TOKEN_PREFIX}{}", URL_SAFE_NO_PAD.encode(bytes));
    let hash = sha256_hex(raw.as_bytes());
    (raw, hash)
}
