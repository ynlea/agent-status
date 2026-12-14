import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/desktop_monitor_io.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('desktop_monitor_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'pending .upgrade.json with corrupted staged binary rolls back via backup_path instead of overwriting with bundled binary',
    () async {
      final bundled = File('${tempDir.path}/bundled-monitor')
        ..writeAsStringSync('bundled-old-0.1.0');
      final staged = File('${tempDir.path}/staged-monitor')
        ..writeAsStringSync('corrupted-new-0.2.0');
      final customBackup = File('${tempDir.path}/custom-backup.bin')
        ..writeAsStringSync('prev-working-0.1.14');
      final fallbackBak = File('${staged.path}.bak')
        ..writeAsStringSync('wrong-fallback-bak');
      final marker = File('${staged.path}.upgrade.json')
        ..writeAsStringSync(
          jsonEncode({
            'command_id': 'cmd-1',
            'from_version': '0.1.14',
            'to_version': '0.2.0',
            'backup_path': customBackup.path,
            'rolled_back': false,
          }),
        );

      final resolved = await DesktopMonitorController.prepareRunnableBinaryAt(
        stagedPath: staged.path,
        bundledPath: bundled.path,
        probeVersion: (path) async {
          if (path == bundled.path) return '0.1.0';
          // 模拟损坏的新版本无法通过 --version 自检
          return '';
        },
      );

      expect(resolved, staged.path);
      expect(await staged.readAsString(), 'prev-working-0.1.14');
      // 优先使用了 marker['backup_path']，未误用 fallback .bak，也未被 bundled 覆盖
      expect(await fallbackBak.readAsString(), 'wrong-fallback-bak');

      final updatedMarker =
          jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
      expect(updatedMarker['rolled_back'], isTrue);
      expect(
        (updatedMarker['rollback_err'] ?? '').toString(),
        isNotEmpty,
      );
    },
  );

  test(
    'tryRollbackAfterUpgradeFailure falls back to .bak when backup_path is empty or missing',
    () async {
      final staged = File('${tempDir.path}/monitor')
        ..writeAsStringSync('broken-new');
      final fallbackBak = File('${staged.path}.bak')
        ..writeAsStringSync('good-old');
      final marker = File('${staged.path}.upgrade.json')
        ..writeAsStringSync(
          jsonEncode({
            'command_id': 'cmd-2',
            'backup_path': '${tempDir.path}/missing-backup.bin',
            'rolled_back': false,
          }),
        );

      final ok = await DesktopMonitorController.tryRollbackAfterUpgradeFailure(
        staged.path,
        'startup crash',
      );

      expect(ok, isTrue);
      expect(await staged.readAsString(), 'good-old');
      expect(await fallbackBak.exists(), isFalse);
      final updated =
          jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
      expect(updated['rolled_back'], isTrue);
      expect(updated['rollback_err'], 'startup crash');
    },
  );

  test(
    'pending .upgrade.json with healthy staged binary is never overwritten by bundled binary',
    () async {
      final bundled = File('${tempDir.path}/bundled-monitor')
        ..writeAsStringSync('bundled-0.9.9');
      final staged = File('${tempDir.path}/staged-monitor')
        ..writeAsStringSync('pending-0.2.0');
      File('${staged.path}.upgrade.json').writeAsStringSync(
        jsonEncode({
          'command_id': 'cmd-3',
          'rolled_back': false,
        }),
      );

      final resolved = await DesktopMonitorController.prepareRunnableBinaryAt(
        stagedPath: staged.path,
        bundledPath: bundled.path,
        probeVersion: (path) async =>
            path == bundled.path ? '0.9.9' : '0.2.0',
      );

      expect(resolved, staged.path);
      expect(await staged.readAsString(), 'pending-0.2.0');
      expect(
        await DesktopMonitorController.shouldRefreshStagedBinary(
          bundledPath: bundled.path,
          stagedPath: staged.path,
          probeVersion: (path) async =>
              path == bundled.path ? '0.9.9' : '0.2.0',
        ),
        isFalse,
      );
    },
  );

  test(
    'rolled_back marker preserves restored staged binary so old monitor can report rollback',
    () async {
      final bundled = File('${tempDir.path}/bundled-monitor')
        ..writeAsStringSync('bundled-0.2.0');
      final staged = File('${tempDir.path}/staged-monitor')
        ..writeAsStringSync('restored-0.1.14');
      File('${staged.path}.upgrade.json').writeAsStringSync(
        jsonEncode({
          'command_id': 'cmd-4',
          'rolled_back': true,
        }),
      );

      final resolved = await DesktopMonitorController.prepareRunnableBinaryAt(
        stagedPath: staged.path,
        bundledPath: bundled.path,
        probeVersion: (path) async =>
            path == bundled.path ? '0.2.0' : '0.1.14',
      );

      expect(resolved, staged.path);
      expect(await staged.readAsString(), 'restored-0.1.14');
    },
  );

  test(
    'tryRollbackAfterUpgradeFailure restores broken binary back if backup rename fails',
    () async {
      final staged = File('${tempDir.path}/monitor')
        ..writeAsStringSync('current-binary');
      final bak = File('${staged.path}.bak')..writeAsStringSync('backup-binary');
      File('${staged.path}.upgrade.json').writeAsStringSync(
        jsonEncode({
          'command_id': 'cmd-5',
          'backup_path': bak.path,
          'rolled_back': false,
        }),
      );

      final ok = await DesktopMonitorController.tryRollbackAfterUpgradeFailure(
        staged.path,
        'test failure',
        renameFile: (from, to) async {
          if (from == bak.path && to == staged.path) {
            throw const FileSystemException('simulated rename failure');
          }
          await File(from).rename(to);
        },
      );

      expect(ok, isFalse);
      // 发生异常后原文件被恢复回位，未留下空路径
      expect(await staged.exists(), isTrue);
      expect(await staged.readAsString(), 'current-binary');
      expect(await bak.exists(), isTrue);
    },
  );

  test(
    'evaluateExit43 caps consecutive fast restarts and resets after healthy uptime',
    () {
      final d1 = DesktopMonitorController.evaluateExit43(
        consecutiveExit43: 0,
        uptime: const Duration(seconds: 3),
      );
      expect(d1.fastRestart, isTrue);
      expect(d1.nextConsecutiveExit43, 1);

      final d2 = DesktopMonitorController.evaluateExit43(
        consecutiveExit43: d1.nextConsecutiveExit43,
        uptime: const Duration(seconds: 2),
      );
      expect(d2.fastRestart, isTrue);
      expect(d2.nextConsecutiveExit43, 2);

      // 超过上限后禁止继续 500ms 无限快循环，改为退避
      final d3 = DesktopMonitorController.evaluateExit43(
        consecutiveExit43: d2.nextConsecutiveExit43,
        uptime: const Duration(seconds: 2),
      );
      expect(d3.fastRestart, isFalse);
      expect(d3.nextConsecutiveExit43, 3);

      // 若进程稳定运行 >=25 秒后再遇到退出码 43，计数归零重新允许快速重启
      final reset = DesktopMonitorController.evaluateExit43(
        consecutiveExit43: d3.nextConsecutiveExit43,
        uptime: const Duration(seconds: 40),
      );
      expect(reset.fastRestart, isTrue);
      expect(reset.nextConsecutiveExit43, 1);
    },
  );
}
