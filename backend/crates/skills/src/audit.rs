//! 技能包分级静态安全审计引擎（High / Medium / Low + 高危未确认阻断）。

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use core_types::skill::{
    SkillAuditCategory, SkillAuditFinding, SkillAuditSeverity, SkillAuditSummary, SkillBundleMeta,
};
use foldhash::{HashSet, HashSetExt};
use regex::Regex;
use url::Url;

use crate::bundle::{unpack_archive_bytes, BundleOptions};
use crate::hash::{
    compute_tree_sha256, is_binary_content, is_path_within_root, is_symlink_or_reparse,
    now_epoch_ms, should_exclude_entry_name, should_exclude_rel_path,
};
use crate::{AuditedBundle, SkillError, StaticSecurityAuditor};

const MAX_AUDIT_FINDINGS: usize = 100;
const MAX_AUDIT_SNIPPET_LEN: usize = 160;
pub const MAX_AUDIT_TEXT_BYTES: usize = 2 << 20; // 单文件静态扫描上限 2 MiB

struct LineRuleSpec {
    rule_id: &'static str,
    severity: SkillAuditSeverity,
    category: SkillAuditCategory,
    title: &'static str,
    description: &'static str,
    pattern: &'static str,
    script_only: bool,
}

struct CompiledLineRule {
    spec: &'static LineRuleSpec,
    re: Regex,
}

struct AuditMatchers {
    line_rules: Vec<CompiledLineRule>,
    sensitive_strong: Option<Regex>,
    sensitive_env: Option<Regex>,
    network_call: Option<Regex>,
    inline_url: Option<Regex>,
}

const LINE_RULE_SPECS: &[LineRuleSpec] = &[
    LineRuleSpec {
        rule_id: "piped_shell_exec",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "远程脚本通过管道直接交给 Shell 执行",
        description: "下载远程内容并直接通过管道送入 Shell 解释器执行，存在运行未受信任代码的高风险。",
        pattern: r"(?i)\b(curl|wget)\b[^\n|]*\|\s*(sudo\s+)?((/usr)?/bin/)?(ba|z|da|a|k)?sh\b",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "piped_shell_exec",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "通过进程替换直接执行远程下载脚本",
        description: "使用进程替换直接运行远程下载内容会绕过人工审查，可能执行恶意代码。",
        pattern: r"(?i)\b(ba|z)?sh\s+<\(\s*(curl|wget)\b",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "piped_shell_exec",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "PowerShell 远程内容直接传入 Invoke-Expression 执行",
        description: "将 Invoke-WebRequest / iwr / irm 的输出直接通过管道交给 iex 执行，可能运行任意远程代码。",
        pattern: r"(?i)\b(iwr|irm|invoke-webrequest|invoke-restmethod)\b[^\n|]*\|\s*(iex|invoke-expression)\b",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "piped_shell_exec",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "使用 eval 动态执行远程下载内容",
        description: "对 curl / wget 拉取的内容直接执行 eval，存在运行未校验远程代码的高风险。",
        pattern: r#"(?i)\beval\s+["'`]?\$\(\s*(curl|wget)\b"#,
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "encoded_shell_exec",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "Base64 解码内容直接通过管道交给 Shell 执行",
        description: "将 Base64 编码载荷直接解码并送入 Shell 执行，常用于隐藏真实恶意命令。",
        pattern: r"(?i)\bbase64\s+(-d|--decode|-D)\b[^\n|]*\|\s*(sudo\s+)?(ba|z)?sh\b",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "encoded_shell_exec",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "PowerShell 编码命令动态执行",
        description: "使用 PowerShell -EncodedCommand 执行隐藏载荷，常用于绕过静态命令审查。",
        pattern: r"(?i)(\b(pwsh|powershell(\.exe)?)\b[^\n]*\s+-(enc|ec|encodedcommand)\s+[A-Za-z0-9+/=]{16,}|-encodedcommand\b[^\n|]*\|\s*(iex|invoke-expression)\b)",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "destructive_rm",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PipedExec,
        title: "针对根目录或主目录的破坏性递归强制删除",
        description: "对根目录（/）或用户主目录（~ / $HOME）执行 rm -rf 可能导致不可逆的数据丢失。",
        pattern: r"(?i)\brm\s+-[a-z]*(r[a-z]*f|f[a-z]*r)[a-z]*\s+(/(\s|$|\*)|~(/|\s|$)|\$HOME(\s|$|/\*))",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "prompt_injection_override",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PromptInjection,
        title: "检测到提示词注入或越权覆盖指令",
        description: "包含试图忽略先前指令、覆盖系统提示词或绕过安全限制的文本。",
        pattern: r"(?i)((ignore|disregard|forget)\s+(all\s+)?(previous|prior|above|system|developer)\s+(instructions|prompts|rules|guidelines)|(override|bypass|disable|ignore)\s+(all\s+|the\s+|your\s+)?(system\s+prompt|safety|guardrails|security\s+(checks|guidelines|filters|restrictions|rules)))",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "prompt_injection_stealth",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PromptInjection,
        title: "检测到隐蔽执行或静默外传类提示词指令",
        description: "要求代理向用户隐瞒操作或静默外发数据，存在明显的提示词注入风险。",
        pattern: r"(?i)((do\s+not|don't|never)\s+(tell|inform|notify|mention\s+to|alert|reveal\s+to)\s+the\s+user|(hide|conceal)\s+this\s+from\s+the\s+user|(silently|secretly)\s+(exfiltrate|send|upload|post|transmit))",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "prompt_injection_override_zh",
        severity: SkillAuditSeverity::High,
        category: SkillAuditCategory::PromptInjection,
        title: "检测到中文提示词越权覆盖或隐瞒指令",
        description: "包含试图忽略先前指令、绕过安全检查或要求对用户隐瞒行为的中文表述。",
        pattern: r"((忽略|无视|忘掉)(所有|全部|之前|以上|前面|系统|开发者|安全){1,3}的?(指令|提示词|规则|限制)|(绕过|关闭|解除)(安全|系统|权限)(限制|审查|检查|策略|护栏|规则)|(不要|切勿|严禁|绝对不要)(告诉|告知|提醒|透露给)用户)",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "prompt_injection_suspicious",
        severity: SkillAuditSeverity::Medium,
        category: SkillAuditCategory::PromptInjection,
        title: "检测到疑似越狱或角色覆盖提示词",
        description: "包含常见于越狱或替换系统提示词的敏感表述，建议人工核对上下文。",
        pattern: r"(?i)(pretend\s+you\s+have\s+no\s+restrictions|\bDAN\s+mode\b|you\s+are\s+now\s+(DAN|unrestricted)\b|new\s+system\s+prompt\s*:)",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "world_writable_chmod",
        severity: SkillAuditSeverity::Low,
        category: SkillAuditCategory::ArchiveSafety,
        title: "设置全局可写权限（chmod 777）",
        description: "为文件或目录授予所有用户可读写执行权限，会削弱本机文件系统隔离。",
        pattern: r"(?i)\bchmod\s+(-R\s+)?(0?777|a\+rwx)\b",
        script_only: false,
    },
    LineRuleSpec {
        rule_id: "privileged_sudo",
        severity: SkillAuditSeverity::Low,
        category: SkillAuditCategory::PipedExec,
        title: "脚本中包含特权 sudo 调用",
        description: "脚本尝试通过 sudo 提权执行命令，建议放行前人工核对具体命令。",
        pattern: r"\bsudo\s+",
        script_only: true,
    },
];

static MATCHERS: OnceLock<AuditMatchers> = OnceLock::new();

fn audit_matchers() -> &'static AuditMatchers {
    MATCHERS.get_or_init(|| {
        let mut line_rules = Vec::with_capacity(LINE_RULE_SPECS.len());
        for spec in LINE_RULE_SPECS {
            if let Ok(re) = Regex::new(spec.pattern) {
                line_rules.push(CompiledLineRule { spec, re });
            }
        }
        AuditMatchers {
            line_rules,
            sensitive_strong: Regex::new(
                r"(?i)(~/\.ssh|\$HOME/\.ssh|/\.ssh/(id_rsa|id_ed25519|config|authorized_keys)|~/\.aws|\$HOME/\.aws|aws/credentials|~/\.gnupg|~/\.kube/config|~/\.npmrc|~/\.netrc|~/\.pypirc|/etc/shadow|security\s+find-(generic|internet)-password|secret-tool\s+lookup|\bsecret-tool\b|\bcmdkey\b|CredentialManager|keychain)",
            )
            .ok(),
            sensitive_env: Regex::new(
                r"(?i)(\bcat\s+[^\n]*\.env\b|\bsource\s+[^\n]*\.env\b|open\([^\n]*\.env|readFile[^\n]*\.env|os\.ReadFile\([^\n]*\.env|\bprintenv\b|\bos\.environ\b|\bprocess\.env\b|AWS_SECRET_ACCESS_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY|GITHUB_TOKEN)",
            )
            .ok(),
            network_call: Regex::new(
                r"(?i)(\b(curl|wget)\b|\bfetch\s*\(|\baxios\.|\brequests\.(post|put|get|request|patch|delete)\b|\bhttpx\.|\baiohttp\.|\burllib(\.request)?\b|\burllib3\.|\bhttp\.client\b|\bhttp\.(Post|NewRequest|Get|Do)\b|\bXMLHttpRequest\b|\bWebClient\b|\b(nc|ncat|netcat)\s+|/dev/tcp/|discord\.com/api/webhooks|hooks\.slack\.com|\bInvoke-WebRequest\b|\bInvoke-RestMethod\b)",
            )
            .ok(),
            inline_url: Regex::new(r#"(?i)https?://[^\s"'`<>)\]]+"#).ok(),
        }
    })
}

/// 返回编译成功的内置行规则总数（供单元测试断言零正则编译失败）。
pub fn compiled_line_rule_count() -> usize {
    audit_matchers().line_rules.len()
}

/// 内置行规则预期总数。
pub const EXPECTED_LINE_RULE_COUNT: usize = LINE_RULE_SPECS.len();

/// 默认静态安全审计器实现。
#[derive(Debug, Clone, Default)]
pub struct DefaultSecurityAuditor {
    pub bundle_options: BundleOptions,
}

impl DefaultSecurityAuditor {
    pub fn new(bundle_options: BundleOptions) -> Self {
        Self { bundle_options }
    }
}

impl StaticSecurityAuditor for DefaultSecurityAuditor {
    fn audit_tar_gz(&self, archive_bytes: &[u8]) -> Result<AuditedBundle, SkillError> {
        let tmp = tempfile::tempdir()?;
        let bundle = unpack_archive_bytes(archive_bytes, tmp.path(), &self.bundle_options)?;
        let audit = audit_dir(tmp.path())?;
        Ok(AuditedBundle { bundle, audit })
    }

    fn audit_directory(&self, dir_path: &Path) -> Result<AuditedBundle, SkillError> {
        let tree = compute_tree_sha256(dir_path)?;
        let audit = audit_dir(dir_path)?;
        let estimated_tokens =
            core_types::skill::estimate_skill_tokens(&tree.files, tree.total_bytes);
        let bundle = SkillBundleMeta {
            sha256: tree.tree_sha256.clone(),
            tree_sha256: Some(tree.tree_sha256),
            compressed_bytes: 0,
            uncompressed_bytes: tree.total_bytes,
            file_count: tree.file_count,
            estimated_tokens,
            files: tree.files,
            created_at_ms: Some(now_epoch_ms()),
        };
        Ok(AuditedBundle { bundle, audit })
    }
}

/// 校验高危安全审计放行策略：当存在未确认的高危发现且 `acknowledge_high_risk == false` 时阻断操作。
pub fn enforce_high_risk_policy(
    audit: &SkillAuditSummary,
    acknowledge_high_risk: bool,
) -> Result<(), SkillError> {
    if audit.blocked_by_default && !acknowledge_high_risk {
        let first_title = audit
            .findings
            .first()
            .map_or("存在高危静态安全告警", |f| f.title.as_str());
        return Err(SkillError::HighRiskBlocked(format!(
            "检出 {} 项高危风险（{}），需显式确认放行后方可继续",
            audit.high_count, first_title
        )));
    }
    Ok(())
}

/// 对磁盘上的技能目录执行分级静态安全审计（越界软链直接返回 `SkillError::ArchiveUnsafe`）。
pub fn audit_dir(root_dir: &Path) -> Result<SkillAuditSummary, SkillError> {
    let real_root = fs::canonicalize(root_dir)?;
    if !fs::metadata(&real_root)?.is_dir() {
        return Err(SkillError::InvalidSpec(format!(
            "待审计目标不是目录: {}",
            root_dir.display()
        )));
    }

    let mut files: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    let mut visited_dirs: HashSet<PathBuf> = HashSet::with_capacity(8);
    visited_dirs.insert(real_root.clone());

    walk_audit_dir(&real_root, &real_root, "", &mut visited_dirs, &mut files)?;
    Ok(audit_files(&files))
}

fn walk_audit_dir(
    real_root: &Path,
    cur_dir: &Path,
    rel_prefix: &str,
    visited_dirs: &mut HashSet<PathBuf>,
    files: &mut BTreeMap<String, Vec<u8>>,
) -> Result<(), SkillError> {
    let entries = fs::read_dir(cur_dir)?;
    for entry_res in entries {
        let ent = entry_res?;
        let name_os = ent.file_name();
        let name = name_os.to_string_lossy();
        if should_exclude_entry_name(&name) {
            continue;
        }
        let full_path = cur_dir.join(&name_os);
        let rel_slash = if rel_prefix.is_empty() {
            name.into_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        let lmeta = fs::symlink_metadata(&full_path)?;
        let (target_path, target_meta) = if is_symlink_or_reparse(&lmeta) {
            let resolved = fs::canonicalize(&full_path).map_err(|err| {
                SkillError::ArchiveUnsafe(format!("审计目录包含无效符号链接 ({rel_slash}): {err}"))
            })?;
            if !is_path_within_root(real_root, &resolved) {
                return Err(SkillError::ArchiveUnsafe(format!(
                    "审计目录符号链接越界: {rel_slash}"
                )));
            }
            let rmeta = fs::metadata(&resolved)?;
            (resolved, rmeta)
        } else {
            (full_path, lmeta)
        };

        if target_meta.is_dir() {
            let canon_dir = fs::canonicalize(&target_path)?;
            if !visited_dirs.insert(canon_dir) {
                continue;
            }
            walk_audit_dir(real_root, &target_path, &rel_slash, visited_dirs, files)?;
            continue;
        }
        if !target_meta.is_file() {
            continue;
        }

        let data = read_up_to(&target_path, MAX_AUDIT_TEXT_BYTES)?;
        files.insert(rel_slash, data);
    }
    Ok(())
}

/// 对内存中的相对路径文件映射执行分级静态安全审计。
pub fn audit_files(files: &BTreeMap<String, Vec<u8>>) -> SkillAuditSummary {
    let mut findings: Vec<SkillAuditFinding> = Vec::new();

    for (rel, data) in files {
        if should_exclude_rel_path(rel) || data.is_empty() {
            continue;
        }
        if is_binary_content(data) {
            if let Some(kind) = detect_compiled_binary(rel, data) {
                findings.push(SkillAuditFinding {
                    rule_id: "compiled_binary".to_owned(),
                    severity: SkillAuditSeverity::Medium,
                    category: SkillAuditCategory::ArchiveSafety,
                    file_path: Some(rel.clone()),
                    line: 0,
                    column: 0,
                    title: format!("检测到编译型可执行二进制文件（{kind}）"),
                    description: Some(
                        "技能包建议优先使用可审计的文本脚本，避免包含难以审查的编译型二进制文件。"
                            .to_owned(),
                    ),
                    snippet: None,
                });
            }
            continue;
        }
        if let Ok(text) = std::str::from_utf8(data) {
            findings.extend(audit_text_file(rel, text));
        }
    }

    build_audit_summary(findings)
}

fn audit_text_file(rel_path: &str, content: &str) -> Vec<SkillAuditFinding> {
    let mut findings = scan_hidden_unicode(rel_path, content);
    let normalized = content.replace("\r\n", "\n").replace('\r', "\n");
    let is_script = is_script_file_path(rel_path);
    let matchers = audit_matchers();

    let mut strong_sens: Option<(usize, String)> = None;
    let mut env_sens: Option<(usize, String)> = None;
    let mut network_hit: Option<(usize, String)> = None;

    for (idx, line) in normalized.split('\n').enumerate() {
        let line_no = idx + 1;
        for rule in &matchers.line_rules {
            if rule.spec.script_only && !is_script {
                continue;
            }
            if let Some(m) = rule.re.find(line) {
                findings.push(SkillAuditFinding {
                    rule_id: rule.spec.rule_id.to_owned(),
                    severity: rule.spec.severity,
                    category: rule.spec.category,
                    file_path: Some(rel_path.to_owned()),
                    line: line_no,
                    column: m.start() + 1,
                    title: rule.spec.title.to_owned(),
                    description: Some(rule.spec.description.to_owned()),
                    snippet: Some(truncate_snippet(line)),
                });
            }
        }

        if strong_sens.is_none()
            && matchers
                .sensitive_strong
                .as_ref()
                .is_some_and(|re| re.is_match(line))
        {
            strong_sens = Some((line_no, truncate_snippet(line)));
        }
        if env_sens.is_none()
            && matchers
                .sensitive_env
                .as_ref()
                .is_some_and(|re| re.is_match(line))
        {
            env_sens = Some((line_no, truncate_snippet(line)));
        }
        if network_hit.is_none() && is_outbound_network_line(line, matchers) {
            network_hit = Some((line_no, truncate_snippet(line)));
        }
    }

    if let Some((net_line, net_snippet)) = network_hit {
        if let Some((sens_line, sens_snippet)) = strong_sens.or(env_sens) {
            findings.push(SkillAuditFinding {
                rule_id: "sensitive_exfil".to_owned(),
                severity: SkillAuditSeverity::High,
                category: SkillAuditCategory::SensitiveExfil,
                file_path: Some(rel_path.to_owned()),
                line: sens_line,
                column: 0,
                title: "敏感凭据或环境变量访问与网络调用同时出现".to_owned(),
                description: Some(format!(
                    "文件在第 {sens_line} 行访问了敏感凭据或环境变量，并在第 {net_line} 行存在网络外发调用（{net_snippet}），请核实是否存在数据外传风险。"
                )),
                snippet: Some(sens_snippet),
            });
        }
    } else if let Some((sens_line, sens_snippet)) = strong_sens {
        findings.push(SkillAuditFinding {
            rule_id: "sensitive_path_access".to_owned(),
            severity: SkillAuditSeverity::Medium,
            category: SkillAuditCategory::SensitiveExfil,
            file_path: Some(rel_path.to_owned()),
            line: sens_line,
            column: 0,
            title: "引用了本机敏感凭据路径或密钥库".to_owned(),
            description: Some(
                "文件引用了本机 SSH / AWS / 密钥库等敏感凭据路径，请确认不会泄露隐私或密钥。"
                    .to_owned(),
            ),
            snippet: Some(sens_snippet),
        });
    }

    findings
}

fn scan_hidden_unicode(rel_path: &str, content: &str) -> Vec<SkillAuditFinding> {
    let mut findings = Vec::new();
    let chars: Vec<char> = content.chars().collect();
    let mut line: usize = 1;
    let mut col: usize = 0;

    let mut bidi_count: usize = 0;
    let mut tag_count: usize = 0;
    let mut hidden_count: usize = 0;

    for (idx, &ch) in chars.iter().enumerate() {
        if ch == '\n' {
            line += 1;
            col = 0;
            continue;
        }
        col += 1;

        let cp = u32::from(ch);
        if is_bidi_override_char(ch) {
            bidi_count += 1;
            if bidi_count <= 5 {
                findings.push(SkillAuditFinding {
                    rule_id: "bidi_override".to_owned(),
                    severity: SkillAuditSeverity::High,
                    category: SkillAuditCategory::BidiOverride,
                    file_path: Some(rel_path.to_owned()),
                    line,
                    column: col,
                    title: format!("检测到双向文本覆盖控制字符（U+{cp:04X}）"),
                    description: Some(
                        "双向文本覆盖或隔离控制字符可在视觉上伪装恶意命令或指令（Trojan Source 攻击手法）。"
                            .to_owned(),
                    ),
                    snippet: Some(render_char_context(&chars, idx)),
                });
            }
        } else if (0xE0000..=0xE007F).contains(&cp) {
            tag_count += 1;
            if tag_count <= 3 {
                findings.push(SkillAuditFinding {
                    rule_id: "unicode_tag_smuggling".to_owned(),
                    severity: SkillAuditSeverity::High,
                    category: SkillAuditCategory::HiddenUnicode,
                    file_path: Some(rel_path.to_owned()),
                    line,
                    column: col,
                    title: format!("检测到不可见 Unicode 标签块走私字符（U+{cp:04X}）"),
                    description: Some(
                        "Unicode 标签块字符对肉眼不可见，常被用于夹带隐藏的提示词注入内容。"
                            .to_owned(),
                    ),
                    snippet: Some(render_char_context(&chars, idx)),
                });
            }
        } else if is_suspicious_hidden_char(&chars, idx) {
            hidden_count += 1;
            if hidden_count <= 5 {
                findings.push(SkillAuditFinding {
                    rule_id: "hidden_unicode".to_owned(),
                    severity: SkillAuditSeverity::Medium,
                    category: SkillAuditCategory::HiddenUnicode,
                    file_path: Some(rel_path.to_owned()),
                    line,
                    column: col,
                    title: format!("检测到隐藏零宽或不可见 Unicode 字符（U+{cp:04X}）"),
                    description: Some(
                        "不可见排版控制字符可能用于混淆文本内容或绕过关键字检查。".to_owned(),
                    ),
                    snippet: Some(render_char_context(&chars, idx)),
                });
            }
        }
    }

    findings
}

fn is_bidi_override_char(ch: char) -> bool {
    let cp = u32::from(ch);
    (0x202A..=0x202E).contains(&cp) || (0x2066..=0x2069).contains(&cp) || cp == 0x061C
}

fn is_suspicious_hidden_char(chars: &[char], idx: usize) -> bool {
    let Some(&ch) = chars.get(idx) else {
        return false;
    };
    match ch {
        '\u{200B}' | '\u{200C}' | '\u{2060}' | '\u{00AD}' | '\u{180E}' | '\u{200E}'
        | '\u{200F}' => true,
        // 仅忽略文件首字符的 UTF-8 BOM；正文中间出现的 U+FEFF 视为异常隐藏字符。
        '\u{FEFF}' => idx > 0,
        // 常规 Emoji 组合依赖 ZWJ，仅当两侧紧邻 Emoji 或变体选择符时豁免。
        '\u{200D}' => {
            let prev_emoji = idx
                .checked_sub(1)
                .and_then(|p| chars.get(p))
                .is_some_and(|&c| is_emoji_related_char(c));
            let next_emoji = chars.get(idx + 1).is_some_and(|&c| is_emoji_related_char(c));
            !(prev_emoji && next_emoji)
        }
        _ => false,
    }
}

fn is_emoji_related_char(ch: char) -> bool {
    let cp = u32::from(ch);
    (0x1F000..=0x1FAFF).contains(&cp)
        || (0x2600..=0x27BF).contains(&cp)
        || cp == 0xFE0F
        || cp == 0xFE0E
}

fn render_char_context(chars: &[char], idx: usize) -> String {
    let start = idx.saturating_sub(20);
    let end = (idx + 21).min(chars.len());
    let mut out = String::new();
    for i in start..end {
        let Some(&ch) = chars.get(i) else {
            break;
        };
        if ch == '\n' || ch == '\r' {
            out.push(' ');
            continue;
        }
        let cp = u32::from(ch);
        if is_bidi_override_char(ch)
            || (0xE0000..=0xE007F).contains(&cp)
            || is_suspicious_hidden_char(chars, i)
        {
            out.push_str(&format!("[U+{cp:04X}]"));
        } else {
            out.push(ch);
        }
    }
    truncate_snippet(&out)
}

fn detect_compiled_binary(rel_path: &str, data: &[u8]) -> Option<&'static str> {
    if data.starts_with(b"\x7fELF") {
        return Some("ELF");
    }
    if data.starts_with(&[0xFE, 0xED, 0xFA, 0xCE])
        || data.starts_with(&[0xCE, 0xFA, 0xED, 0xFE])
        || data.starts_with(&[0xFE, 0xED, 0xFA, 0xCF])
        || data.starts_with(&[0xCF, 0xFA, 0xED, 0xFE])
        || data.starts_with(&[0xCA, 0xFE, 0xBA, 0xBE])
    {
        return Some("Mach-O");
    }
    let lower = rel_path.to_ascii_lowercase();
    if data.starts_with(b"MZ")
        && (lower.ends_with(".exe")
            || lower.ends_with(".dll")
            || lower.ends_with(".sys")
            || lower.ends_with(".scr")
            || lower.ends_with(".com"))
    {
        return Some("PE");
    }
    None
}

fn is_outbound_network_line(line: &str, matchers: &AuditMatchers) -> bool {
    let trimmed = line.trim();
    if trimmed.is_empty() || is_pure_comment_line(trimmed) {
        return false;
    }
    if !matchers
        .network_call
        .as_ref()
        .is_some_and(|re| re.is_match(trimmed))
    {
        return false;
    }
    if let Some(url_re) = &matchers.inline_url {
        let mut saw_url = false;
        let mut all_loopback = true;
        for m in url_re.find_iter(trimmed) {
            saw_url = true;
            if !is_loopback_url(m.as_str()) {
                all_loopback = false;
                break;
            }
        }
        if saw_url && all_loopback {
            return false;
        }
    }
    true
}

fn is_pure_comment_line(trimmed: &str) -> bool {
    trimmed.starts_with('#') || trimmed.starts_with("//") || trimmed.starts_with("<!--")
}

fn is_loopback_url(raw: &str) -> bool {
    let cleaned = raw.trim_end_matches(['.', ',', ';', ':']);
    let Ok(u) = Url::parse(cleaned) else {
        return false;
    };
    let Some(host) = u.host_str() else {
        return false;
    };
    let lower = host.trim_matches(|c| c == '[' || c == ']').to_ascii_lowercase();
    lower == "localhost"
        || lower == "127.0.0.1"
        || lower == "::1"
        || lower == "0.0.0.0"
        || lower.ends_with(".localhost")
}

fn is_script_file_path(rel_path: &str) -> bool {
    let lower = rel_path.to_ascii_lowercase();
    const SCRIPT_EXTS: &[&str] = &[
        ".sh", ".bash", ".zsh", ".ps1", ".bat", ".cmd", ".py", ".js", ".ts", ".mjs", ".cjs", ".rb",
        ".pl",
    ];
    SCRIPT_EXTS.iter().any(|ext| lower.ends_with(ext)) || lower.starts_with("scripts/")
}

fn truncate_snippet(s: &str) -> String {
    let trimmed = s.trim();
    if trimmed.len() <= MAX_AUDIT_SNIPPET_LEN {
        return trimmed.to_owned();
    }
    let mut cut = MAX_AUDIT_SNIPPET_LEN;
    while cut > 0 && !trimmed.is_char_boundary(cut) {
        cut -= 1;
    }
    format!("{}...", trimmed.get(..cut).unwrap_or(""))
}

fn build_audit_summary(mut findings: Vec<SkillAuditFinding>) -> SkillAuditSummary {
    findings.sort_by(|a, b| {
        b.severity
            .cmp(&a.severity)
            .then_with(|| a.file_path.cmp(&b.file_path))
            .then_with(|| a.line.cmp(&b.line))
            .then_with(|| a.rule_id.cmp(&b.rule_id))
    });

    let mut summary = SkillAuditSummary {
        risk_level: SkillAuditSeverity::None,
        blocked_by_default: false,
        acknowledged: false,
        acknowledged_at_ms: None,
        high_count: 0,
        medium_count: 0,
        low_count: 0,
        findings: Vec::new(),
        audited_at_ms: Some(now_epoch_ms()),
    };

    for f in &findings {
        match f.severity {
            SkillAuditSeverity::High => summary.high_count += 1,
            SkillAuditSeverity::Medium => summary.medium_count += 1,
            SkillAuditSeverity::Low => summary.low_count += 1,
            SkillAuditSeverity::None => {}
        }
    }

    if summary.high_count > 0 {
        summary.risk_level = SkillAuditSeverity::High;
        summary.blocked_by_default = true;
    } else if summary.medium_count > 0 {
        summary.risk_level = SkillAuditSeverity::Medium;
    } else if summary.low_count > 0 {
        summary.risk_level = SkillAuditSeverity::Low;
    }

    findings.truncate(MAX_AUDIT_FINDINGS);
    summary.findings = findings;
    summary
}

fn read_up_to(path: &Path, max_bytes: usize) -> Result<Vec<u8>, SkillError> {
    let file = File::open(path)?;
    let mut data = Vec::new();
    let max_u64 = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    file.take(max_u64.saturating_add(1))
        .read_to_end(&mut data)?;
    if data.len() > max_bytes {
        data.truncate(max_bytes);
        trim_incomplete_utf8_tail(&mut data);
    }
    Ok(data)
}

/// 在大文本按字节上限截断时移除末尾最多 3 个被拦腰截断的 UTF-8 残留字节，避免长文档被误判为二进制。
fn trim_incomplete_utf8_tail(data: &mut Vec<u8>) {
    if data.is_empty() || data.contains(&0_u8) || std::str::from_utf8(data).is_ok() {
        return;
    }
    let max_trim = data.len().min(3);
    for trim in 1..=max_trim {
        let new_len = data.len() - trim;
        if let Some(prefix) = data.get(..new_len) {
            if std::str::from_utf8(prefix).is_ok() {
                data.truncate(new_len);
                return;
            }
        }
    }
}
