import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/update/app_update_service_io.dart';

void main() {
  group('Windows & Android installer header validation', () {
    test('normalizeWindowsInstallerPath converts mixed slashes and trims', () {
      expect(
        AppUpdateService.normalizeWindowsInstallerPath(
          '  C:\\Users\\Alice\\AppData\\Local\\Temp/updates/qingya-v0.7.3.exe  ',
        ),
        r'C:\Users\Alice\AppData\Local\Temp\updates\qingya-v0.7.3.exe',
      );
      expect(
        AppUpdateService.normalizeWindowsInstallerPath(
          'C:/Program Files/Qingya/setup.exe',
        ),
        r'C:\Program Files\Qingya\setup.exe',
      );
    });

    test('isValidWindowsPeHeader accepts MZ and rejects non-PE payloads', () {
      expect(
        AppUpdateService.isValidWindowsPeHeader(const [0x4D, 0x5A, 0x90, 0x00]),
        isTrue,
      );
      expect(
        AppUpdateService.isValidWindowsPeHeader('<!DOCTYPE html>'.codeUnits),
        isFalse,
      );
      expect(AppUpdateService.isValidWindowsPeHeader(const [0x4D]), isFalse);
      expect(AppUpdateService.isValidWindowsPeHeader(const []), isFalse);
    });

    test('isValidAndroidApkHeader accepts ZIP header and rejects HTML', () {
      expect(
        AppUpdateService.isValidAndroidApkHeader(
          const [0x50, 0x4B, 0x03, 0x04, 0x14],
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isValidAndroidApkHeader('<html>502</html>'.codeUnits),
        isFalse,
      );
      expect(
        AppUpdateService.isValidAndroidApkHeader(const [0x50, 0x4B]),
        isFalse,
      );
    });

    test('isInvalidInstallerContentType filters proxy error pages', () {
      expect(
        AppUpdateService.isInvalidInstallerContentType('text/html; charset=utf-8'),
        isTrue,
      );
      expect(
        AppUpdateService.isInvalidInstallerContentType('application/json'),
        isTrue,
      );
      expect(
        AppUpdateService.isInvalidInstallerContentType('application/octet-stream'),
        isFalse,
      );
      expect(
        AppUpdateService.isInvalidInstallerContentType(
          'application/vnd.android.package-archive',
        ),
        isFalse,
      );
      expect(AppUpdateService.isInvalidInstallerContentType(null), isFalse);
    });

    test('hasValidWindowsPeHeaderFile validates real files on disk', () async {
      final tmp = await Directory.systemTemp.createTemp('qingya_updater_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      final validExe = File('${tmp.path}${Platform.pathSeparator}valid.exe');
      await validExe.writeAsBytes(const [0x4D, 0x5A, 0x90, 0x00, 0x03, 0x00]);
      expect(
        await AppUpdateService.hasValidWindowsPeHeaderFile(validExe),
        isTrue,
      );

      final htmlFile = File('${tmp.path}${Platform.pathSeparator}bad.exe');
      await htmlFile.writeAsString('<html>502 Bad Gateway</html>');
      expect(
        await AppUpdateService.hasValidWindowsPeHeaderFile(htmlFile),
        isFalse,
      );

      final emptyFile = File('${tmp.path}${Platform.pathSeparator}empty.exe');
      await emptyFile.writeAsBytes(const []);
      expect(
        await AppUpdateService.hasValidWindowsPeHeaderFile(emptyFile),
        isFalse,
      );

      final missingFile =
          File('${tmp.path}${Platform.pathSeparator}missing.exe');
      expect(
        await AppUpdateService.hasValidWindowsPeHeaderFile(missingFile),
        isFalse,
      );
    });
  });

  group('Multi-source candidate generation & checkLatest', () {
    test('buildDownloadSources attaches private server, proxies, and direct GitHub with isolated auth',
        () {
      const ghUrl =
          'https://github.com/ynlea/agent-status/releases/download/v0.8.0/qingya-android-release.apk';
      final sources = AppUpdateService.buildDownloadSources(
        serverUrl: 'https://srv.example.com/api/v2/releases/download?version=v0.8.0',
        authToken: 'secret-token',
        githubAssetUrl: ghUrl,
      );

      expect(sources.length, 4);
      expect(sources[0].id, 'server');
      expect(sources[0].authToken, 'secret-token');
      expect(sources[1].id, 'ghfast');
      expect(sources[1].url, 'https://ghfast.top/$ghUrl');
      expect(sources[1].authToken, isNull);
      expect(sources[2].id, 'gh-proxy');
      expect(sources[2].url, 'https://gh-proxy.com/$ghUrl');
      expect(sources[2].authToken, isNull);
      expect(sources[3].id, 'github');
      expect(sources[3].url, ghUrl);
      expect(sources[3].authToken, isNull);
    });

    test('checkLatest from private server exposes multi-source candidates and sha256',
        () async {
      final sha = List.filled(64, 'a').join();
      final client = MockClient((req) async {
        expect(req.url.path, '/api/v2/releases/latest');
        expect(req.headers['Authorization'], 'Bearer demo-key');
        expect(req.headers['X-Qingya-Key'], 'demo-key');
        return http.Response(
          jsonEncode({
            'tag': 'v0.8.1',
            'notes': 'release notes',
            'app_assets': [
              {
                'name': 'qingya-android-release.apk',
                'os': 'android',
                'size': 123456,
                'sha256': sha,
                'proxy_path':
                    '/api/v2/releases/download?version=v0.8.1&component=app&os=android&arch=universal',
              },
              {
                'name': 'qingya-windows-setup.exe',
                'os': 'windows',
                'size': 234567,
                'sha256': sha,
                'proxy_path':
                    '/api/v2/releases/download?version=v0.8.1&component=app&os=windows&arch=amd64',
              },
            ],
          }),
          200,
        );
      });

      final service = AppUpdateService(client: client);
      final res = await service.checkLatest(
        '0.8.0',
        serverBaseUrl: 'https://srv.example.com',
        apiKey: 'demo-key',
      );

      expect(res.ok, isTrue);
      expect(res.hasUpdate, isTrue);
      expect(res.tag, 'v0.8.1');
      expect(res.expectedSha256, sha);
      expect(res.effectiveSources.length, 4);
      expect(res.effectiveSources.first.id, 'server');
      expect(res.effectiveSources.first.authToken, 'demo-key');
      expect(
        res.effectiveSources.skip(1).every((s) => s.authToken == null),
        isTrue,
      );
    });

    test('checkLatest falls back to GitHub and parses sha256 digest & mirrors',
        () async {
      final sha = List.filled(64, 'b').join();
      final client = MockClient((req) async {
        expect(req.url.host, 'api.github.com');
        return http.Response(
          jsonEncode({
            'tag_name': 'v0.8.2',
            'body': 'gh notes',
            'assets': [
              {
                'name': 'qingya-android-release.apk',
                'size': 99999,
                'digest': 'sha256:$sha',
                'browser_download_url':
                    'https://github.com/ynlea/agent-status/releases/download/v0.8.2/qingya-android-release.apk',
              },
              {
                'name': 'qingya-windows-setup.exe',
                'size': 99999,
                'digest': 'sha256:$sha',
                'browser_download_url':
                    'https://github.com/ynlea/agent-status/releases/download/v0.8.2/qingya-windows-setup.exe',
              },
            ],
          }),
          200,
        );
      });

      final service = AppUpdateService(client: client);
      final res = await service.checkLatest('0.8.0');

      expect(res.ok, isTrue);
      expect(res.hasUpdate, isTrue);
      expect(res.expectedSha256, sha);
      expect(res.effectiveSources.map((s) => s.id).toList(), [
        'ghfast',
        'gh-proxy',
        'github',
      ]);
    });
  });

  group('AppUpdateService cache, fastest-source racing & fallback', () {
    test('downloadApk saves installer atomically, reuses cache, and prunes old versions',
        () async {
      final tmp = await Directory.systemTemp.createTemp('qingya_dl_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      var requestCount = 0;
      final payload = <int>[0x4D, 0x5A, 0x90, 0x00, 1, 2, 3, 4, 5, 6];
      final client = MockClient.streaming((request, _) async {
        requestCount++;
        return http.StreamedResponse(
          Stream<List<int>>.value(payload),
          200,
          contentLength: payload.length,
        );
      });

      final service = AppUpdateService(
        client: client,
        cacheRootPath: tmp.path,
      );

      final first = await service.downloadApk(
        url: 'https://example.com/qingya-v0.7.3.bin',
        tag: 'v0.7.3',
        expectedSize: payload.length,
      );
      expect(requestCount, 1);
      expect(await first.exists(), isTrue);
      expect(await File('${first.path}.part').exists(), isFalse);

      final cachedPath = await service.findCachedInstaller(
        tag: 'v0.7.3',
        expectedSize: payload.length,
      );
      expect(cachedPath, first.path);

      final second = await service.downloadApk(
        url: 'https://example.com/qingya-v0.7.3.bin',
        tag: 'v0.7.3',
        expectedSize: payload.length,
      );
      expect(requestCount, 1);
      expect(second.path, first.path);

      final mismatch = await service.findCachedInstaller(
        tag: 'v0.7.3',
        expectedSize: payload.length + 100,
      );
      expect(mismatch, isNull);

      final newer = await service.downloadApk(
        url: 'https://example.com/qingya-v0.7.4.bin',
        tag: 'v0.7.4',
        expectedSize: payload.length,
      );
      expect(requestCount, 2);
      expect(await newer.exists(), isTrue);
      expect(await first.exists(), isFalse);
    });

    test('racing selects the fastest healthy source and rejects HTML/502 sources',
        () async {
      final tmp = await Directory.systemTemp.createTemp('qingya_race_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      final payload = <int>[
        0x50, 0x4B, 0x03, 0x04, // APK/ZIP header
        ...List<int>.generate(2044, (i) => i % 251),
      ];

      final client = MockClient.streaming((request, _) async {
        final host = request.url.host;
        if (host == 'broken.example') {
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('<html>502 Bad Gateway</html>')),
            200,
            headers: {'content-type': 'text/html'},
          );
        }
        if (host == 'slow.example') {
          // 模拟高延迟低速节点：每次缓慢吐出小块
          Stream<List<int>> slowStream() async* {
            await Future<void>.delayed(const Duration(milliseconds: 120));
            yield payload.sublist(0, 256);
            await Future<void>.delayed(const Duration(milliseconds: 400));
            yield payload.sublist(256);
          }

          return http.StreamedResponse(
            slowStream(),
            200,
            contentLength: payload.length,
            headers: {'content-type': 'application/octet-stream'},
          );
        }
        if (host == 'fast.example') {
          // 模拟高速节点：极快到达竞速阈值并传完剩余数据
          Stream<List<int>> fastStream() async* {
            await Future<void>.delayed(const Duration(milliseconds: 15));
            yield payload.sublist(0, 1024);
            await Future<void>.delayed(const Duration(milliseconds: 15));
            yield payload.sublist(1024);
          }

          return http.StreamedResponse(
            fastStream(),
            200,
            contentLength: payload.length,
            headers: {'content-type': 'application/octet-stream'},
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final service = AppUpdateService(
        client: client,
        cacheRootPath: tmp.path,
        raceThresholdBytes: 512,
        raceDecideWindow: const Duration(milliseconds: 300),
      );

      final selectedIds = <String>[];
      final file = await service.downloadApk(
        url: 'https://slow.example/qingya-android-release.apk',
        tag: 'v0.8.0',
        expectedSize: payload.length,
        sources: const [
          UpdateDownloadSource(
            id: 'broken',
            label: '异常代理',
            url: 'https://broken.example/qingya-android-release.apk',
          ),
          UpdateDownloadSource(
            id: 'slow',
            label: '慢速源',
            url: 'https://slow.example/qingya-android-release.apk',
          ),
          UpdateDownloadSource(
            id: 'fast',
            label: '高速源',
            url: 'https://fast.example/qingya-android-release.apk',
          ),
        ],
        onSourceSelected: (s) => selectedIds.add(s.id),
      );

      expect(selectedIds, ['fast']);
      expect(await file.readAsBytes(), payload);
    });

    test('falls back to runner-up source when initial winner fails mid-stream',
        () async {
      final tmp = await Directory.systemTemp.createTemp('qingya_fallback_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      final payload = <int>[
        0x50, 0x4B, 0x03, 0x04,
        ...List<int>.generate(2044, (i) => (i * 7) % 251),
      ];

      final client = MockClient.streaming((request, _) async {
        if (request.url.host == 'flaky.example') {
          Stream<List<int>> flakyStream() async* {
            // 先快速发出超过阈值的前段赢得竞速，随后中途断流
            yield payload.sublist(0, 1024);
            await Future<void>.delayed(const Duration(milliseconds: 20));
            throw const SocketException('connection reset');
          }

          return http.StreamedResponse(
            flakyStream(),
            200,
            contentLength: payload.length,
          );
        }
        if (request.url.host == 'steady.example') {
          Stream<List<int>> steadyStream() async* {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            yield payload;
          }

          return http.StreamedResponse(
            steadyStream(),
            200,
            contentLength: payload.length,
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final service = AppUpdateService(
        client: client,
        cacheRootPath: tmp.path,
        raceThresholdBytes: 512,
        raceDecideWindow: const Duration(milliseconds: 300),
      );

      final selectedIds = <String>[];
      final file = await service.downloadApk(
        url: 'https://flaky.example/qingya-android-release.apk',
        tag: 'v0.8.1',
        expectedSize: payload.length,
        sources: const [
          UpdateDownloadSource(
            id: 'flaky',
            label: '易断流源',
            url: 'https://flaky.example/qingya-android-release.apk',
          ),
          UpdateDownloadSource(
            id: 'steady',
            label: '稳定备源',
            url: 'https://steady.example/qingya-android-release.apk',
          ),
        ],
        onSourceSelected: (s) => selectedIds.add(s.id),
      );

      expect(selectedIds, ['flaky', 'steady']);
      expect(await file.readAsBytes(), payload);
    });

    test('falls back when sha256 verification fails on winner source', () async {
      final tmp = await Directory.systemTemp.createTemp('qingya_sha_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      final goodPayload = <int>[
        0x50, 0x4B, 0x03, 0x04,
        ...List<int>.filled(1020, 1),
      ];
      final badPayload = <int>[
        0x50, 0x4B, 0x03, 0x04,
        ...List<int>.filled(1020, 2),
      ];
      final goodSha = List.filled(64, 'c').join();
      final badSha = List.filled(64, 'd').join();

      final client = MockClient.streaming((request, _) async {
        if (request.url.host == 'tampered.example') {
          return http.StreamedResponse(
            Stream<List<int>>.value(badPayload),
            200,
            contentLength: badPayload.length,
          );
        }
        Stream<List<int>> goodStream() async* {
          await Future<void>.delayed(const Duration(milliseconds: 60));
          yield goodPayload;
        }

        return http.StreamedResponse(
          goodStream(),
          200,
          contentLength: goodPayload.length,
        );
      });

      final service = AppUpdateService(
        client: client,
        cacheRootPath: tmp.path,
        raceThresholdBytes: 512,
        sha256Hasher: (file) async {
          final bytes = await file.readAsBytes();
          return bytes.last == 1 ? goodSha : badSha;
        },
      );

      final selectedIds = <String>[];
      final file = await service.downloadApk(
        url: 'https://tampered.example/qingya-android-release.apk',
        tag: 'v0.8.2',
        expectedSize: goodPayload.length,
        expectedSha256: goodSha,
        sources: const [
          UpdateDownloadSource(
            id: 'tampered',
            label: '篡改源',
            url: 'https://tampered.example/qingya-android-release.apk',
          ),
          UpdateDownloadSource(
            id: 'trusted',
            label: '可信源',
            url: 'https://trusted.example/qingya-android-release.apk',
          ),
        ],
        onSourceSelected: (s) => selectedIds.add(s.id),
      );

      expect(selectedIds, ['tampered', 'trusted']);
      expect(await file.readAsBytes(), goodPayload);
    });

    test('version normalization and semver comparison work as expected', () {
      expect(AppUpdateService.normalizeVersion('v0.7.4+12'), '0.7.4');
      expect(AppUpdateService.normalizeVersion('V0.7.4-beta.1'), '0.7.4');
      expect(AppUpdateService.compareSemver('0.7.4', '0.7.3'), 1);
      expect(AppUpdateService.compareSemver('0.7.3', '0.7.3'), 0);
      expect(AppUpdateService.compareSemver('0.7.2', '0.7.3'), -1);
    });
  });
}
