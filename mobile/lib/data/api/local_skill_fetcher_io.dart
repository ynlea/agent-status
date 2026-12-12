import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../models/skill_models.dart';
import 'local_proxy_io.dart';
import 'local_skill_fetcher.dart';
import 'local_skill_market.dart';
import 'local_skill_tar.dart';

const _localArchiveTimeout = Duration(seconds: 45);
const _localGitCloneTimeout = Duration(seconds: 75);

bool get supportsLocalSkillFetch =>
    Platform.isWindows || Platform.isMacOS || Platform.isLinux;

Future<LocalSkillFetchOutcome> fetchSkillLocallyForUpload({
  required String sourceInput,
  String ref = '',
  String subpath = '',
  required int maxCompressedBytes,
  required int maxUncompressedBytes,
  required int maxFileCount,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
  String? clawHubDownloadBaseUrl,
  bool allowLoopbackForTest = false,
}) async {
  final parsed = parseLocalRemoteSkillSource(
    sourceInput,
    allowLoopback: allowLoopbackForTest,
  );
  if (parsed == null) {
    throw const LocalSkillFetchException(
      '该来源格式暂不支持客户端本机直接拉取',
      fallbackToServer: true,
    );
  }

  final refOverride = ref.trim();
  if (refOverride.isNotEmpty &&
      (refOverride.startsWith('-') ||
          refOverride.contains('..') ||
          RegExp(r'[\s\\~^:?*\[]').hasMatch(refOverride))) {
    throw const LocalSkillFetchException(
      '分支或标签名包含不安全字符',
      fallbackToServer: false,
    );
  }
  final rawSubpathOverride =
      subpath.trim().replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
  final subpathOverride = rawSubpathOverride == '.' ? '' : rawSubpathOverride;
  final forceRootSubpath = rawSubpathOverride == '.';
  if (subpathOverride.isNotEmpty &&
      (subpathOverride.startsWith('-') ||
          subpathOverride.split('/').contains('..'))) {
    throw const LocalSkillFetchException(
      '子目录路径包含不安全字符',
      fallbackToServer: false,
    );
  }

  final effectiveRef = refOverride.isNotEmpty ? refOverride : parsed.ref;
  final effectiveSubpath =
      subpathOverride.isNotEmpty ? subpathOverride : parsed.subpath;

  // 场景 A：ClawHub 压缩包或直接 HTTP(S) .zip / .tar.gz 归档链接 -> 本机代理下载原始字节，直接上传服务端解包与权威审计。
  if (parsed.isArchive) {
    var targetUrl = parsed.repoUrl;
    var allowLoopback = allowLoopbackForTest;
    if (parsed.marketName == kSkillMarketClawHub &&
        clawHubDownloadBaseUrl != null &&
        clawHubDownloadBaseUrl.trim().isNotEmpty) {
      final rawUri = Uri.parse(parsed.repoUrl);
      final baseUri = Uri.parse(clawHubDownloadBaseUrl.trim());
      targetUrl = baseUri.replace(query: rawUri.query).toString();
      allowLoopback = true;
    }

    final targetUri = Uri.parse(targetUrl);
    validateLocalRemoteUrl(targetUri, allowLoopback: allowLoopback);

    try {
      final downloaded = await _downloadRemoteArchive(
        targetUri,
        maxBytes: maxCompressedBytes,
        allowLoopback: allowLoopback,
      );
      final lowerUrl = targetUri.path.toLowerCase();
      final isZip = (downloaded.length >= 2 &&
              downloaded[0] == 0x50 &&
              downloaded[1] == 0x4B) ||
          lowerUrl.endsWith('.zip') ||
          parsed.marketName == kSkillMarketClawHub;
      return LocalSkillFetchOutcome(
        origin: parsed.toSkillOrigin(
          refOverride: effectiveRef,
          subpathOverride: effectiveSubpath,
        ),
        archiveBytes: downloaded,
        contentType: isZip ? 'application/zip' : 'application/gzip',
        suggestedSlugHint: parsed.skillSelector.isNotEmpty
            ? parsed.skillSelector
            : _hintFromArchiveUri(targetUri),
      );
    } on _ArchiveNotFoundException {
      // ClawHub 上联合索引的 skills.sh 技能在 zip 接口返回 404 时，反查上游 GitHub 仓库继续本机克隆。
      if (parsed.marketName == kSkillMarketClawHub &&
          parsed.skillSelector.isNotEmpty) {
        final federated = await resolveLocalClawHubFederatedSpec(
          owner: parsed.owner,
          slug: parsed.skillSelector,
          clawHubSearchUrl: clawHubSearchUrl,
        );
        if (federated.isNotEmpty) {
          return fetchSkillLocallyForUpload(
            sourceInput: federated,
            ref: effectiveRef,
            subpath: effectiveSubpath,
            maxCompressedBytes: maxCompressedBytes,
            maxUncompressedBytes: maxUncompressedBytes,
            maxFileCount: maxFileCount,
            clawHubSearchUrl: clawHubSearchUrl,
            clawHubDownloadBaseUrl: clawHubDownloadBaseUrl,
            allowLoopbackForTest: allowLoopbackForTest,
          );
        }
      }
      throw const LocalSkillFetchException(
        '市场归档地址返回 404',
        fallbackToServer: true,
      );
    }
  }

  // 场景 B：GitHub / skills.sh / 通用 HTTPS Git 仓库 -> 本机经系统代理安全浅克隆、定位 SKILL.md 并打包 `.tar.gz`。
  if (parsed.repoUrl.isEmpty) {
    throw const LocalSkillFetchException(
      '解析后的仓库地址为空',
      fallbackToServer: false,
    );
  }
  final repoUri = Uri.parse(parsed.repoUrl);
  validateLocalRemoteUrl(repoUri, allowLoopback: allowLoopbackForTest);

  final tmpDir = await Directory.systemTemp.createTemp('qingya-skill-local-');
  try {
    final repoDir = Directory('${tmpDir.path}${Platform.pathSeparator}repo');
    final cloneMeta = await _runSafeLocalGitClone(
      repoUrl: parsed.repoUrl,
      ref: effectiveRef,
      destDir: repoDir.path,
    );

    final located = await _locateSkillDirInRepo(
      repoDir,
      explicitSubpath: forceRootSubpath ? '.' : effectiveSubpath,
      selector: parsed.skillSelector,
    );

    final origin = parsed.toSkillOrigin(
      refOverride: effectiveRef.isNotEmpty ? effectiveRef : cloneMeta.branch,
      subpathOverride: located.resolvedSubpath,
      commitSha: cloneMeta.commitSha,
    );

    if (located.skillDir == null) {
      return LocalSkillFetchOutcome(
        origin: origin,
        availablePaths: located.availablePaths,
        warnings: const ['仓库包含多个技能目录，请选择要预览与安装的子路径'],
      );
    }

    final tarGzBytes = await _packSkillDirectoryToTarGz(
      located.skillDir!,
      maxCompressedBytes: maxCompressedBytes,
      maxUncompressedBytes: maxUncompressedBytes,
      maxFileCount: maxFileCount,
    );

    final slugHint = located.resolvedSubpath.isNotEmpty
        ? located.resolvedSubpath.split('/').last
        : (parsed.skillSelector.isNotEmpty
            ? parsed.skillSelector
            : parsed.repo);

    return LocalSkillFetchOutcome(
      origin: origin,
      archiveBytes: tarGzBytes,
      contentType: 'application/gzip',
      suggestedSlugHint: slugHint,
    );
  } finally {
    try {
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    } catch (_) {}
  }
}

class _ArchiveNotFoundException implements Exception {
  const _ArchiveNotFoundException();
}

Future<Uint8List> _downloadRemoteArchive(
  Uri uri, {
  required int maxBytes,
  required bool allowLoopback,
}) async {
  final client = await createLocalProxyHttpClient(
    connectionTimeout: const Duration(seconds: 12),
  );
  try {
    var current = uri;
    for (var hops = 0; hops < 5; hops++) {
      validateLocalRemoteUrl(current, allowLoopback: allowLoopback);
      final req = await client.getUrl(current).timeout(_localArchiveTimeout);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, 'agent-status-desktop/1.0');
      final resp = await req.close().timeout(_localArchiveTimeout);

      if (resp.statusCode == HttpStatus.movedPermanently ||
          resp.statusCode == HttpStatus.found ||
          resp.statusCode == HttpStatus.seeOther ||
          resp.statusCode == HttpStatus.temporaryRedirect ||
          resp.statusCode == HttpStatus.permanentRedirect) {
        final loc = resp.headers.value(HttpHeaders.locationHeader);
        await resp.drain<void>().timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
        if (loc == null || loc.trim().isEmpty) {
          throw const LocalSkillFetchException(
            '远端归档重定向缺少目标地址',
            fallbackToServer: true,
          );
        }
        current = current.resolve(loc.trim());
        continue;
      }

      if (resp.statusCode == HttpStatus.notFound) {
        await resp.drain<void>().timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
        throw const _ArchiveNotFoundException();
      }
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>().timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
        throw LocalSkillFetchException(
          '本机下载归档失败（HTTP ${resp.statusCode}）',
          fallbackToServer: true,
        );
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(_localArchiveTimeout)) {
        builder.add(chunk);
        if (builder.length > maxBytes) {
          throw LocalSkillFetchException(
            '归档体积超过上限（最大 ${(maxBytes / (1024 * 1024)).toStringAsFixed(0)} MiB）',
            fallbackToServer: false,
          );
        }
      }
      if (builder.isEmpty) {
        throw const LocalSkillFetchException(
          '下载到的归档文件为空',
          fallbackToServer: true,
        );
      }
      return builder.takeBytes();
    }
    throw const LocalSkillFetchException(
      '归档下载重定向次数过多',
      fallbackToServer: true,
    );
  } on LocalSkillFetchException {
    rethrow;
  } on _ArchiveNotFoundException {
    rethrow;
  } catch (e) {
    throw LocalSkillFetchException(
      '本机下载技能归档失败：$e',
      fallbackToServer: true,
    );
  } finally {
    client.close(force: true);
  }
}

class _LocalCloneMeta {
  const _LocalCloneMeta({this.commitSha = '', this.branch = ''});
  final String commitSha;
  final String branch;
}

Future<_LocalCloneMeta> _runSafeLocalGitClone({
  required String repoUrl,
  required String ref,
  required String destDir,
}) async {
  final devNull = Platform.isWindows ? 'NUL' : '/dev/null';
  final env = await buildLocalProxyProcessEnv(
    extra: const {
      'GIT_TERMINAL_PROMPT': '0',
      'GIT_LFS_SKIP_SMUDGE': '1',
      'GIT_ALLOW_PROTOCOL': 'http:https',
    },
  );
  // 清理外部可能注入的 GIT_CONFIG_*，避免绕过安全选项
  env.removeWhere((k, _) => k.toUpperCase().startsWith('GIT_CONFIG_'));

  final isCommitSha =
      ref.length == 40 && RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(ref);
  final baseCfg = <String>[
    '-c',
    'core.hooksPath=$devNull',
    '-c',
    'core.symlinks=false',
    '-c',
    'protocol.file.allow=never',
    '-c',
    'protocol.ext.allow=never',
  ];

  Future<ProcessResult> execClone({required bool shallow}) async {
    final args = <String>[
      ...baseCfg,
      'clone',
      '--no-tags',
      if (shallow) ...['--depth', '1'],
      '--single-branch',
      if (ref.isNotEmpty && !isCommitSha) ...['--branch', ref],
      '--',
      repoUrl,
      destDir,
    ];
    try {
      return await Process.run('git', args, environment: env)
          .timeout(_localGitCloneTimeout);
    } on ProcessException catch (e) {
      throw LocalSkillFetchException(
        '本机未找到可用的 git 命令：$e',
        fallbackToServer: true,
      );
    } on TimeoutException {
      throw const LocalSkillFetchException(
        '本机拉取仓库超时',
        fallbackToServer: true,
      );
    }
  }

  var res = await execClone(shallow: true);
  final outText = '${res.stderr ?? ''}\n${res.stdout ?? ''}'.trim();
  if (res.exitCode != 0 && outText.toLowerCase().contains('shallow')) {
    final dir = Directory(destDir);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    res = await execClone(shallow: false);
  }
  if (res.exitCode != 0) {
    final errText = '${res.stderr ?? ''}\n${res.stdout ?? ''}'.trim();
    final clipped =
        errText.length > 300 ? '${errText.substring(0, 300)}...' : errText;
    throw LocalSkillFetchException(
      '本机 git 克隆失败${clipped.isNotEmpty ? '：$clipped' : ''}',
      fallbackToServer: true,
    );
  }

  if (isCommitSha) {
    final fetchRes = await Process.run(
      'git',
      [...baseCfg, '-C', destDir, 'fetch', '--depth', '1', 'origin', ref],
      environment: env,
    ).timeout(_localGitCloneTimeout);
    if (fetchRes.exitCode != 0) {
      throw LocalSkillFetchException(
        '本机拉取指定提交失败：${fetchRes.stderr}',
        fallbackToServer: true,
      );
    }
    final coRes = await Process.run(
      'git',
      [...baseCfg, '-C', destDir, 'checkout', '--detach', 'FETCH_HEAD'],
      environment: env,
    ).timeout(const Duration(seconds: 20));
    if (coRes.exitCode != 0) {
      throw LocalSkillFetchException(
        '本机检出指定提交失败：${coRes.stderr}',
        fallbackToServer: true,
      );
    }
  }

  var commitSha = '';
  var branch = '';
  try {
    final headRes = await Process.run(
      'git',
      ['-C', destDir, 'rev-parse', 'HEAD'],
      environment: env,
    ).timeout(const Duration(seconds: 5));
    if (headRes.exitCode == 0) {
      commitSha = '${headRes.stdout ?? ''}'.trim();
    }
    final refRes = await Process.run(
      'git',
      ['-C', destDir, 'rev-parse', '--abbrev-ref', 'HEAD'],
      environment: env,
    ).timeout(const Duration(seconds: 5));
    if (refRes.exitCode == 0) {
      final b = '${refRes.stdout ?? ''}'.trim();
      if (b.isNotEmpty && b != 'HEAD') branch = b;
    }
  } catch (_) {}

  return _LocalCloneMeta(commitSha: commitSha, branch: branch);
}

class _LocatedSkillDir {
  const _LocatedSkillDir({
    this.skillDir,
    this.resolvedSubpath = '',
    this.availablePaths = const [],
  });

  final Directory? skillDir;
  final String resolvedSubpath;
  final List<String> availablePaths;
}

Future<_LocatedSkillDir> _locateSkillDirInRepo(
  Directory repoDir, {
  required String explicitSubpath,
  required String selector,
}) async {
  final rootReal = await repoDir.resolveSymbolicLinks();
  final sep = Platform.pathSeparator;

  Future<Directory?> resolveContained(String relPosix) async {
    final cand = relPosix.isEmpty
        ? repoDir
        : Directory('$rootReal$sep${relPosix.replaceAll('/', sep)}');
    if (!await cand.exists()) return null;
    final real = await cand.resolveSymbolicLinks();
    if (real != rootReal && !real.startsWith('$rootReal$sep')) {
      return null;
    }
    return Directory(real);
  }

  if (explicitSubpath.isNotEmpty) {
    final normalizedSub = explicitSubpath == '.' ? '' : explicitSubpath;
    final target = await resolveContained(normalizedSub);
    if (target != null && await _findSkillMdInDir(target) != null) {
      return _LocatedSkillDir(
        skillDir: target,
        resolvedSubpath: normalizedSub,
        availablePaths: [normalizedSub],
      );
    }
    throw LocalSkillFetchException(
      '仓库子目录 $explicitSubpath 中未找到 SKILL.md',
      fallbackToServer: false,
    );
  }

  // 枚举仓库内全部含 SKILL.md 的目录（最深 5 层，跳过软链与排除目录）
  final candidates = <String>[];
  Future<void> walk(Directory cur, String rel, int depth) async {
    if (depth > 5) return;
    if (await _findSkillMdInDir(cur) != null) {
      candidates.add(rel);
      return;
    }
    final children = await cur.list(followLinks: false).toList();
    children.sort((a, b) => a.path.compareTo(b.path));
    for (final ent in children) {
      if (ent is! Directory) continue;
      final name = ent.path.split(RegExp(r'[\\/]')).last;
      if (shouldExcludeLocalSkillEntry(name)) continue;
      final nextRel = rel.isEmpty ? name : '$rel/$name';
      await walk(ent, nextRel, depth + 1);
    }
  }

  await walk(Directory(rootReal), '', 0);
  if (candidates.isEmpty) {
    throw const LocalSkillFetchException(
      '仓库中未找到 SKILL.md',
      fallbackToServer: false,
    );
  }

  // 根据 `@skill` / 市场 slug 选择器优先精准匹配目录或 SKILL.md frontmatter name
  final wantSel = selector.trim().toLowerCase();
  final wantSlug = slugifySkillMarketName(wantSel);
  if (wantSel.isNotEmpty && candidates.length > 1) {
    for (final rel in candidates) {
      final lowerRel = rel.toLowerCase();
      final base = rel.isEmpty ? '' : rel.split('/').last.toLowerCase();
      if (lowerRel == wantSel ||
          base == wantSel ||
          (wantSlug.isNotEmpty && slugifySkillMarketName(base) == wantSlug)) {
        final dir = await resolveContained(rel);
        if (dir != null) {
          return _LocatedSkillDir(
            skillDir: dir,
            resolvedSubpath: rel,
            availablePaths: [rel],
          );
        }
      }
    }
    // 再尝试匹配每个候选 SKILL.md 的 frontmatter name
    for (final rel in candidates) {
      final dir = await resolveContained(rel);
      if (dir == null) continue;
      final fmName = await _readFrontmatterName(dir);
      if (fmName.isEmpty) continue;
      if (fmName.toLowerCase() == wantSel ||
          (wantSlug.isNotEmpty && slugifySkillMarketName(fmName) == wantSlug)) {
        return _LocatedSkillDir(
          skillDir: dir,
          resolvedSubpath: rel,
          availablePaths: [rel],
        );
      }
    }
  }

  if (candidates.length == 1) {
    final rel = candidates.first;
    final dir = await resolveContained(rel);
    return _LocatedSkillDir(
      skillDir: dir,
      resolvedSubpath: rel,
      availablePaths: [rel],
    );
  }

  // 多技能仓库且无法自动消歧：返回候选路径清单由 UI 弹窗让用户挑选
  final displayPaths = [
    for (final p in candidates) p.isEmpty ? '.' : p,
  ];
  return _LocatedSkillDir(availablePaths: displayPaths);
}

Future<File?> _findSkillMdInDir(Directory dir) async {
  final exact = File('${dir.path}${Platform.pathSeparator}SKILL.md');
  if (await exact.exists()) return exact;
  try {
    await for (final ent in dir.list(followLinks: false)) {
      if (ent is File) {
        final name = ent.path.split(RegExp(r'[\\/]')).last;
        if (name.toLowerCase() == 'skill.md') return ent;
      }
    }
  } catch (_) {}
  return null;
}

Future<String> _readFrontmatterName(Directory dir) async {
  final md = await _findSkillMdInDir(dir);
  if (md == null) return '';
  try {
    final text = await md.readAsString();
    final lines = text.split(RegExp(r'\r?\n'));
    if (lines.isEmpty || lines.first.trim() != '---') return '';
    for (var i = 1; i < lines.length && i < 60; i++) {
      final line = lines[i].trim();
      if (line == '---') break;
      final m = RegExp(r'^name\s*:\s*(.+)$', caseSensitive: false)
          .firstMatch(line);
      if (m != null) {
        return m
            .group(1)!
            .trim()
            .replaceAll(RegExp(r'''^["']|["']$'''), '')
            .trim();
      }
    }
  } catch (_) {}
  return '';
}

Future<Uint8List> _packSkillDirectoryToTarGz(
  Directory skillDir, {
  required int maxCompressedBytes,
  required int maxUncompressedBytes,
  required int maxFileCount,
}) async {
  final rootReal = await skillDir.resolveSymbolicLinks();
  final entries = <LocalSkillTarEntry>[];
  var totalBytes = 0;

  Future<void> walk(Directory cur, String relPrefix) async {
    final children = await cur.list(followLinks: false).toList();
    children.sort((a, b) => a.path.compareTo(b.path));
    for (final ent in children) {
      if (ent is Link) continue; // 严禁打包符号链接
      final name = ent.path.split(RegExp(r'[\\/]')).last;
      if (shouldExcludeLocalSkillEntry(name)) continue;
      final relPath = relPrefix.isEmpty ? name : '$relPrefix/$name';
      if (ent is Directory) {
        await walk(ent, relPath);
      } else if (ent is File) {
        if (entries.length >= maxFileCount) {
          throw LocalSkillFetchException(
            '技能文件数量超过上限（最多 $maxFileCount 个）',
            fallbackToServer: false,
          );
        }
        final stat = await ent.stat();
        if (totalBytes + stat.size > maxUncompressedBytes) {
          throw LocalSkillFetchException(
            '技能解压后体积超过上限（最大 ${(maxUncompressedBytes / (1024 * 1024)).toStringAsFixed(0)} MiB）',
            fallbackToServer: false,
          );
        }
        final bytes = await ent.readAsBytes();
        totalBytes += bytes.length;
        entries.add(
          LocalSkillTarEntry(
            relativePath: relPath,
            bytes: bytes,
            mode: stat.mode,
          ),
        );
      }
    }
  }

  await walk(Directory(rootReal), '');
  if (entries.isEmpty) {
    throw const LocalSkillFetchException(
      '技能目录为空',
      fallbackToServer: false,
    );
  }

  final tarBytes = encodeLocalSkillTar(entries);
  final gzBytes = Uint8List.fromList(gzip.encode(tarBytes));
  if (gzBytes.length > maxCompressedBytes) {
    throw LocalSkillFetchException(
      '打包后归档体积超过上限（最大 ${(maxCompressedBytes / (1024 * 1024)).toStringAsFixed(0)} MiB）',
      fallbackToServer: false,
    );
  }
  return gzBytes;
}

String _hintFromArchiveUri(Uri uri) {
  final last = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
  final base = last
      .replaceFirst(RegExp(r'\.tar\.gz$', caseSensitive: false), '')
      .replaceFirst(RegExp(r'\.tgz$', caseSensitive: false), '')
      .replaceFirst(RegExp(r'\.zip$', caseSensitive: false), '')
      .trim();
  if (base.isEmpty || base.toLowerCase() == 'download') return '';
  return base;
}
