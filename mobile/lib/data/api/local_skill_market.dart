import 'dart:convert';

import '../models/skill_models.dart';
import 'local_skill_market_stub.dart'
    if (dart.library.io) 'local_skill_market_io.dart' as impl;

/// 默认公开技能市场搜索接口地址（与服务端 `skills_discovery.go` 保持一致）。
const String kDefaultSkillsShSearchUrl = 'https://skills.sh/api/search';
const String kDefaultClawHubSearchUrl = 'https://clawhub.ai/api/v1/search';

/// 当前运行平台是否支持由客户端本机直连公开技能市场（桌面端 IO 支持，Web 端回退服务端）。
bool get supportsLocalSkillMarket => impl.supportsLocalSkillMarket;

/// 在桌面端经本机网络/系统代理直接搜索公开技能市场，避免经过海外访问较慢的中心服务端。
Future<SkillSearchResponse> discoverSkillsLocally({
  required String query,
  String source = 'all',
  int limit = 20,
  bool enableSkillsSh = true,
  bool enableClawHub = true,
  String skillsShSearchUrl = kDefaultSkillsShSearchUrl,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
}) {
  return impl.discoverSkillsLocally(
    query: query,
    source: source,
    limit: limit,
    enableSkillsSh: enableSkillsSh,
    enableClawHub: enableClawHub,
    skillsShSearchUrl: skillsShSearchUrl,
    clawHubSearchUrl: clawHubSearchUrl,
  );
}

/// 根据 ClawHub 联合索引反查外部技能（如 skills.sh）的真实上游安装标识。
Future<String> resolveLocalClawHubFederatedSpec({
  required String owner,
  required String slug,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
}) {
  return impl.resolveLocalClawHubFederatedSpec(
    owner: owner,
    slug: slug,
    clawHubSearchUrl: clawHubSearchUrl,
  );
}

// ---- 纯解析、去重排序与 HTML 元信息提取（跨平台共用，便于单测） ----

List<Map<String, dynamic>> extractLocalDiscoveryObjects(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const [];
  final decoded = jsonDecode(trimmed);
  if (decoded is List) {
    return [
      for (final elem in decoded)
        if (elem is Map) elem.cast<String, dynamic>(),
    ];
  }
  if (decoded is Map) {
    for (final key in const ['skills', 'results', 'items', 'data']) {
      final v = decoded[key];
      if (v is List) {
        return [
          for (final elem in v)
            if (elem is Map) elem.cast<String, dynamic>(),
        ];
      }
    }
  }
  return const [];
}

List<SkillSearchResult> parseSkillsShSearchObjects(
  List<Map<String, dynamic>> objs,
) {
  final out = <SkillSearchResult>[];
  for (final obj in objs) {
    final name0 = _firstMapString(obj, const ['name', 'title', 'skillId', 'slug']);
    final skillId = _firstMapString(obj, const ['skillId', 'slug', 'name']);
    var source =
        _firstMapString(obj, const ['source', 'repo', 'repository', 'topSource']);
    if (source.isEmpty) {
      final owner = _firstMapString(obj, const ['owner', 'author']);
      final repoName = _firstMapString(obj, const ['repoName']);
      if (owner.isNotEmpty && repoName.isNotEmpty) {
        source = '$owner/$repoName';
      }
    }
    var id = _firstMapString(obj, const ['id']);
    if (id.isEmpty) {
      if (source.isNotEmpty && skillId.isNotEmpty) {
        id = '$source/$skillId';
      } else {
        id = skillId.isNotEmpty ? skillId : name0;
      }
    }
    final slug = slugifySkillMarketName(skillId.isNotEmpty ? skillId : name0);
    var author = _firstMapString(obj, const ['author', 'owner']);
    if (author.isEmpty && source.contains('/')) {
      author = source.split('/').first;
    }
    final subpath = _firstMapString(obj, const ['subpath', 'path']);
    var installSpec = _firstMapString(obj, const ['install_spec', 'installSpec']);
    if (installSpec.isEmpty) {
      if (source.isNotEmpty && slug.isNotEmpty) {
        installSpec = '$source@$slug';
      } else if (source.isNotEmpty) {
        installSpec = source;
      } else {
        installSpec = id;
      }
    }
    if (name0.isEmpty && installSpec.isEmpty) continue;
    final name = name0.isNotEmpty ? name0 : slug;
    var homepage =
        _firstMapString(obj, const ['homepage_url', 'homepageUrl', 'url']);
    if (homepage.isEmpty && source.isNotEmpty && skillId.isNotEmpty) {
      homepage =
          'https://skills.sh/${_trimSlashes(source)}/${_trimSlashes(skillId)}';
    }
    out.add(
      SkillSearchResult(
        id: id,
        name: name,
        slug: slug,
        description: _firstMapString(obj, const ['description', 'summary']),
        market: kSkillMarketSkillsSh,
        author: author,
        repo: source,
        subpath: subpath,
        installSpec: installSpec,
        homepageUrl: homepage,
        stars: _firstMapInt(obj, const ['stars', 'stargazers_count']),
        installs:
            _firstMapInt(obj, const ['installs', 'downloads', 'installCount']),
        tags: _firstMapStringList(obj, const ['tags', 'keywords']),
        updatedAt: _firstMapTime(obj, const ['updated_at', 'updatedAt']),
      ),
    );
  }
  return out;
}

List<SkillSearchResult> parseClawHubSearchObjects(
  List<Map<String, dynamic>> objs,
) {
  final out = <SkillSearchResult>[];
  for (final obj in objs) {
    final rawSlug = _firstMapString(obj, const ['slug', 'id', 'name']);
    final name0 = _firstMapString(
      obj,
      const ['displayName', 'display_name', 'name', 'title', 'slug'],
    );
    final installObj = _asMap(obj['install']);
    final linksObj = _asMap(obj['links']);
    final sidObj = _asMap(obj['sourceIdentity']);
    final metricsObj = _asMap(obj['metrics']);
    final nativeObj = _asMap(obj['native']);

    final installKind = _firstMapString(installObj, const ['kind']).toLowerCase();
    final installSourceUrl =
        _firstMapString(installObj, const ['sourceUrl', 'source_url']);
    final canonicalPath = _firstNonEmpty([
      _firstMapString(linksObj, const ['canonical']),
      _firstMapString(obj, const ['canonicalUrl', 'canonical_url']),
    ]);
    final sourceLink = _firstMapString(linksObj, const ['source']);
    final sidOwner = _firstMapString(sidObj, const ['owner']);
    final sidRepo = _firstMapString(sidObj, const ['repo']);
    final sourceTag = _firstMapString(obj, const ['source']).toLowerCase();

    var author = _firstMapString(
      obj,
      const ['owner', 'author', 'handle', 'ownerHandle'],
    );
    if (author.isEmpty) {
      author = _firstMapString(
        _asMap(obj['owner']),
        const ['handle', 'username', 'name'],
      );
    }
    if (author.isEmpty && nativeObj.isNotEmpty) {
      author = _firstMapString(nativeObj, const ['ownerHandle']);
      if (author.isEmpty) {
        author = _firstMapString(
          _asMap(nativeObj['owner']),
          const ['handle', 'username', 'name'],
        );
      }
    }
    author = _firstNonEmpty([author, sidOwner]);

    var repo = _firstMapString(
      obj,
      const ['repo', 'repository', 'repo_url', 'repoUrl', 'github'],
    );
    if (repo.isEmpty && sidOwner.isNotEmpty && sidRepo.isNotEmpty) {
      repo = '$sidOwner/$sidRepo';
    }
    final subpath = _firstMapString(obj, const ['subpath', 'path']);
    var homepage =
        _firstMapString(obj, const ['homepage_url', 'homepageUrl', 'url']);
    if (homepage.isEmpty) {
      homepage = _firstNonEmpty([sourceLink, installSourceUrl]);
    }
    if (homepage.isEmpty && canonicalPath.isNotEmpty) {
      homepage = canonicalPath.startsWith('/')
          ? 'https://clawhub.ai$canonicalPath'
          : canonicalPath;
    }
    if (homepage.isEmpty && rawSlug.isNotEmpty) {
      homepage = author.isNotEmpty
          ? 'https://clawhub.ai/${Uri.encodeComponent(author)}/skills/${Uri.encodeComponent(rawSlug)}'
          : 'https://clawhub.ai/skills/${Uri.encodeComponent(rawSlug)}';
    }
    final slug = slugifySkillMarketName(rawSlug.isNotEmpty ? rawSlug : name0);
    var installSpec = _firstMapString(obj, const ['install_spec', 'installSpec']);
    if (installSpec.isEmpty) {
      final isSkillsShFederated =
          installKind == 'skills-sh' || sourceTag == 'skills-sh';
      if (isSkillsShFederated && repo.isNotEmpty && rawSlug.isNotEmpty) {
        installSpec = '$repo@$rawSlug';
      } else if (isSkillsShFederated && installSourceUrl.isNotEmpty) {
        installSpec = installSourceUrl;
      } else if (repo.isNotEmpty) {
        installSpec = repo;
        if (subpath.isNotEmpty &&
            !repo.contains('@') &&
            !repo.startsWith('http')) {
          installSpec = '$repo/${subpath.replaceFirst(RegExp(r'^/+'), '')}';
        }
      } else if (installSourceUrl.isNotEmpty) {
        installSpec = installSourceUrl;
      } else if (homepage.isNotEmpty) {
        installSpec = homepage;
      } else {
        installSpec = rawSlug;
      }
    }
    if (name0.isEmpty && installSpec.isEmpty) continue;
    final name = name0.isNotEmpty ? name0 : slug;

    var stars = _firstMapInt(obj, const ['stars', 'starCount']);
    var installs =
        _firstMapInt(obj, const ['installs', 'downloads', 'downloadCount']);
    final statsObj = _asMap(obj['stats']);
    if (statsObj.isNotEmpty) {
      if (stars == 0) stars = _firstMapInt(statsObj, const ['stars']);
      if (installs == 0) {
        installs = _firstMapInt(
          statsObj,
          const ['installsAllTime', 'installs', 'downloads'],
        );
      }
    }
    final nativeSkill = _asMap(nativeObj['skill']);
    final nativeStats = _asMap(nativeSkill['stats']);
    if (nativeStats.isNotEmpty) {
      if (stars == 0) stars = _firstMapInt(nativeStats, const ['stars']);
      if (installs == 0) {
        installs = _firstMapInt(
          nativeStats,
          const ['installsAllTime', 'installs', 'downloads'],
        );
      }
    }
    if (installs == 0 && sidObj.isNotEmpty) {
      installs = _firstMapInt(sidObj, const ['lifetimeInstalls']);
    }
    var updatedAt = _firstMapTime(obj, const ['updatedAt', 'updated_at']);
    updatedAt ??= _firstMapTime(metricsObj, const ['updatedAt', 'updated_at']);

    var tags = _firstMapStringList(obj, const ['tags', 'keywords', 'categories']);
    if (tags.isEmpty && nativeSkill.isNotEmpty) {
      tags = _firstMapStringList(nativeSkill, const ['topics', 'categories']);
    }
    tags = _normalizeDiscoveryTags(tags, 4);

    out.add(
      SkillSearchResult(
        id: _firstNonEmpty([_firstMapString(obj, const ['id']), rawSlug, name]),
        name: name,
        slug: slug,
        description: _firstMapString(obj, const ['summary', 'description']),
        market: kSkillMarketClawHub,
        author: author,
        repo: repo,
        subpath: subpath,
        installSpec: installSpec,
        homepageUrl: homepage,
        stars: stars,
        installs: installs,
        tags: tags,
        updatedAt: updatedAt,
      ),
    );
  }
  return out;
}

/// 跨市场去重、合并元信息并按热度降序裁剪（与服务端 `handleSkillDiscover` 算法一致）。
List<SkillSearchResult> mergeAndRankLocalDiscoveryResults(
  List<SkillSearchResult> allHits, {
  required int limit,
}) {
  final seenIdx = <String, int>{};
  final deduped = <SkillSearchResult>[];
  for (final item in allHits) {
    final specKey = item.installSpec.trim().toLowerCase();
    final key = specKey.isNotEmpty
        ? '$specKey|${item.slug.toLowerCase()}'
        : '${item.market}|$specKey|${item.slug.toLowerCase()}';
    final existingIdx = seenIdx[key];
    if (existingIdx != null) {
      final cur = deduped[existingIdx];
      deduped[existingIdx] = SkillSearchResult(
        id: cur.id,
        name: cur.name,
        slug: cur.slug,
        description:
            cur.description.isNotEmpty ? cur.description : item.description,
        market: cur.market,
        author: cur.author.isNotEmpty ? cur.author : item.author,
        repo: cur.repo.isNotEmpty ? cur.repo : item.repo,
        subpath: cur.subpath.isNotEmpty ? cur.subpath : item.subpath,
        installSpec: cur.installSpec,
        homepageUrl:
            cur.homepageUrl.isNotEmpty ? cur.homepageUrl : item.homepageUrl,
        stars: item.stars > cur.stars ? item.stars : cur.stars,
        installs: item.installs > cur.installs ? item.installs : cur.installs,
        tags: cur.tags.isNotEmpty ? cur.tags : item.tags,
        updatedAt: cur.updatedAt ?? item.updatedAt,
      );
      continue;
    }
    seenIdx[key] = deduped.length;
    deduped.add(item);
  }

  deduped.sort((a, b) {
    final scoreA = a.installs + a.stars * 5;
    final scoreB = b.installs + b.stars * 5;
    if (scoreA != scoreB) return scoreB.compareTo(scoreA);
    return a.name.compareTo(b.name);
  });
  if (deduped.length > limit) {
    return deduped.sublist(0, limit);
  }
  return deduped;
}

final _htmlMetaTagRe = RegExp(r'<meta\b[^>]*>', caseSensitive: false);
final _htmlMetaAttrRe = RegExp(
  r'''([a-zA-Z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
  caseSensitive: false,
);

/// 从 skills.sh 详情页 `<head>` 提取 `<meta description>` 或 `og:description`。
String extractHtmlMetaDescription(String rawHtml) {
  if (rawHtml.isEmpty) return '';
  var fallbackOg = '';
  for (final match in _htmlMetaTagRe.allMatches(rawHtml)) {
    final tag = match.group(0) ?? '';
    var nameVal = '';
    var propVal = '';
    var contentVal = '';
    for (final attr in _htmlMetaAttrRe.allMatches(tag)) {
      final k = (attr.group(1) ?? '').trim().toLowerCase();
      final v = attr.group(2) ?? attr.group(3) ?? '';
      switch (k) {
        case 'name':
          nameVal = v.trim().toLowerCase();
        case 'property':
          propVal = v.trim().toLowerCase();
        case 'content':
          contentVal = v;
      }
    }
    if (contentVal.isEmpty) continue;
    final cleaned = _cleanSkillMetaDescription(contentVal);
    if (cleaned.isEmpty) continue;
    if (nameVal == 'description') return cleaned;
    if (propVal == 'og:description' && fallbackOg.isEmpty) {
      fallbackOg = cleaned;
    }
  }
  return fallbackOg;
}

String _cleanSkillMetaDescription(String raw) {
  final decoded = _decodeBasicHtmlEntities(raw);
  final s = decoded.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (s.isEmpty) return '';
  final lower = s.toLowerCase();
  if (lower.startsWith('the agent skills directory') ||
      lower.startsWith('discover and install skills') ||
      lower.startsWith('browse skills')) {
    return '';
  }
  return s;
}

String _decodeBasicHtmlEntities(String input) {
  var s = input
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&#x27;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&nbsp;', ' ');
  s = s.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
    final code = int.tryParse(m.group(1)!);
    return code != null && code > 0 && code <= 0x10FFFF
        ? String.fromCharCode(code)
        : m.group(0)!;
  });
  s = s.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    return code != null && code > 0 && code <= 0x10FFFF
        ? String.fromCharCode(code)
        : m.group(0)!;
  });
  return s;
}

String slugifySkillMarketName(String raw) {
  final s = raw.trim().toLowerCase();
  if (s.isEmpty) return '';
  final buf = StringBuffer();
  var lastDash = false;
  for (final code in s.runes) {
    final isAlphaNum = (code >= 0x61 && code <= 0x7A) ||
        (code >= 0x30 && code <= 0x39);
    if (isAlphaNum) {
      buf.writeCharCode(code);
      lastDash = false;
    } else if (code == 0x2D ||
        code == 0x5F ||
        code == 0x20 ||
        code == 0x2E ||
        code == 0x2F) {
      if (buf.isNotEmpty && !lastDash) {
        buf.write('-');
        lastDash = true;
      }
    }
    if (buf.length >= 64) break;
  }
  var out = buf.toString().replaceAll(RegExp(r'^[-_]+|[-_]+$'), '');
  if (out.length > 64) {
    out = out.substring(0, 64).replaceAll(RegExp(r'^[-_]+|[-_]+$'), '');
  }
  return out;
}

String _trimSlashes(String s) => s.trim().replaceAll(RegExp(r'^/+|/+$'), '');

String _firstNonEmpty(List<String> vals) {
  for (final v in vals) {
    final t = v.trim();
    if (t.isNotEmpty) return t;
  }
  return '';
}

Map<String, dynamic> _asMap(dynamic raw) {
  if (raw is Map) return raw.cast<String, dynamic>();
  return const {};
}

String _firstMapString(Map<String, dynamic> m, List<String> keys) {
  for (final k in keys) {
    final v = m[k];
    if (v is String && v.trim().isNotEmpty) return v.trim();
  }
  return '';
}

int _firstMapInt(Map<String, dynamic> m, List<String> keys) {
  for (final k in keys) {
    final v = m[k];
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) {
      final parsed = int.tryParse(v.trim());
      if (parsed != null) return parsed;
    }
  }
  return 0;
}

List<String> _firstMapStringList(Map<String, dynamic> m, List<String> keys) {
  for (final k in keys) {
    final v = m[k];
    if (v is List) {
      final out = <String>[];
      for (final elem in v) {
        if (elem is String && elem.trim().isNotEmpty) {
          out.add(elem.trim());
        }
      }
      if (out.isNotEmpty) return out;
    }
  }
  return const [];
}

DateTime? _firstMapTime(Map<String, dynamic> m, List<String> keys) {
  for (final k in keys) {
    final v = m[k];
    if (v is String && v.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(v.trim());
      if (parsed != null) return parsed.toUtc();
    } else if (v is num) {
      if (v > 1000000000000) {
        return DateTime.fromMillisecondsSinceEpoch(v.toInt(), isUtc: true);
      }
      if (v > 1000000000) {
        return DateTime.fromMillisecondsSinceEpoch(
          v.toInt() * 1000,
          isUtc: true,
        );
      }
    }
  }
  return null;
}

List<String> _normalizeDiscoveryTags(List<String> raw, int maxCount) {
  if (raw.isEmpty) return const [];
  final seen = <String>{};
  final out = <String>[];
  for (final t in raw) {
    final clean = t.trim();
    if (clean.isEmpty) continue;
    if (seen.add(clean.toLowerCase())) {
      out.add(clean);
      if (maxCount > 0 && out.length >= maxCount) break;
    }
  }
  return out;
}
