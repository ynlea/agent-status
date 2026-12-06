import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/update/app_update_service_io.dart';

void main() {
  group('Windows installer path & PE header validation', () {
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

  group('AppUpdateService cache & download flow', () {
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

      // First download hits network and writes cleanly without leaving .part behind.
      final first = await service.downloadApk(
        url: 'https://example.com/qingya-v0.7.3.bin',
        tag: 'v0.7.3',
        expectedSize: payload.length,
      );
      expect(requestCount, 1);
      expect(await first.exists(), isTrue);
      expect(await File('${first.path}.part').exists(), isFalse);

      // Matching cached installer is reused without a second network request.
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

      // Mismatched expected size misses cache.
      final mismatch = await service.findCachedInstaller(
        tag: 'v0.7.3',
        expectedSize: payload.length + 100,
      );
      expect(mismatch, isNull);

      // Newer tag downloads and prunes previous cached installer.
      final newer = await service.downloadApk(
        url: 'https://example.com/qingya-v0.7.4.bin',
        tag: 'v0.7.4',
        expectedSize: payload.length,
      );
      expect(requestCount, 2);
      expect(await newer.exists(), isTrue);
      expect(await first.exists(), isFalse);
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
