//! 会话标题与状态摘要隐私脱敏工具：严格保持单行 48 字符上限与中日韩提示词优先策略。

use core_types::common::{is_generic_status_message, short_summary, DEFAULT_SUMMARY_CHARS};

/// 当新消息为空或仅包含泛化事件令牌（如 `stopped` / `function_call:bash`）时保留已有任务摘要。
pub fn prefer_message(prev: &str, next: &str) -> String {
    let prev_trimmed = prev.trim();
    let next_trimmed = next.trim();
    if next_trimmed.is_empty() {
        return prev_trimmed.to_owned();
    }
    if !prev_trimmed.is_empty() && is_generic_status_message(next_trimmed) {
        return prev_trimmed.to_owned();
    }
    short_summary(next_trimmed, DEFAULT_SUMMARY_CHARS)
}

/// 剥离宿主包装标签（如 `<USER_REQUEST>` 与 `<ADDITIONAL_METADATA>`）并过滤系统内部指令消息。
pub fn extract_user_request_text(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }

    let mut working = trimmed;
    if let Some(start_idx) = working.find("<USER_REQUEST>") {
        let after_tag = working.get(start_idx + "<USER_REQUEST>".len()..).unwrap_or("");
        working = match after_tag.find("</USER_REQUEST>") {
            Some(end_idx) => after_tag.get(..end_idx).unwrap_or(after_tag),
            None => after_tag,
        }
        .trim();
    }

    if let Some(meta_idx) = working.find("<ADDITIONAL_METADATA>") {
        working = working.get(..meta_idx).unwrap_or("").trim();
    }

    if working.starts_with("<SYSTEM_MESSAGE>")
        || working.starts_with("<command-")
        || working.starts_with("<local-command-")
    {
        return String::new();
    }

    working.to_owned()
}

/// 判断字符串是否包含 Unicode 汉字（Han）字符。
pub fn has_cjk(text: &str) -> bool {
    text.chars().any(is_han_char)
}

const fn is_han_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x20000..=0x2A6DF
            | 0x2A700..=0x2B73F
            | 0x2B740..=0x2B81F
            | 0x2B820..=0x2CEAF
            | 0x2CEB0..=0x2EBEF
            | 0x30000..=0x3134F
    )
}

/// 提取用户请求正文并截断为安全的单行标题候选。
pub fn clean_session_title_candidate(raw: &str, max_runes: usize) -> String {
    let extracted = extract_user_request_text(raw);
    short_summary(&extracted, max_runes)
}

/// 在自动生成标题与首条用户提示词之间择优：中文会话避免被纯英文自动标题覆盖。
pub fn choose_preferred_session_title(
    auto_title: &str,
    first_user_prompt: &str,
    max_runes: usize,
) -> String {
    let limit = if max_runes == 0 {
        DEFAULT_SUMMARY_CHARS
    } else {
        max_runes
    };
    let auto_clean = clean_session_title_candidate(auto_title, limit);
    let prompt_clean = clean_session_title_candidate(first_user_prompt, limit);
    if auto_clean.is_empty() {
        return prompt_clean;
    }
    if prompt_clean.is_empty() {
        return auto_clean;
    }
    if !has_cjk(&auto_clean) && has_cjk(&prompt_clean) {
        return prompt_clean;
    }
    auto_clean
}

#[cfg(test)]
mod tests {
    use super::{
        choose_preferred_session_title, clean_session_title_candidate, extract_user_request_text,
        has_cjk, prefer_message,
    };

    #[test]
    fn user_request_extraction_and_cjk_title_preference() {
        let wrapped = "<SYSTEM_MESSAGE>ignored</SYSTEM_MESSAGE>\n<USER_REQUEST>\n帮我重构状态引擎并补齐测试\n第二行不应泄露\n</USER_REQUEST>\n<ADDITIONAL_METADATA>secret</ADDITIONAL_METADATA>";
        assert_eq!(
            extract_user_request_text(wrapped),
            "帮我重构状态引擎并补齐测试\n第二行不应泄露"
        );
        assert_eq!(
            clean_session_title_candidate(wrapped, 48),
            "帮我重构状态引擎并补齐测试"
        );
        assert_eq!(extract_user_request_text("<SYSTEM_MESSAGE>boot"), "");
        assert_eq!(extract_user_request_text("<command-name>/clear"), "");

        assert!(has_cjk("重构通知栏"));
        assert!(!has_cjk("Refactor status bar"));
        assert_eq!(
            choose_preferred_session_title("Refactor status bar", "重构通知栏状态徽标", 48),
            "重构通知栏状态徽标"
        );
        assert_eq!(
            choose_preferred_session_title("通知栏状态重构", "帮我重构通知栏", 48),
            "通知栏状态重构"
        );
        assert_eq!(
            prefer_message("重构通知栏", "function_call:bash"),
            "重构通知栏"
        );
    }
}
