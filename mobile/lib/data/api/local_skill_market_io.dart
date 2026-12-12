import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/skill_models.dart';
import 'local_proxy_io.dart';
import 'local_skill_market.dart';

const _discoveryTimeout = Duration(seconds: 8);
const _discoveryMaxResponseBytes = 2 << 20; // 2 MiB
const _metaEnrichTimeout = Duration(seconds: 3);
const _metaMaxReadBytes = 24 << 10; // 24 KiB
const _metaMaxConcurrency = 8;
const _descCacheTtl = Duration(hours: 6);
const _descEmptyCacheTtl = Duration(minutes: 20);
const _descCacheMaxEntries = 2048;

class _DescCacheEntry {
  const _DescCacheEntry(this.description, this.expiresAt);
  final String description;
  final DateTime expiresAt;
}

final Map<String, _DescCacheEntry> _descCache = <String, _DescCacheEntry>{};

bool get supportsLocalSkillMarket =>
    Platform.isWindows || Platform.isMacOS || Platform.isLinux;

Future<SkillSearchResponse> discoverSkillsLocally({
  required String query,
  String source = 'all',
  int limit = 20,
  bool enableSkillsSh = true,
  bool enableClawHub = true,
  String skillsShSearchUrl = kDefaultSkillsShSearchUrl,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
}) async {
  final trimmedQuery = query.trim();
  final normSource = source.trim().toLowerCase();
  final effectiveLimit = limit.clamp(1, 50);

  var wantSkillsSh = false;
  var wantClawHub = false;
  switch (normSource) {
    case '':
    case 'all':
      wantSkillsSh = true;
      wantClawHub = true;
    case 'skills.sh':
    case 'skills_sh':
    case 'skillssh':
      wantSkillsSh = true;
    case 'clawhub':
      wantClawHub = true;
    default:
      wantSkillsSh = true;
      wantClawHub = true;
  }

  final warnings = <String>[];
  if (wantSkillsSh && !enableSkillsSh) {
    wantSkillsSh = false;
    warnings.add('skills.sh discovery is disabled in settings');
  }
  if (wantClawHub && !enableClawHub) {
    wantClawHub = false;
    warnings.add('clawhub discovery is disabled in settings');
  }

  if (!wantSkillsSh && !wantClawHub) {
    return SkillSearchResponse(
      query: trimmedQuery,
      enabled: true,
      items: const [],
      warnings: warnings,
      fetchedLocally: true,
    );
  }

  final client = await createLocalProxyHttpClient(
    connectionTimeout: _discoveryTimeout,
  );
  try {
    final allHits = <SkillSearchResult>[];
    final futures = <Future<void>>[];

    if (wantSkillsSh) {
      futures.add(() async {
        try {
          final uri = _buildDiscoveryUri(
            skillsShSearchUrl,
            trimmedQuery,
            effectiveLimit,
          );
          final raw = await _fetchBoundedText(
            client,
            uri,
            accept: 'application/json',
            maxBytes: _discoveryMaxResponseBytes,
            timeout: _discoveryTimeout,
          );
          final objs = extractLocalDiscoveryObjects(raw);
          allHits.addAll(parseSkillsShSearchObjects(objs));
        } catch (e) {
          warnings.add('skills.sh search failed: $e');
        }
      }());
    }

    if (wantClawHub) {
      futures.add(() async {
        try {
          final uri = _buildDiscoveryUri(
            clawHubSearchUrl,
            trimmedQuery,
            effectiveLimit,
          );
          final raw = await _fetchBoundedText(
            client,
            uri,
            accept: 'application/json',
            maxBytes: _discoveryMaxResponseBytes,
            timeout: _discoveryTimeout,
          );
          final objs = extractLocalDiscoveryObjects(raw);
          allHits.addAll(parseClawHubSearchObjects(objs));
        } catch (e) {
          warnings.add('clawhub search failed: $e');
        }
      }());
    }

    await Future.wait(futures);

    final deduped = mergeAndRankLocalDiscoveryResults(
      allHits,
      limit: effectiveLimit,
    );
    final enriched = await _enrichSkillsShDescriptions(
      client,
      deduped,
      skillsShSearchUrl: skillsShSearchUrl,
    );

    warnings.sort();
    return SkillSearchResponse(
      query: trimmedQuery,
      enabled: true,
      items: enriched,
      warnings: warnings,
      fetchedLocally: true,
    );
  } finally {
    client.close(force: true);
  }
}

Future<String> resolveLocalClawHubFederatedSpec({
  required String owner,
  required String slug,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
}) async {
  final wantOwner = owner.trim().toLowerCase();
  final wantSlug = slug.trim().toLowerCase();
  if (wantSlug.isEmpty) return '';
  final client = await createLocalProxyHttpClient(
    connectionTimeout: _discoveryTimeout,
  );
  try {
    final uri = _buildDiscoveryUri(
      clawHubSearchUrl,
      '$owner $slug'.trim(),
      8,
    );
    final raw = await _fetchBoundedText(
      client,
      uri,
      accept: 'application/json',
      maxBytes: _discoveryMaxResponseBytes,
      timeout: _discoveryTimeout,
    );
    final hits = parseClawHubSearchObjects(extractLocalDiscoveryObjects(raw));
    for (final h in hits) {
      if (h.slug.trim().toLowerCase() != wantSlug) continue;
      if (wantOwner.isNotEmpty &&
          h.author.trim().isNotEmpty &&
          h.author.trim().toLowerCase() != wantOwner) {
        continue;
      }
      final spec = h.installSpec.trim();
      if (spec.isNotEmpty && !spec.toLowerCase().contains('clawhub.ai')) {
        return spec;
      }
    }
    return '';
  } catch (_) {
    return '';
  } finally {
    client.close(force: true);
  }
}

Uri _buildDiscoveryUri(String base, String query, int limit) {
  final parsed = Uri.parse(base);
  final qp = Map<String, String>.from(parsed.queryParameters);
  if (query.isNotEmpty) {
    qp['q'] = query;
  }
  if (limit > 0) {
    qp['limit'] = '$limit';
  }
  return parsed.replace(queryParameters: qp);
}

Future<String> _fetchBoundedText(
  HttpClient client,
  Uri uri, {
  required String accept,
  required int maxBytes,
  required Duration timeout,
}) async {
  final req = await client.getUrl(uri).timeout(timeout);
  req.headers.set(HttpHeaders.acceptHeader, accept);
  req.headers.set(HttpHeaders.userAgentHeader, 'agent-status-desktop/1.0');
  final resp = await req.close().timeout(timeout);
  if (resp.statusCode < 200 || resp.statusCode >= 300) {
    await resp.drain<void>().timeout(
      const Duration(seconds: 1),
      onTimeout: () {},
    );
    throw HttpException('upstream HTTP ${resp.statusCode}', uri: uri);
  }
  final bytes = <int>[];
  await for (final chunk in resp.timeout(timeout)) {
    final remaining = maxBytes - bytes.length;
    if (remaining <= 0) break;
    if (chunk.length <= remaining) {
      bytes.addAll(chunk);
    } else {
      bytes.addAll(chunk.sublist(0, remaining));
      break;
    }
  }
  return utf8.decode(bytes, allowMalformed: true);
}

Uri? _resolveSkillsShDetailUri(
  SkillSearchResult item, {
  required String skillsShSearchUrl,
}) {
  final searchUri = Uri.tryParse(skillsShSearchUrl);
  if (searchUri == null || searchUri.scheme.isEmpty || searchUri.host.isEmpty) {
    return null;
  }
  final searchHost = searchUri.host.toLowerCase();
  final isOfficial = searchHost == 'skills.sh' || searchHost == 'www.skills.sh';

  final rawHomepage = item.homepageUrl.trim();
  if (rawHomepage.isNotEmpty) {
    final u = Uri.tryParse(rawHomepage);
    if (u != null && u.path.isNotEmpty && u.path != '/') {
      final uHost = u.host.toLowerCase();
      if (isOfficial) {
        if (uHost == 'skills.sh' || uHost == 'www.skills.sh') {
          return u;
        }
      } else {
        return u.replace(
          scheme: searchUri.scheme,
          host: searchUri.host,
          port: searchUri.hasPort ? searchUri.port : null,
        );
      }
    }
  }
  final repo = item.repo.trim().replaceAll(RegExp(r'^/+|/+$'), '');
  final slug = item.slug.trim().replaceAll(RegExp(r'^/+|/+$'), '');
  if (repo.isNotEmpty && slug.isNotEmpty) {
    return searchUri.replace(path: '/$repo/$slug', queryParameters: null);
  }
  return null;
}

String? _getCachedDesc(String key) {
  final entry = _descCache[key];
  if (entry == null) return null;
  if (DateTime.now().isAfter(entry.expiresAt)) {
    _descCache.remove(key);
    return null;
  }
  return entry.description;
}

void _putCachedDesc(String key, String desc) {
  final now = DateTime.now();
  if (_descCache.length >= _descCacheMaxEntries) {
    _descCache.removeWhere((_, v) => now.isAfter(v.expiresAt));
    if (_descCache.length >= _descCacheMaxEntries) {
      final toRemove = _descCache.keys.take(_descCacheMaxEntries ~/ 4).toList();
      for (final k in toRemove) {
        _descCache.remove(k);
      }
    }
  }
  _descCache[key] = _DescCacheEntry(
    desc,
    now.add(desc.isEmpty ? _descEmptyCacheTtl : _descCacheTtl),
  );
}

Future<List<SkillSearchResult>> _enrichSkillsShDescriptions(
  HttpClient client,
  List<SkillSearchResult> items, {
  required String skillsShSearchUrl,
}) async {
  final result = List<SkillSearchResult>.from(items);
  final pending = <(int, Uri)>[];

  for (var i = 0; i < result.length; i++) {
    final item = result[i];
    if (item.market != kSkillMarketSkillsSh ||
        item.description.trim().isNotEmpty) {
      continue;
    }
    final detailUri = _resolveSkillsShDetailUri(
      item,
      skillsShSearchUrl: skillsShSearchUrl,
    );
    if (detailUri == null) continue;
    final cached = _getCachedDesc(detailUri.toString());
    if (cached != null) {
      if (cached.isNotEmpty) {
        result[i] = _withDescription(item, cached);
      }
      continue;
    }
    pending.add((i, detailUri));
  }

  if (pending.isEmpty) return result;

  final deadline = DateTime.now().add(_metaEnrichTimeout);
  var cursor = 0;

  Future<void> worker() async {
    while (true) {
      if (cursor >= pending.length) return;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return;
      final job = pending[cursor++];
      try {
        final html = await _fetchBoundedText(
          client,
          job.$2,
          accept: 'text/html,application/xhtml+xml',
          maxBytes: _metaMaxReadBytes,
          timeout: remaining,
        );
        final desc = extractHtmlMetaDescription(html);
        _putCachedDesc(job.$2.toString(), desc);
        if (desc.isNotEmpty) {
          result[job.$1] = _withDescription(result[job.$1], desc);
        }
      } on HttpException catch (e) {
        if (e.message.contains('404')) {
          _putCachedDesc(job.$2.toString(), '');
        }
      } catch (_) {}
    }
  }

  final workerCount = pending.length < _metaMaxConcurrency
      ? pending.length
      : _metaMaxConcurrency;
  await Future.wait([for (var w = 0; w < workerCount; w++) worker()]);
  return result;
}

SkillSearchResult _withDescription(SkillSearchResult item, String desc) {
  return SkillSearchResult(
    id: item.id,
    name: item.name,
    slug: item.slug,
    description: desc,
    market: item.market,
    author: item.author,
    repo: item.repo,
    subpath: item.subpath,
    installSpec: item.installSpec,
    homepageUrl: item.homepageUrl,
    stars: item.stars,
    installs: item.installs,
    tags: item.tags,
    updatedAt: item.updatedAt,
  );
}
