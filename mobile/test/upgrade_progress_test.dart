import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/upgrade_progress_card.dart';

void main() {
  test('MachineCommand parses stages, progress, target_version, and rolled_back', () {
    final downloading = MachineCommand.fromJson({
      'id': 'cmd-1',
      'machine_id': 'm1',
      'app': 'monitor',
      'type': 'self_update',
      'status': 'running',
      'stage': 'downloading',
      'stage_message': '正在下载安装包（4.0 / 10.0 MB）',
      'progress': 40,
      'payload': {'target_version': 'v0.8.0'},
    });
    expect(downloading.isActive, isTrue);
    expect(downloading.isTerminal, isFalse);
    expect(downloading.upgradeStepIndex, 1);
    expect(downloading.shortStageLabel, '下载中 40%');
    expect(downloading.resolvedTargetVersion, 'v0.8.0');

    final rolledBack = MachineCommand.fromJson({
      'id': 'cmd-2',
      'machine_id': 'm1',
      'app': 'monitor',
      'type': 'self_update',
      'status': 'rolled_back',
      'stage': 'rolled_back',
      'stage_message': '新版本启动异常，已自动回滚至旧版本',
      'error_message': 'exit status 17',
    });
    expect(rolledBack.isTerminal, isTrue);
    expect(rolledBack.isRolledBack, isTrue);
    expect(rolledBack.shortStageLabel, '已回滚旧版');

    // 兜底 stage == 'failed' 不应误把步骤 1（「排队」）标红失败
    const genericFailed = MachineCommand(
      id: 'cmd-fail-generic',
      machineId: 'm1',
      app: 'monitor',
      type: 'self_update',
      status: 'failed',
      stage: UpgradeStage.failed,
      errorMessage: 'unknown error',
    );
    expect(genericFailed.upgradeStepIndex, -1);

    // 若已知下载进度或 resultJson 阶段信息，则准确落到对应步骤
    const failedDuringDownload = MachineCommand(
      id: 'cmd-fail-dl',
      machineId: 'm1',
      app: 'monitor',
      type: 'self_update',
      status: 'failed',
      stage: UpgradeStage.failed,
      progress: 55,
    );
    expect(failedDuringDownload.upgradeStepIndex, 1);

    const failedAfterDownload = MachineCommand(
      id: 'cmd-fail-verify',
      machineId: 'm1',
      app: 'monitor',
      type: 'self_update',
      status: 'failed',
      stage: UpgradeStage.failed,
      progress: 100,
    );
    expect(failedAfterDownload.upgradeStepIndex, 2);

    const failedWithResultStage = MachineCommand(
      id: 'cmd-fail-restart',
      machineId: 'm1',
      app: 'monitor',
      type: 'self_update',
      status: 'failed',
      stage: UpgradeStage.failed,
      resultJson: '{"failed_stage":"restarting"}',
    );
    expect(failedWithResultStage.upgradeStepIndex, 3);
  });

  testWidgets(
    'UpgradeStepBar does not falsely mark step 1 (排队) as failed on generic stage=failed',
    (tester) async {
      const genericFailed = MachineCommand(
        id: 'cmd-fail',
        machineId: 'm-prod',
        app: 'monitor',
        type: 'self_update',
        status: 'failed',
        stage: UpgradeStage.failed,
        errorMessage: '执行失败',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: const Scaffold(
            body: UpgradeStepBar(command: genericFailed),
          ),
        ),
      );
      // 通用 failed 未知具体失败阶段，不在任何步骤节点上伪造红叉（特别是步骤 1 排队）
      expect(find.byIcon(Icons.close_rounded), findsNothing);
      expect(find.text('1'), findsOneWidget);
    },
  );

  testWidgets('UpgradeDeviceProgressCard renders 5 steps and rollback notice',
      (tester) async {
    const rbCmd = MachineCommand(
      id: 'cmd-rb',
      machineId: 'm-prod',
      app: 'monitor',
      type: 'self_update',
      status: 'rolled_back',
      stage: UpgradeStage.rolledBack,
      stageMessage: '新版本启动崩溃，已自动切回旧版',
      targetVersion: 'v0.8.0',
    );
    var dismissed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        home: Scaffold(
          body: UpgradeDeviceProgressCard(
            command: rbCmd,
            machineName: '生产节点',
            onDismiss: () => dismissed = true,
          ),
        ),
      ),
    );
    expect(find.textContaining('生产节点'), findsOneWidget);
    expect(find.text('已回滚旧版'), findsOneWidget);
    expect(find.textContaining('设备已自动切回旧版本'), findsOneWidget);
    for (final step in UpgradeStage.steps) {
      expect(find.text(step.label), findsOneWidget);
    }
    await tester.tap(find.byIcon(Icons.close_rounded));
    expect(dismissed, isTrue);
  });

  testWidgets('UpgradeFleetBanner summarizes multi-device batch progress',
      (tester) async {
    const cmds = [
      MachineCommand(
        id: 'c1',
        machineId: 'm1',
        app: 'monitor',
        type: 'self_update',
        status: 'running',
        stage: UpgradeStage.downloading,
        progress: 65,
        targetVersion: 'v0.8.0',
      ),
      MachineCommand(
        id: 'c2',
        machineId: 'm2',
        app: 'monitor',
        type: 'self_update',
        status: 'succeeded',
        stage: UpgradeStage.completed,
        progress: 100,
        targetVersion: 'v0.8.0',
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        home: Scaffold(
          body: UpgradeFleetBanner(
            commands: cmds,
            machineNames: const {'m1': '主机 A', 'm2': '主机 B'},
            onDismissOne: (_) {},
            onDismissFinished: () {},
          ),
        ),
      ),
    );
    expect(find.textContaining('批量远程升级'), findsOneWidget);
    expect(find.text('下载中 65%'), findsOneWidget);
    expect(find.text('已升级'), findsOneWidget);
    expect(find.text('清除已完成'), findsOneWidget);
  });
}
