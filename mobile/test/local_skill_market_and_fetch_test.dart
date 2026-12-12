import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/api/local_proxy.dart';
import 'package:qingya/data/api/local_skill_fetcher.dart';
import 'package:qingya/data/api/local_skill_market.dart';
import 'package:qingya/data/api/local_skill_tar.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/models/skill_models.dart';
import 'package:qingya/data/prefs/active_connection.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/skill_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSkillRepository extends SkillRepository {
  _TestSkillRepository(
    super.ref, {
    required http.Client httpClient,
    this.mockLocalSearch,
    this.mockLocalFetch,
    this.enableLocalMarket = true,
    this.enableLocalFetch = true,
  }) : _httpClient = httpClient {
    state = const SkillState(
      initialized: true,
      config: SkillConfigSnapshot(
        version: 1,
        settings: SkillSettings(
          enablePublicMarkets: true,
          enableSkillsSh: true,
          enableClawHub: true,
        ),
      ),
    );
  }

  final http.Client _httpClient;
  final Future<SkillSearchResponse> Function({
    required String query,
    required String source,
    required bool enableSkillsSh,
    required bool enableClawHub,
  })? mockLocalSearch;
  final Future<LocalSkillFetchOutcome> Function(SkillFetchRequest req)?
      mockLocalFetch;
  final bool enableLocalMarket;
  final bool enableLocalFetch;

  @override
  RestClient createRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey, httpClient: _httpClient);

  @override
  bool get canUseLocalSkillMarket => enableLocalMarket;

  @override
  Future<SkillSearchResponse> runLocalSkillMarketSearch({
    required String query,
    required String source,
    required bool enableSkillsSh,
    required bool enableClawHub,
  }) {
    if (mockLocalSearch != null) {
      return mockLocalSearch!(
        query: query,
        source: source,
        enableSkillsSh: enableSkillsSh,
        enableClawHub: enableClawHub,
      );
    }
    return super.runLocalSkillMarketSearch(
      query: query,
      source: source,
      enableSkillsSh: enableSkillsSh,
      enableClawHub: enableClawHub,
    );
  }

  @override
  bool get canUseLocalSkillFetch => enableLocalFetch;

  @override
  Future<LocalSkillFetchOutcome> runLocalSkillFetch(SkillFetchRequest req) {
    if (mockLocalFetch != null) {
      return mockLocalFetch!(req);
    }
    return super.runLocalSkillFetch(req);
  }
}

Future<ProviderContainer> _makeOnlineContainer({
  required http.Client httpClient,
  Future<SkillSearchResponse> Function({
    required String query,
    required String source,
    required bool enableSkillsSh,
    required bool enableClawHub,
  })? mockLocalSearch,
  Future<LocalSkillFetchOutcome> Function(SkillFetchRequest req)?
      mockLocalFetch,
  bool enableLocalMarket = true,
  bool enableLocalFetch = true,
}) async {
  SharedPreferences.setMockInitialValues({
    'base_url': 'https://server.example.com',
    'api_key': 'test-secret-key',
    'demo_mode': false,
    'connection_mode': 'online',
  });
  final prefs = await SharedPreferences.getInstance();
  return ProviderContainer(
    overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      activeConnectionProvider.overrideWithValue(
        const ActiveConnection(
          mode: ConnectionMode.online,
          baseUrl: 'https://server.example.com',
          apiKey: 'test-secret-key',
          isReady: true,
          demoMode: false,
        ),
      ),
      skillRepositoryProvider.overrideWith(
        (ref) => _TestSkillRepository(
          ref,
          httpClient: httpClient,
          mockLocalSearch: mockLocalSearch,
          mockLocalFetch: mockLocalFetch,
          enableLocalMarket: enableLocalMarket,
          enableLocalFetch: enableLocalFetch,
        ),
      ),
    ],
  );
}

void main() {
  group('Local proxy parsing & bypass rules', () {
    test('parses env proxy and Windows / macOS proxy formats cleanly', () {
      final envCfg = parseEnvProxyMap({
        'HTTPS_PROXY': 'http://127.0.0.1:7897',
        'NO_PROXY': '*.corp.local, example.internal',
      });
      expect(envCfg.hasProxy, isTrue);
      expect(
        envCfg.findProxyDirective(Uri.parse('https://skills.sh/api/search')),
        'PROXY 127.0.0.1:7897; DIRECT',
      );
      expect(
        envCfg.findProxyDirective(Uri.parse('http://127.0.0.1:29135/api')),
        'DIRECT',
      );
      expect(
        envCfg.findProxyDirective(Uri.parse('https://git.corp.local/a/b')),
        'DIRECT',
      );

      final winCfg = parseWindowsProxyServer(
        'http=127.0.0.1:7890;https=127.0.0.1:7891;socks=127.0.0.1:7892',
        'localhost;*.lan;<local>',
      );
      expect(winCfg.httpProxy, 'http://127.0.0.1:7890');
      expect(winCfg.httpsProxy, 'http://127.0.0.1:7891');
      expect(winCfg.allProxy, 'socks5://127.0.0.1:7892');
      expect(
        winCfg.findProxyDirective(Uri.parse('https://github.com/a/b')),
        'PROXY 127.0.0.1:7891; DIRECT',
      );

      final macCfg = parseScutilProxyOutput('''
<dictionary> {
  HTTPEnable : 1
  HTTPPort : 7897
  HTTPProxy : 127.0.0.1
  HTTPSEnable : 1
  HTTPSPort : 7897
  HTTPSProxy : 127.0.0.1
  ExceptionsList : <array> {
    0 : *.local
    1 : 169.254/16
  }
}
''');
      expect(macCfg.hasProxy, isTrue);
      expect(macCfg.httpsProxy, 'http://127.0.0.1:7897');
    });

    test('ignores socks-only proxy for Dart HttpClient.findProxy', () {
      final cfg = parseEnvProxyMap({'ALL_PROXY': 'socks5://127.0.0.1:1080'});
      expect(cfg.hasProxy, isTrue);
      expect(
        cfg.findProxyDirective(Uri.parse('https://skills.sh/api/search')),
        'DIRECT',
      );
    });
  });

  group('Pure-Dart USTAR/PAX tar encoder', () {
    test('produces valid tar.gz with ASCII and UTF-8 long paths', () async {
      final longUtf8Path =
          'references/${'中文目录名称_' * 8}guide_with_long_name_for_pax_header_validation.md';
      final tarBytes = encodeLocalSkillTar([
        LocalSkillTarEntry(
          relativePath: 'SKILL.md',
          bytes: Uint8List.fromList(utf8.encode('---\nname: demo\n---\n# Hi\n')),
        ),
        LocalSkillTarEntry(
          relativePath: longUtf8Path,
          bytes: Uint8List.fromList(utf8.encode('hello pax')),
        ),
      ]);
      // 必须按 512 字节块对齐并含 1024 字节尾部零块
      expect(tarBytes.length % 512, 0);
      expect(tarBytes.length, greaterThan(2048));

      final gzBytes = Uint8List.fromList(gzip.encode(tarBytes));
      expect(gzBytes[0], 0x1F);
      expect(gzBytes[1], 0x8B);

      // 若系统存在 tar 命令，用真实 tar -tzf 交叉验证归档完整性
      final tmp = await Directory.systemTemp.createTemp('qingya-tar-test-');
      try {
        final f = File('${tmp.path}/bundle.tar.gz');
        await f.writeAsBytes(gzBytes);
        final res = await Process.run('tar', ['-tzf', f.path]);
        if (res.exitCode == 0) {
          final lines = '${res.stdout}'.split('\n').map((s) => s.trim()).toList();
          expect(lines, contains('SKILL.md'));
          expect(lines, contains(longUtf8Path));
        }
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  group('Local remote skill source parser & safety checks', () {
    test('parses skills.sh, ClawHub, GitHub shorthand and npx commands', () {
      final gh = parseLocalRemoteSkillSource('acme/skills@code-review');
      expect(gh, isNotNull);
      expect(gh!.kind, kSkillSourceKindGitHub);
      expect(gh.repoUrl, 'https://github.com/acme/skills.git');
      expect(gh.skillSelector, 'code-review');

      final npx = parseLocalRemoteSkillSource(
        'npx -y skills add acme/agent-kit --skill frontend-design',
      );
      expect(npx, isNotNull);
      expect(npx!.owner, 'acme');
      expect(npx.repo, 'agent-kit');
      expect(npx.skillSelector, 'frontend-design');

      final sh = parseLocalRemoteSkillSource(
        'https://skills.sh/acme/agent-kit/react-helper',
      );
      expect(sh, isNotNull);
      expect(sh!.marketName, kSkillMarketSkillsSh);
      expect(sh.repoUrl, 'https://github.com/acme/agent-kit.git');
      expect(sh.skillSelector, 'react-helper');

      final claw = parseLocalRemoteSkillSource(
        'https://clawhub.ai/alice/skills/prompt-lint',
      );
      expect(claw, isNotNull);
      expect(claw!.isArchive, isTrue);
      expect(claw.marketName, kSkillMarketClawHub);
      expect(
        claw.repoUrl,
        'https://clawhub.ai/api/v1/download?slug=prompt-lint',
      );
    });

    test('blocks unsafe schemes and SSRF endpoints', () {
      expect(
        () => parseLocalRemoteSkillSource('file:///etc/passwd'),
        throwsA(isA<LocalSkillFetchException>()),
      );
      expect(
        () => parseLocalRemoteSkillSource('ext::sh -c id'),
        throwsA(isA<LocalSkillFetchException>()),
      );
      expect(
        () => parseLocalRemoteSkillSource('http://169.254.169.254/latest/meta'),
        throwsA(isA<LocalSkillFetchException>()),
      );
      expect(
        () => parseLocalRemoteSkillSource('http://127.0.0.1:8080/a/b.zip'),
        throwsA(isA<LocalSkillFetchException>()),
      );
    });
  });

  group('Local market discovery & ClawHub archive download (local HttpServer)', () {
    test('discovers skills locally, merges cross-market duplicates, and enriches skills.sh meta description', () async {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));

      srv.listen((req) async {
        final path = req.uri.path;
        if (path == '/skills/api/search') {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'skills': [
              {
                'id': 'acme/kit/code-review',
                'name': 'Code Review',
                'skillId': 'code-review',
                'source': 'acme/kit',
                'installs': 1200,
              },
            ],
          }));
        } else if (path == '/acme/kit/code-review') {
          req.response.headers.contentType = ContentType.html;
          req.response.write(
            '<html><head><meta name="description" content="Automated PR review &amp; diff checklist."></head><body></body></html>',
          );
        } else if (path == '/clawhub/api/v1/search') {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'results': [
              {
                'slug': 'claw-native',
                'displayName': 'Claw Native',
                'summary': 'Native ClawHub skill',
                'owner': {'handle': 'bob'},
                'stats': {'stars': 40, 'installsAllTime': 300},
              },
              {
                'slug': 'code-review',
                'displayName': 'Code Review',
                'source': 'skills-sh',
                'sourceIdentity': {'owner': 'acme', 'repo': 'kit'},
                'stats': {'stars': 10, 'installsAllTime': 900},
              },
            ],
          }));
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final base = 'http://127.0.0.1:${srv.port}';
      final resp = await discoverSkillsLocally(
        query: 'review',
        source: 'all',
        skillsShSearchUrl: '$base/skills/api/search',
        clawHubSearchUrl: '$base/clawhub/api/v1/search',
      );

      expect(resp.fetchedLocally, isTrue);
      expect(resp.warnings, isEmpty);
      expect(resp.items.length, 2);
      expect(resp.items.first.slug, 'code-review');
      expect(
        resp.items.first.description,
        'Automated PR review & diff checklist.',
      );
      expect(resp.items.first.stars, 10);
      expect(resp.items.first.installs, 1200);
      expect(resp.items[1].slug, 'claw-native');
      expect(resp.items[1].market, kSkillMarketClawHub);
    });

    test('downloads ClawHub archive locally for direct upload to server', () async {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));

      final fakeZip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4]);
      srv.listen((req) async {
        if (req.uri.path == '/api/v1/download' &&
            req.uri.queryParameters['slug'] == 'fast-skill') {
          req.response.headers.contentType =
              ContentType('application', 'zip');
          req.response.add(fakeZip);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final outcome = await fetchSkillLocallyForUpload(
        sourceInput: 'https://clawhub.ai/alice/skills/fast-skill',
        maxCompressedBytes: 5 << 20,
        maxUncompressedBytes: 20 << 20,
        maxFileCount: 100,
        clawHubDownloadBaseUrl: 'http://127.0.0.1:${srv.port}/api/v1/download',
      );

      expect(outcome.hasArchive, isTrue);
      expect(outcome.archiveBytes, fakeZip);
      expect(outcome.contentType, 'application/zip');
      expect(outcome.origin.marketName, kSkillMarketClawHub);
      expect(outcome.suggestedSlugHint, 'fast-skill');
    });
  });

  group('SkillRepository local-first search & install upload with server fallback', () {
    test('searchMarkets uses local results first without hitting server, and falls back to server when local fails', () async {
      var serverDiscoverCalls = 0;
      final mockHttp = MockClient((req) async {
        if (req.url.path == '/api/v1/skills/discover') {
          serverDiscoverCalls++;
          return http.Response(
            jsonEncode({
              'query': req.url.queryParameters['q'] ?? '',
              'enabled': true,
              'items': [
                {
                  'id': 'srv/repo/fallback-skill',
                  'name': 'Fallback Skill',
                  'slug': 'fallback-skill',
                  'market': kSkillMarketSkillsSh,
                  'install_spec': 'srv/repo@fallback-skill',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      // 1. 本机搜索成功 -> 不触发中心服务端 discover 请求
      final c1 = await _makeOnlineContainer(
        httpClient: mockHttp,
        mockLocalSearch: ({
          required query,
          required source,
          required enableSkillsSh,
          required enableClawHub,
        }) async =>
            const SkillSearchResponse(
              query: 'git',
              enabled: true,
              fetchedLocally: true,
              items: [
                SkillSearchResult(
                  id: 'local/repo/git-pro',
                  name: 'Git Pro',
                  slug: 'git-pro',
                  market: kSkillMarketSkillsSh,
                  installSpec: 'local/repo@git-pro',
                ),
              ],
            ),
      );
      addTearDown(c1.dispose);

      final localResp = await c1
          .read(skillRepositoryProvider.notifier)
          .searchMarkets(query: 'git');
      expect(localResp, isNotNull);
      expect(localResp!.fetchedLocally, isTrue);
      expect(localResp.items.single.slug, 'git-pro');
      expect(serverDiscoverCalls, 0);

      // 2. 本机全部数据源失败 -> 自动回退中心服务端
      final c2 = await _makeOnlineContainer(
        httpClient: mockHttp,
        mockLocalSearch: ({
          required query,
          required source,
          required enableSkillsSh,
          required enableClawHub,
        }) async =>
            const SkillSearchResponse(
              query: 'git',
              enabled: true,
              fetchedLocally: true,
              items: [],
              warnings: ['skills.sh search failed: timeout'],
            ),
      );
      addTearDown(c2.dispose);

      final fbResp = await c2
          .read(skillRepositoryProvider.notifier)
          .searchMarkets(query: 'git');
      expect(fbResp, isNotNull);
      expect(fbResp!.fetchedLocally, isFalse);
      expect(fbResp.items.single.slug, 'fallback-skill');
      expect(serverDiscoverCalls, 1);
    });

    test('previewFetch uploads locally fetched bundle to server for authoritative audit and preserves upstream origin', () async {
      var uploadCalls = 0;
      var serverFetchCalls = 0;
      final mockHttp = MockClient((req) async {
        if (req.url.path == '/api/v1/skills/bundles' && req.method == 'POST') {
          uploadCalls++;
          return http.Response(
            jsonEncode({
              'ok': true,
              'suggested_slug': 'qu-ai-wei',
              'name': '去 AI 味',
              'description': '服务端权威解析简介',
              'markdown_body': '# 去 AI 味',
              'bundle': {
                'sha256': 'a' * 64,
                'tree_sha256': 'b' * 64,
                'file_count': 1,
                'uncompressed_bytes': 128,
                'files': [
                  {'path': 'SKILL.md', 'size': 128},
                ],
              },
              'audit': {'risk_level': 'none'},
            }),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/api/v1/skills/fetch' && req.method == 'POST') {
          serverFetchCalls++;
          return http.Response(
            jsonEncode({
              'ok': true,
              'suggested_slug': 'server-fallback',
              'name': 'Server Fallback',
              'bundle': {'sha256': 'c' * 64, 'file_count': 1},
              'audit': {'risk_level': 'none'},
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      // 1. 本机拉取成功 -> 上传 /api/v1/skills/bundles，不调用 /api/v1/skills/fetch
      final c1 = await _makeOnlineContainer(
        httpClient: mockHttp,
        mockLocalFetch: (req) async => LocalSkillFetchOutcome(
          origin: const SkillOrigin(
            kind: kSkillSourceKindGitHub,
            rawInput: 'acme/skills@qu-ai-wei',
            repoUrl: 'https://github.com/acme/skills.git',
            owner: 'acme',
            repo: 'skills',
            ref: 'main',
            subpath: 'skills/qu-ai-wei',
            commitSha: '1234567890abcdef',
          ),
          archiveBytes: Uint8List.fromList([0x1F, 0x8B, 0x08, 0x00]),
          suggestedSlugHint: 'qu-ai-wei',
        ),
      );
      addTearDown(c1.dispose);

      final preview = await c1
          .read(skillRepositoryProvider.notifier)
          .previewFetch(
            const SkillFetchRequest(
              sourceInput: 'acme/skills@qu-ai-wei',
              marketName: kSkillMarketSkillsSh,
              marketSlug: 'qu-ai-wei',
            ),
          );
      expect(preview, isNotNull);
      expect(uploadCalls, 1);
      expect(serverFetchCalls, 0);
      expect(preview!.bundle.sha256, 'a' * 64);
      expect(preview.origin.kind, kSkillSourceKindGitHub);
      expect(preview.origin.commitSha, '1234567890abcdef');
      expect(preview.origin.marketName, kSkillMarketSkillsSh);
      expect(preview.origin.marketSlug, 'qu-ai-wei');

      // 2. 本机网络/git 失败（fallbackToServer=true）-> 自动回退 /api/v1/skills/fetch
      final c2 = await _makeOnlineContainer(
        httpClient: mockHttp,
        mockLocalFetch: (_) async => throw const LocalSkillFetchException(
          'git not found',
          fallbackToServer: true,
        ),
      );
      addTearDown(c2.dispose);

      final fallbackPreview = await c2
          .read(skillRepositoryProvider.notifier)
          .previewFetch(
            const SkillFetchRequest(sourceInput: 'acme/skills@qu-ai-wei'),
          );
      expect(fallbackPreview, isNotNull);
      expect(fallbackPreview!.suggestedSlug, 'server-fallback');
      expect(serverFetchCalls, 1);

      // 3. 明确内容错误（fallbackToServer=false）-> 不再无谓回退服务端
      final c3 = await _makeOnlineContainer(
        httpClient: mockHttp,
        mockLocalFetch: (_) async => throw const LocalSkillFetchException(
          '仓库中未找到 SKILL.md',
          fallbackToServer: false,
        ),
      );
      addTearDown(c3.dispose);

      final badPreview = await c3
          .read(skillRepositoryProvider.notifier)
          .previewFetch(
            const SkillFetchRequest(sourceInput: 'acme/not-a-skill'),
          );
      expect(badPreview, isNull);
      expect(serverFetchCalls, 1);
      expect(c3.read(skillRepositoryProvider).error, contains('SKILL.md'));
    });
  });
}
