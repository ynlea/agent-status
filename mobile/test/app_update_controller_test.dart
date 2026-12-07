import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/update/app_update_controller.dart';
import 'package:qingya/data/update/app_update_service.dart';

class _FakeInstallUpdateService extends AppUpdateService {
  _FakeInstallUpdateService({
    required super.client,
    required super.cacheRootPath,
  });

  final List<String> installedPaths = <String>[];
  final List<String> readyNotifications = <String>[];
  int cancelledNotificationCount = 0;

  @override
  Future<void> installApk(String path) async {
    installedPaths.add(path);
  }

  @override
  Future<void> showDownloadReadyNotification({
    required String tag,
    required String path,
  }) async {
    readyNotifications.add('$tag:$path');
  }

  @override
  Future<void> cancelDownloadNotification() async {
    cancelledNotificationCount++;
  }
}

void main() {
  group('AppUpdateController background download lifecycle', () {
    test(
      'continues downloading after leaving settings page, keeps ready state, and avoids interrupting user',
      () async {
        final tmp =
            await Directory.systemTemp.createTemp('qingya_ctrl_bg_test_');
        addTearDown(() async {
          if (await tmp.exists()) {
            await tmp.delete(recursive: true);
          }
        });

        final chunkGate = Completer<void>();
        final payload = <int>[
          0x50, 0x4B, 0x03, 0x04,
          ...List<int>.generate(1020, (i) => i % 251),
        ];

        final client = MockClient.streaming((request, _) async {
          Stream<List<int>> stream() async* {
            yield payload.sublist(0, 512);
            await chunkGate.future;
            yield payload.sublist(512);
          }

          return http.StreamedResponse(
            stream(),
            200,
            contentLength: payload.length,
          );
        });

        final service = _FakeInstallUpdateService(
          client: client,
          cacheRootPath: tmp.path,
        );
        final ctrl = AppUpdateController(
          service: service,
          isDesktop: () => false,
        );
        addTearDown(ctrl.dispose);

        ctrl.setSettingsPageVisible(true);
        const result = AppUpdateCheckResult(
          ok: true,
          hasUpdate: true,
          tag: 'v0.8.1',
          remoteVersion: '0.8.1',
          localVersion: '0.8.0',
          apkUrl: 'https://fast.example/qingya-android-release.apk',
          assetSize: 1024,
          sources: [
            UpdateDownloadSource(
              id: 'fast',
              label: '高速加速源',
              url: 'https://fast.example/qingya-android-release.apk',
            ),
          ],
        );

        final dlFuture = ctrl.startDownload(result);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(ctrl.state.isDownloading, isTrue);
        expect(ctrl.state.activeSourceLabel, '高速加速源');

        // 模拟用户离开设置页面：下载不中断，继续保持进度状态
        ctrl.setSettingsPageVisible(false);
        expect(ctrl.state.isDownloading, isTrue);
        expect(ctrl.state.shouldShowFloatingBanner, isTrue);

        // 模拟用户仅收起悬浮条：后台下载照常继续
        ctrl.dismissBanner();
        expect(ctrl.state.bannerDismissed, isTrue);
        expect(ctrl.state.isDownloading, isTrue);

        // 放行剩余分片，后台下载完成
        chunkGate.complete();
        await dlFuture;

        expect(ctrl.state.phase, AppUpdatePhase.ready);
        expect(ctrl.state.isReady, isTrue);
        expect(ctrl.state.readyInstallerPath, isNotNull);
        expect(ctrl.state.bannerDismissed, isFalse);
        expect(ctrl.state.shouldShowFloatingBanner, isTrue);
        // 离开设置页后完成下载，不打断当前页面，改为系统通知与就绪悬浮条提示
        expect(service.installedPaths, isEmpty);
        expect(service.readyNotifications.length, 1);

        // 用户手动点击「立即安装」时再调起安装器
        final err = await ctrl.installReady();
        expect(err, isNull);
        expect(service.installedPaths, [ctrl.state.readyInstallerPath]);
      },
    );

    test(
      'auto-launches installer when user stays on settings page and did not request background-only',
      () async {
        final tmp =
            await Directory.systemTemp.createTemp('qingya_ctrl_fg_test_');
        addTearDown(() async {
          if (await tmp.exists()) {
            await tmp.delete(recursive: true);
          }
        });

        final payload = <int>[
          0x50, 0x4B, 0x03, 0x04,
          ...List<int>.filled(508, 9),
        ];
        final client = MockClient.streaming((request, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.value(payload),
            200,
            contentLength: payload.length,
          );
        });

        final service = _FakeInstallUpdateService(
          client: client,
          cacheRootPath: tmp.path,
        );
        final ctrl = AppUpdateController(
          service: service,
          isDesktop: () => false,
        );
        addTearDown(ctrl.dispose);

        ctrl.setSettingsPageVisible(true);
        const result = AppUpdateCheckResult(
          ok: true,
          hasUpdate: true,
          tag: 'v0.8.2',
          remoteVersion: '0.8.2',
          localVersion: '0.8.0',
          apkUrl: 'https://fast.example/qingya-android-release.apk',
          assetSize: 512,
        );

        await ctrl.startDownload(result);
        expect(ctrl.state.isReady, isTrue);
        expect(service.installedPaths.length, 1);
      },
    );

    test('cancelDownload stops in-flight download cleanly', () async {
      final tmp =
          await Directory.systemTemp.createTemp('qingya_ctrl_cancel_test_');
      addTearDown(() async {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      });

      final blockForever = Completer<void>();
      final client = MockClient.streaming((request, _) async {
        Stream<List<int>> stream() async* {
          yield <int>[0x50, 0x4B, 0x03, 0x04, ...List<int>.filled(100, 1)];
          await blockForever.future;
        }

        return http.StreamedResponse(stream(), 200, contentLength: 2048);
      });

      final service = _FakeInstallUpdateService(
        client: client,
        cacheRootPath: tmp.path,
      );
      final ctrl = AppUpdateController(
        service: service,
        isDesktop: () => false,
      );
      addTearDown(() {
        if (!blockForever.isCompleted) blockForever.complete();
        ctrl.dispose();
      });

      const result = AppUpdateCheckResult(
        ok: true,
        hasUpdate: true,
        tag: 'v0.8.3',
        remoteVersion: '0.8.3',
        localVersion: '0.8.0',
        apkUrl: 'https://slow.example/qingya-android-release.apk',
        assetSize: 2048,
      );

      final dlFuture = ctrl.startDownload(result, backgroundOnly: true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(ctrl.state.isDownloading, isTrue);

      ctrl.cancelDownload();
      await dlFuture;

      expect(ctrl.state.isDownloading, isFalse);
      expect(ctrl.state.readyInstallerPath, isNull);
      expect(ctrl.state.hint, '已取消下载');
    });
  });
}
