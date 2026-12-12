import 'dart:typed_data';

import '../models/skill_models.dart';
import 'local_skill_fetcher_stub.dart'
    if (dart.library.io) 'local_skill_fetcher_io.dart' as impl;
import 'local_skill_market.dart';

/// 当前平台是否支持在桌面客户端本机拉取远端技能并打包上传服务端。
bool get supportsLocalSkillFetch => impl.supportsLocalSkillFetch;

/// 本机拉取异常：`fallbackToServer == true` 时调用方可自动回退到服务端拉取。
class LocalSkillFetchException implements Exception {
  const LocalSkillFetchException(
    this.message, {
    this.fallbackToServer = true,
  });

  final String message;
  final bool fallbackToServer;

  @override
  String toString() => message;
}

/// 本机解析后的远端技能来源结构（支持 GitHub / skills.sh / ClawHub / 通用 HTTPS Git / 远端归档链接 / `npx skills add`）。
class ParsedLocalSkillSource {
  const ParsedLocalSkillSource({
    required this.kind,
    required this.rawInput,
    this.repoUrl = '',
    this.owner = '',
    this.repo = '',
    this.ref = '',
    this.subpath = '',
    this.skillSelector = '',
    this.marketName = '',
    this.isArchive = false,
  });

  final String kind;
  final String rawInput;
  final String repoUrl;
  final String owner;
  final String repo;
  final String ref;
  final String subpath;
  final String skillSelector;
  final String marketName;
  final bool isArchive;

  SkillOrigin toSkillOrigin({
    String? refOverride,
    String? subpathOverride,
    String? commitSha,
  }) {
    final effectiveSub = (subpathOverride ?? '').trim().isNotEmpty
        ? subpathOverride!.trim()
        : (subpath.isNotEmpty ? subpath : skillSelector);
    return SkillOrigin(
      kind: kind,
      rawInput: rawInput,
      repoUrl: repoUrl,
      owner: owner,
      repo: repo,
      ref: (refOverride ?? '').trim().isNotEmpty ? refOverride!.trim() : ref,
      subpath: effectiveSub,
      commitSha: (commitSha ?? '').trim(),
      marketName: marketName,
      marketSlug: skillSelector,
    );
  }
}

/// 本机拉取并打包后的产出（要么是可直接上传 `/api/v1/skills/bundles` 的归档字节，要么是多技能仓库候选路径清单）。
class LocalSkillFetchOutcome {
  const LocalSkillFetchOutcome({
    required this.origin,
    this.archiveBytes,
    this.contentType = 'application/gzip',
    this.suggestedSlugHint = '',
    this.availablePaths = const [],
    this.warnings = const [],
  });

  final SkillOrigin origin;
  final Uint8List? archiveBytes;
  final String contentType;
  final String suggestedSlugHint;
  final List<String> availablePaths;
  final List<String> warnings;

  bool get hasArchive => archiveBytes != null && archiveBytes!.isNotEmpty;
  bool get hasMultipleCandidates =>
      !hasArchive && availablePaths.isNotEmpty;
}

/// 在桌面端本机经系统代理拉取远端技能（ClawHub 压缩包、直接归档链接或 Git 仓库），
/// 定位 `SKILL.md` 后打包为 `.tar.gz` 供客户端直接上传至中心服务端做权威静态审计与落库。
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
}) {
  return impl.fetchSkillLocallyForUpload(
    sourceInput: sourceInput,
    ref: ref,
    subpath: subpath,
    maxCompressedBytes: maxCompressedBytes,
    maxUncompressedBytes: maxUncompressedBytes,
    maxFileCount: maxFileCount,
    clawHubSearchUrl: clawHubSearchUrl,
    clawHubDownloadBaseUrl: clawHubDownloadBaseUrl,
    allowLoopbackForTest: allowLoopbackForTest,
  );
}

// ---- 纯来源解析与安全校验（跨平台共用，便于单测） ----

final _reOwnerRepoSeg = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$');
final _reSchemePrefix = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):');

/// 解析公开技能安装输入；不支持的私有/本地/SSH 格式返回 `null`，由外层按需交由服务端或监测端处理。
ParsedLocalSkillSource? parseLocalRemoteSkillSource(
  String raw, {
  bool allowLoopback = false,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (_hasControlChars(trimmed)) {
    throw const LocalSkillFetchException(
      '来源地址包含非法控制字符',
      fallbackToServer: false,
    );
  }

  // 1. 识别 `npx skills add ...` / `pnpx` / `bunx` / `yarn dlx` / `pnpm dlx` / `skills add`
  if (_looksLikeNpxSkillsCommand(trimmed)) {
    return _parseNpxSkillsCommand(trimmed, allowLoopback: allowLoopback);
  }

  return _parseSingleRemoteTarget(
    trimmed,
    trimmed,
    allowLoopback: allowLoopback,
  );
}

ParsedLocalSkillSource? _parseSingleRemoteTarget(
  String target,
  String rawOriginal, {
  required bool allowLoopback,
}) {
  final t = target.trim();
  if (t.isEmpty) return null;
  if (_hasControlChars(t) || t.startsWith('-')) {
    throw const LocalSkillFetchException(
      '来源地址包含不安全参数',
      fallbackToServer: false,
    );
  }
  final lower = t.toLowerCase();
  if (lower.startsWith('file:') ||
      lower.startsWith('ext::') ||
      lower.startsWith('git::') ||
      lower.startsWith('fd::') ||
      lower.startsWith('javascript:')) {
    throw const LocalSkillFetchException(
      '不允许使用该不安全协议拉取技能',
      fallbackToServer: false,
    );
  }
  // 本地绝对/相对/Windows 盘符路径不走远端本机拉取器
  if (t.startsWith('/') ||
      t.startsWith('~/') ||
      t.startsWith('./') ||
      t.startsWith('../') ||
      t.startsWith(r'\') ||
      RegExp(r'^[A-Za-z]:[\\/]').hasMatch(t)) {
    return null;
  }

  // 带协议头的 HTTP/HTTPS URL
  if (_reSchemePrefix.hasMatch(t)) {
    final colonIdx = t.indexOf(':');
    if (colonIdx > 0 && t.substring(0, colonIdx).contains('@')) {
      // SCP 风格 SSH 地址（如 git@github.com:org/repo.git）交回服务端/监测端处理
      return null;
    }
    return _parseHttpUrlSource(t, rawOriginal, allowLoopback: allowLoopback);
  }

  // GitHub 速记：`owner/repo`、`owner/repo@skill`、`owner/repo#ref`、`owner/repo/subpath`
  return _parseGitHubShorthand(t, rawOriginal);
}

ParsedLocalSkillSource? _parseHttpUrlSource(
  String rawUrl,
  String rawOriginal, {
  required bool allowLoopback,
}) {
  final u = Uri.tryParse(rawUrl);
  if (u == null || u.host.isEmpty) return null;
  final scheme = u.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    if (scheme == 'ssh') return null;
    throw const LocalSkillFetchException(
      '仅支持 http/https 协议拉取远端技能',
      fallbackToServer: false,
    );
  }
  validateLocalRemoteUrl(u, allowLoopback: allowLoopback);

  final host = u.host.toLowerCase();
  final segs = [
    for (final s in u.pathSegments)
      if (s.trim().isNotEmpty) s.trim(),
  ];

  // skills.sh/owner/repo/slug
  if (host == 'skills.sh' || host == 'www.skills.sh') {
    if (segs.length >= 2 &&
        _isSafeOwnerRepo(segs[0]) &&
        _isSafeOwnerRepo(segs[1])) {
      final owner = segs[0];
      final repo = segs[1].replaceFirst(RegExp(r'\.git$'), '');
      final selector = segs.length >= 3 ? segs[2] : '';
      return ParsedLocalSkillSource(
        kind: kSkillSourceKindMarket,
        rawInput: rawOriginal,
        repoUrl: 'https://github.com/$owner/$repo.git',
        owner: owner,
        repo: repo,
        skillSelector: selector,
        marketName: kSkillMarketSkillsSh,
      );
    }
    return null;
  }

  // clawhub.ai 技能详情页或 zip 下载链接
  if (host == 'clawhub.ai' ||
      host == 'www.clawhub.ai' ||
      host == 'clawhub.com' ||
      host == 'www.clawhub.com') {
    final dlSlug = (u.queryParameters['slug'] ?? '').trim();
    if (u.path.toLowerCase().contains('/download') && dlSlug.isNotEmpty) {
      return ParsedLocalSkillSource(
        kind: kSkillSourceKindMarket,
        rawInput: rawOriginal,
        repoUrl: u.toString(),
        skillSelector: dlSlug,
        marketName: kSkillMarketClawHub,
        isArchive: true,
      );
    }
    var owner = '';
    var slug = '';
    if (segs.length >= 3 && segs[1].toLowerCase() == 'skills') {
      owner = segs[0];
      slug = segs[2];
    } else if (segs.length >= 2 && segs[0].toLowerCase() == 'skills') {
      slug = segs[1];
    } else if (segs.length >= 2) {
      owner = segs[0];
      slug = segs[1];
    } else if (segs.length == 1) {
      slug = segs[0];
    }
    if (slug.isEmpty) return null;
    final downloadUrl =
        'https://clawhub.ai/api/v1/download?slug=${Uri.encodeQueryComponent(slug)}';
    return ParsedLocalSkillSource(
      kind: kSkillSourceKindMarket,
      rawInput: rawOriginal,
      repoUrl: downloadUrl,
      owner: owner,
      skillSelector: slug,
      marketName: kSkillMarketClawHub,
      isArchive: true,
    );
  }

  // 直接归档链接 (.tar.gz / .tgz / .zip)
  final lowerPath = u.path.toLowerCase();
  if (lowerPath.endsWith('.tar.gz') ||
      lowerPath.endsWith('.tgz') ||
      lowerPath.endsWith('.zip')) {
    return ParsedLocalSkillSource(
      kind: kSkillSourceKindArchive,
      rawInput: rawOriginal,
      repoUrl: u.toString(),
      isArchive: true,
    );
  }

  // GitHub 仓库/目录/文件链接
  if (host == 'github.com' || host == 'www.github.com') {
    if (segs.length >= 2 &&
        _isSafeOwnerRepo(segs[0]) &&
        _isSafeOwnerRepo(segs[1].replaceFirst(RegExp(r'\.git$'), ''))) {
      final owner = segs[0];
      final repo = segs[1].replaceFirst(RegExp(r'\.git$'), '');
      var ref = '';
      var subpath = '';
      if (segs.length >= 4 &&
          (segs[2] == 'tree' || segs[2] == 'blob')) {
        ref = segs[3];
        if (segs.length > 4) {
          final tail = List<String>.from(segs.sublist(4));
          if (segs[2] == 'blob' &&
              tail.isNotEmpty &&
              tail.last.toLowerCase() == 'skill.md') {
            tail.removeLast();
          }
          subpath = tail.join('/');
        }
      }
      return ParsedLocalSkillSource(
        kind: kSkillSourceKindGitHub,
        rawInput: rawOriginal,
        repoUrl: 'https://github.com/$owner/$repo.git',
        owner: owner,
        repo: repo,
        ref: ref,
        subpath: subpath,
      );
    }
    return null;
  }

  // 其他通用 HTTPS Git 仓库链接（GitLab / Gitee / Codeberg / 自建公网 Git）
  if (segs.length >= 2) {
    final owner = segs[0];
    final repo = segs[1].replaceFirst(RegExp(r'\.git$'), '');
    return ParsedLocalSkillSource(
      kind: kSkillSourceKindGit,
      rawInput: rawOriginal,
      repoUrl: u.toString(),
      owner: owner,
      repo: repo,
    );
  }
  return null;
}

ParsedLocalSkillSource? _parseGitHubShorthand(
  String target,
  String rawOriginal,
) {
  var work = target;
  var selector = '';
  var ref = '';

  final atIdx = work.indexOf('@');
  if (atIdx > 0) {
    selector = work.substring(atIdx + 1).trim();
    work = work.substring(0, atIdx).trim();
  }
  final hashIdx = work.indexOf('#');
  if (hashIdx > 0) {
    ref = work.substring(hashIdx + 1).trim();
    work = work.substring(0, hashIdx).trim();
  }

  final parts = [
    for (final s in work.split('/'))
      if (s.trim().isNotEmpty) s.trim(),
  ];
  if (parts.length < 2) return null;
  final owner = parts[0];
  final repo = parts[1].replaceFirst(RegExp(r'\.git$'), '');
  if (!_isSafeOwnerRepo(owner) || !_isSafeOwnerRepo(repo)) return null;
  final subpath = parts.length > 2 ? parts.sublist(2).join('/') : '';
  return ParsedLocalSkillSource(
    kind: kSkillSourceKindGitHub,
    rawInput: rawOriginal,
    repoUrl: 'https://github.com/$owner/$repo.git',
    owner: owner,
    repo: repo,
    ref: ref,
    subpath: subpath,
    skillSelector: selector,
  );
}

bool _looksLikeNpxSkillsCommand(String input) {
  final parts = _splitShellArgs(input);
  if (parts.length < 3) return false;
  final first = parts[0].toLowerCase();
  if (first == 'npx' || first == 'pnpx' || first == 'bunx') return true;
  if ((first == 'yarn' || first == 'pnpm') &&
      parts.length >= 4 &&
      parts[1].toLowerCase() == 'dlx') {
    return true;
  }
  if (first == 'skills' &&
      (parts[1].toLowerCase() == 'add' ||
          parts[1].toLowerCase() == 'install')) {
    return true;
  }
  return false;
}

ParsedLocalSkillSource? _parseNpxSkillsCommand(
  String raw, {
  required bool allowLoopback,
}) {
  final args = _splitShellArgs(raw);
  if (args.length < 3) return null;
  var i = 0;
  final first = args[0].toLowerCase();
  if (first == 'npx' || first == 'pnpx' || first == 'bunx') {
    i = 1;
  } else if (first == 'yarn' || first == 'pnpm') {
    i = 2;
  }
  while (i < args.length && args[i].startsWith('-')) {
    if (args[i] == '-p' || args[i] == '--package') {
      i += 2;
    } else {
      i++;
    }
  }
  if (i < args.length &&
      (args[i].toLowerCase() == 'skills' ||
          args[i].toLowerCase().startsWith('skills@'))) {
    i++;
  }
  if (i < args.length &&
      (args[i].toLowerCase() == 'add' ||
          args[i].toLowerCase() == 'install')) {
    i++;
  }

  var target = '';
  var skillSelector = '';
  while (i < args.length) {
    final tok = args[i];
    if (tok == '--skill' || tok == '-s') {
      if (i + 1 < args.length) {
        skillSelector = args[i + 1].trim();
        i += 2;
        continue;
      }
      break;
    }
    if (tok.startsWith('--skill=')) {
      skillSelector = tok.substring('--skill='.length).trim();
      i++;
      continue;
    }
    if (tok.startsWith('-')) {
      i++;
      continue;
    }
    if (target.isEmpty) {
      target = tok;
    }
    i++;
  }
  if (target.isEmpty) return null;
  final parsed = _parseSingleRemoteTarget(
    target,
    raw,
    allowLoopback: allowLoopback,
  );
  if (parsed == null) return null;
  if (skillSelector.isNotEmpty && parsed.skillSelector.isEmpty) {
    return ParsedLocalSkillSource(
      kind: parsed.kind,
      rawInput: raw,
      repoUrl: parsed.repoUrl,
      owner: parsed.owner,
      repo: parsed.repo,
      ref: parsed.ref,
      subpath: parsed.subpath,
      skillSelector: skillSelector,
      marketName: parsed.marketName,
      isArchive: parsed.isArchive,
    );
  }
  return parsed;
}

/// 拦截云元数据主机与（非测试场景下的）回环/内网主机，防止客户端本机拉取被滥用为 SSRF。
void validateLocalRemoteUrl(Uri u, {bool allowLoopback = false}) {
  final host = u.host.trim().toLowerCase();
  if (host.isEmpty) {
    throw const LocalSkillFetchException('远端地址缺少主机名', fallbackToServer: false);
  }
  const cloudMetaHosts = {
    '169.254.169.254',
    '169.254.170.2',
    '100.100.100.200',
    'metadata.google.internal',
    'metadata.goog',
    'fd00:ec2::254',
  };
  if (cloudMetaHosts.contains(host)) {
    throw const LocalSkillFetchException(
      '禁止访问云元数据地址',
      fallbackToServer: false,
    );
  }
  if (allowLoopback) return;
  if (host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal')) {
    throw const LocalSkillFetchException(
      '本机直连仅用于公网技能源，内网地址请改用私有源配置',
      fallbackToServer: false,
    );
  }
}

bool _hasControlChars(String s) {
  for (final code in s.codeUnits) {
    if (code < 0x20 || code == 0x7F) return true;
  }
  return false;
}

bool _isSafeOwnerRepo(String s) => _reOwnerRepoSeg.hasMatch(s);

List<String> _splitShellArgs(String input) {
  final out = <String>[];
  final buf = StringBuffer();
  var inSingle = false;
  var inDouble = false;
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (inSingle) {
      if (ch == "'") {
        inSingle = false;
      } else {
        buf.write(ch);
      }
      continue;
    }
    if (inDouble) {
      if (ch == '"') {
        inDouble = false;
      } else {
        buf.write(ch);
      }
      continue;
    }
    if (ch == "'") {
      inSingle = true;
    } else if (ch == '"') {
      inDouble = true;
    } else if (ch == ' ' || ch == '\t') {
      if (buf.isNotEmpty) {
        out.add(buf.toString());
        buf.clear();
      }
    } else {
      buf.write(ch);
    }
  }
  if (buf.isNotEmpty) out.add(buf.toString());
  return out;
}
