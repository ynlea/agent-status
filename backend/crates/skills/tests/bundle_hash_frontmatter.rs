use std::collections::BTreeMap;
use std::fs;
use std::io::{Cursor, Write as _};

use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use flate2::Compression;
use skills::bundle::{
    pack_tar_gz_bytes, unpack_archive_bytes, unpack_tar_gz_bytes, unpack_zip_bytes, BundleOptions,
};
use skills::frontmatter::{parse_skill_markdown, validate_frontmatter};
use skills::hash::{compute_tree_sha256, compute_tree_sha256_from_files, should_exclude_entry_name};
use skills::SkillError;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn build_raw_tar_gz(entries: &[(tar::Header, &[u8])]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let gz = GzEncoder::new(Vec::new(), Compression::default());
    let mut tb = tar::Builder::new(gz);
    for (hdr, body) in entries {
        let mut h = hdr.clone();
        if h.entry_type() == tar::EntryType::Regular {
            h.set_size(u64::try_from(body.len())?);
        } else {
            h.set_size(0);
        }
        h.set_cksum();
        tb.append(&h, *body)?;
    }
    let gz = tb.into_inner()?;
    Ok(gz.finish()?)
}

fn build_raw_zip(entries: &[(&str, u32, &[u8])]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let mut cursor = Cursor::new(Vec::new());
    {
        let mut zw = zip::ZipWriter::new(&mut cursor);
        for &(name, unix_mode, body) in entries {
            let ftype = unix_mode & 0o170_000;
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated)
                .unix_permissions(unix_mode & 0o7777);
            if ftype == 0o120_000 {
                let target = std::str::from_utf8(body)?;
                zw.add_symlink(name, target, opts)?;
            } else {
                zw.start_file(name, opts)?;
                zw.write_all(body)?;
            }
        }
        zw.finish()?;
    }
    let mut raw = cursor.into_inner();
    // 对 FIFO / 设备 / 套接字等特殊 Unix 文件类型，直接修补中央目录 external_file_attributes，
    // 因为 zip::ZipWriter::start_file 会将文件类型位规整为普通文件 0o100000。
    if entries.len() == 1 {
        if let Some(&(_, unix_mode, _)) = entries.first() {
            let ftype = unix_mode & 0o170_000;
            if matches!(ftype, 0o010_000 | 0o020_000 | 0o060_000 | 0o140_000) {
                if let Some(pos) = raw
                    .windows(4)
                    .position(|w| w == [0x50, 0x4b, 0x01, 0x02])
                {
                    let attr = (unix_mode << 16).to_le_bytes();
                    if let Some(slot) = raw.get_mut(pos + 38..pos + 42) {
                        slot.copy_from_slice(&attr);
                    }
                }
            }
        }
    }
    Ok(raw)
}

#[test]
fn crlf_vs_lf_tree_sha256_determinism_and_binary_raw() -> TestResult {
    let dir_lf = tempfile::tempdir()?;
    let dir_crlf = tempfile::tempdir()?;

    fs::write(
        dir_lf.path().join("SKILL.md"),
        b"---\nname: demo\ndescription: test\n---\nLine 1\nLine 2\n",
    )?;
    fs::write(
        dir_crlf.path().join("SKILL.md"),
        b"---\r\nname: demo\r\ndescription: test\r\n---\r\nLine 1\r\nLine 2\r\n",
    )?;

    // 应被排除的文件不影响 TreeSHA256
    fs::create_dir_all(dir_lf.path().join(".git"))?;
    fs::write(dir_lf.path().join(".git/HEAD"), b"ref: refs/heads/main\n")?;
    fs::write(dir_lf.path().join(".DS_Store"), b"mac")?;
    fs::write(dir_lf.path().join(".agent-status-skill.json"), b"{}")?;
    fs::write(dir_lf.path().join(".qingya-skill.json"), b"{}")?;

    let h_lf = compute_tree_sha256(dir_lf.path())?;
    let h_crlf = compute_tree_sha256(dir_crlf.path())?;
    assert_eq!(h_lf.tree_sha256, h_crlf.tree_sha256);
    assert_eq!(h_lf.file_count, 1);

    let mut mem_files = BTreeMap::new();
    mem_files.insert(
        "SKILL.md".to_owned(),
        b"---\r\nname: demo\r\ndescription: test\r\n---\r\nLine 1\r\nLine 2\r\n".to_vec(),
    );
    assert_eq!(compute_tree_sha256_from_files(&mem_files)?, h_lf.tree_sha256);

    // 含 NUL 的二进制文件绝不做 CRLF 替换，\r\n 与 \n 必须产生不同哈希
    let mut bin_lf = BTreeMap::new();
    bin_lf.insert("bin.dat".to_owned(), vec![0x00, b'A', b'\n', b'B']);
    let mut bin_crlf = BTreeMap::new();
    bin_crlf.insert("bin.dat".to_owned(), vec![0x00, b'A', b'\r', b'\n', b'B']);
    assert_ne!(
        compute_tree_sha256_from_files(&bin_lf)?,
        compute_tree_sha256_from_files(&bin_crlf)?
    );

    assert!(should_exclude_entry_name(".git"));
    assert!(should_exclude_entry_name("__pycache__"));
    assert!(should_exclude_entry_name(".DS_Store"));
    assert!(should_exclude_entry_name(".agent-status-skill.json"));
    assert!(should_exclude_entry_name(".qingya-skill.json"));
    Ok(())
}

#[test]
fn deterministic_tar_gz_packer_headers_and_roundtrip() -> TestResult {
    let src = tempfile::tempdir()?;
    fs::create_dir_all(src.path().join("scripts"))?;
    fs::write(
        src.path().join("SKILL.md"),
        b"---\nname: demo\ndescription: test\n---\nHello\n",
    )?;
    let script_path = src.path().join("scripts/run.sh");
    fs::write(&script_path, b"#!/bin/sh\necho hi\n")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&script_path, fs::Permissions::from_mode(0o755))?;
    }
    fs::write(src.path().join(".DS_Store"), b"ignore")?;
    fs::write(src.path().join(".agent-status-skill.json"), b"{}")?;

    let opts = BundleOptions::default();
    let (b1, meta1) = pack_tar_gz_bytes(src.path(), &opts)?;
    let (b2, meta2) = pack_tar_gz_bytes(src.path(), &opts)?;
    assert_eq!(b1, b2);
    assert_eq!(meta1.sha256, meta2.sha256);
    assert_eq!(meta1.tree_sha256, meta2.tree_sha256);
    assert_eq!(meta1.file_count, 2);

    // 校验 gzip header（mtime=0, OS=255）与 tar header（mtime=0, uid=0, gid=0, mode=0644/0755, 升序）
    let gz = GzDecoder::new(Cursor::new(&b1));
    let Some(gz_hdr) = gz.header() else {
        return Err("missing gzip header".into());
    };
    assert_eq!(gz_hdr.mtime(), 0);
    assert_eq!(gz_hdr.operating_system(), 255);

    let mut archive = tar::Archive::new(gz);
    let mut names = Vec::new();
    for ent_res in archive.entries()? {
        let ent = ent_res?;
        assert_eq!(ent.header().mtime()?, 0);
        assert_eq!(ent.header().uid()?, 0);
        assert_eq!(ent.header().gid()?, 0);
        let name = ent.path()?.to_string_lossy().into_owned();
        let mode = ent.header().mode()?;
        if name == "scripts/run.sh" {
            #[cfg(unix)]
            assert_eq!(mode, 0o755);
        } else {
            assert_eq!(mode, 0o644);
        }
        names.push(name);
    }
    assert_eq!(names, vec!["SKILL.md", "scripts/run.sh"]);

    let dst = tempfile::tempdir()?;
    let unpacked = unpack_archive_bytes(&b1, dst.path(), &opts)?;
    assert_eq!(unpacked.sha256, meta1.sha256);
    assert_eq!(unpacked.tree_sha256, meta1.tree_sha256);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let perm = fs::metadata(dst.path().join("scripts/run.sh"))?
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(perm, 0o755);
    }
    Ok(())
}

#[test]
fn tar_gz_security_hard_blocks_slip_links_and_devices() -> TestResult {
    let bad_paths = [
        "../escape.txt",
        "a/b/../../../escape.txt",
        "/etc/passwd",
        r"C:\Windows\evil.txt",
        r"\\server\share\evil.txt",
        "sub/C:/evil.txt",
    ];
    for p in bad_paths {
        let mut hdr = tar::Header::new_gnu();
        hdr.set_entry_type(tar::EntryType::Regular);
        hdr.set_mode(0o644);
        // 直接写入原始字节路径，绕过 tar::Header::set_path 的本地安全过滤以构造真实攻击样本。
        let bytes = hdr.as_gnu_mut().ok_or("not gnu header")?;
        let name_bytes = p.as_bytes();
        for (dst, &src) in bytes.name.iter_mut().zip(name_bytes.iter()) {
            *dst = src;
        }
        let raw = build_raw_tar_gz(&[(hdr, b"evil")])?;
        let dst = tempfile::tempdir()?;
        let res = unpack_tar_gz_bytes(&raw, dst.path(), &BundleOptions::default());
        assert!(
            matches!(res, Err(SkillError::ArchiveUnsafe(_))),
            "expected ArchiveUnsafe for tar path {p:?}, got {res:?}"
        );
    }

    // 符号链接、硬链接、字符/块设备与 FIFO 硬阻断
    let bad_types = [
        (tar::EntryType::Symlink, "link", Some("/etc/passwd")),
        (tar::EntryType::Link, "hlink", Some("SKILL.md")),
        (tar::EntryType::Char, "devnull", None),
        (tar::EntryType::Block, "sda", None),
        (tar::EntryType::Fifo, "pipe", None),
    ];
    for (etype, name, link_target) in bad_types {
        let mut hdr = tar::Header::new_gnu();
        hdr.set_entry_type(etype);
        hdr.set_mode(0o644);
        hdr.set_path(name)?;
        if let Some(lt) = link_target {
            hdr.set_link_name(lt)?;
        }
        let raw = build_raw_tar_gz(&[(hdr, b"")])?;
        let dst = tempfile::tempdir()?;
        let res = unpack_tar_gz_bytes(&raw, dst.path(), &BundleOptions::default());
        assert!(
            matches!(res, Err(SkillError::ArchiveUnsafe(_))),
            "expected ArchiveUnsafe for entry type {etype:?}, got {res:?}"
        );
    }
    Ok(())
}

#[test]
fn zip_security_hard_blocks_and_strip_single_root() -> TestResult {
    let bad_entries: &[(&str, u32)] = &[
        ("../evil.txt", 0o100644),
        (r"foo\..\..\evil.txt", 0o100644),
        ("/tmp/evil.txt", 0o100644),
        ("D:/evil.txt", 0o100644),
        ("SKILL.md\0.txt", 0o100644),
        ("link.sh", 0o120777),
        ("fifo.pipe", 0o010644),
    ];
    for &(name, mode) in bad_entries {
        let raw = build_raw_zip(&[(name, mode, b"payload")])?;
        let dst = tempfile::tempdir()?;
        let res = unpack_zip_bytes(&raw, dst.path(), &BundleOptions::default());
        assert!(
            matches!(res, Err(SkillError::ArchiveUnsafe(_))),
            "expected ArchiveUnsafe for zip entry {name:?} mode={mode:#o}, got {res:?}"
        );
    }

    // 单层顶层包裹目录自动剥离
    let wrapped = build_raw_zip(&[
        ("repo-main/SKILL.md", 0o100644, b"---\nname: wrapped\n---\nHi\n"),
        ("repo-main/scripts/go.sh", 0o100755, b"#!/bin/sh\necho ok\n"),
    ])?;
    let dst = tempfile::tempdir()?;
    let opts = BundleOptions {
        strip_single_root_dir: true,
        ..BundleOptions::default()
    };
    let meta = unpack_archive_bytes(&wrapped, dst.path(), &opts)?;
    assert_eq!(meta.file_count, 2);
    assert!(dst.path().join("SKILL.md").is_file());
    assert!(dst.path().join("scripts/go.sh").is_file());
    Ok(())
}

#[test]
fn zip_and_tar_bomb_caps_count_skipped_git_entries() -> TestResult {
    let bomb_payload = vec![b'A'; 4096];
    let tight_opts = BundleOptions {
        max_compressed_bytes: 1 << 20,
        max_uncompressed_bytes: 2048,
        max_file_count: 10,
        strip_single_root_dir: false,
    };

    // 1. tar.gz 中隐藏在 .git/* 下的解压炸弹仍必须计入解压预算并阻断
    let mut hdr_git = tar::Header::new_gnu();
    hdr_git.set_entry_type(tar::EntryType::Regular);
    hdr_git.set_mode(0o644);
    hdr_git.set_path(".git/objects/pack/bomb.pack")?;
    let mut hdr_md = tar::Header::new_gnu();
    hdr_md.set_entry_type(tar::EntryType::Regular);
    hdr_md.set_mode(0o644);
    hdr_md.set_path("SKILL.md")?;
    let tar_bomb = build_raw_tar_gz(&[(hdr_git, &bomb_payload), (hdr_md, b"ok")])?;
    let res_tar = unpack_tar_gz_bytes(&tar_bomb, tempfile::tempdir()?.path(), &tight_opts);
    assert!(matches!(res_tar, Err(SkillError::ArchiveUnsafe(_))));

    // 2. zip 中隐藏在 .git/* 下的解压炸弹同样必须计入解压预算并阻断
    let zip_bomb = build_raw_zip(&[
        (".git/objects/pack/bomb.pack", 0o100644, &bomb_payload),
        ("SKILL.md", 0o100644, b"ok"),
    ])?;
    let res_zip = unpack_zip_bytes(&zip_bomb, tempfile::tempdir()?.path(), &tight_opts);
    assert!(matches!(res_zip, Err(SkillError::ArchiveUnsafe(_))));

    // 3. 文件数超限阻断
    let mut many_entries: Vec<(String, u32, &[u8])> = Vec::new();
    for i in 0..12 {
        many_entries.push((format!("f{i}.txt"), 0o100644, b"x"));
    }
    let refs: Vec<(&str, u32, &[u8])> = many_entries
        .iter()
        .map(|(n, m, b)| (n.as_str(), *m, *b))
        .collect();
    let zip_many = build_raw_zip(&refs)?;
    let res_many = unpack_zip_bytes(&zip_many, tempfile::tempdir()?.path(), &tight_opts);
    assert!(matches!(res_many, Err(SkillError::ArchiveUnsafe(_))));

    // 4. 压缩体积超限阻断
    let tiny_comp_opts = BundleOptions {
        max_compressed_bytes: 16,
        ..BundleOptions::default()
    };
    let res_comp = unpack_archive_bytes(&zip_many, tempfile::tempdir()?.path(), &tiny_comp_opts);
    assert!(matches!(res_comp, Err(SkillError::ArchiveUnsafe(_))));
    Ok(())
}

#[test]
fn frontmatter_parser_standard_extensions_and_errors() -> TestResult {
    let md = concat!(
        "\u{FEFF}---\r\n",
        "name: code-review\r\n",
        "description: >-\r\n",
        "  Automated code review\r\n",
        "  with style checks.\r\n",
        "license: MIT\r\n",
        "compatibility: \"all agents\"\r\n",
        "allowed-tools: Bash(git status) Read Grep\r\n",
        "metadata:\r\n",
        "  author: qingya\r\n",
        "  version: \"2.0\"\r\n",
        "triggers:\r\n",
        "  - review\r\n",
        "  - pr-check\r\n",
        "disabled: false\r\n",
        "---\r\n",
        "# Body\r\n",
        "Run checks.\r\n",
    );

    let parsed = parse_skill_markdown(md.as_bytes())?;
    assert!(parsed.has_frontmatter);
    assert_eq!(parsed.frontmatter.name, "code-review");
    assert_eq!(
        parsed.frontmatter.description,
        "Automated code review with style checks."
    );
    assert_eq!(parsed.frontmatter.license, "MIT");
    assert_eq!(parsed.frontmatter.compatibility, "all agents");
    assert_eq!(
        parsed.frontmatter.allowed_tools,
        vec!["Bash(git status)", "Read", "Grep"]
    );
    assert_eq!(
        parsed.frontmatter.metadata.get("author").map(String::as_str),
        Some("qingya")
    );
    assert_eq!(
        parsed.frontmatter.extensions.get("disabled"),
        Some(&serde_json::Value::Bool(false))
    );
    assert!(parsed.frontmatter.extensions.contains_key("triggers"));
    assert!(parsed.body.contains("# Body"));
    assert!(validate_frontmatter(&parsed.frontmatter, "code-review").is_empty());

    // 未闭合 frontmatter 报错
    let unclosed = parse_skill_markdown(b"---\nname: broken\nbody without closing fence");
    assert!(matches!(unclosed, Err(SkillError::InvalidSpec(_))));

    // 缺少 frontmatter 返回告警但不崩溃
    let plain = parse_skill_markdown(b"# Plain Skill\nHello\n")?;
    assert!(!plain.has_frontmatter);
    assert!(!plain.warnings.is_empty());
    Ok(())
}
