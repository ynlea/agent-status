import 'package:flutter/material.dart';

import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';

/// 列表行/设备卡片内的紧凑升级状态徽章。
class UpgradeInlinePill extends StatelessWidget {
  const UpgradeInlinePill({
    super.key,
    required this.command,
    this.onTap,
  });

  final MachineCommand command;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (fg, bg) = _toneFor(c, command);
    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (command.isActive) ...[
            SizedBox(
              width: 9,
              height: 9,
              child: CircularProgressIndicator(
                strokeWidth: 1.5,
                color: fg,
              ),
            ),
            const SizedBox(width: 4),
          ],
          Text(
            command.shortStageLabel,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: fg,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return child;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.pill),
      onTap: onTap,
      child: child,
    );
  }
}

/// 5 步远程升级进度条：排队 → 下载 → 预检 → 重启 → 上线。
class UpgradeStepBar extends StatelessWidget {
  const UpgradeStepBar({
    super.key,
    required this.command,
    this.compact = false,
  });

  final MachineCommand command;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final steps = UpgradeStage.steps;
    final activeIdx = command.upgradeStepIndex;
    final isFailed = command.status == 'failed' || command.isTimedOut;
    final isRolledBack = command.isRolledBack;
    final isDone = command.isSuccess;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            for (var i = 0; i < steps.length; i++) ...[
              if (i > 0)
                Expanded(
                  child: Container(
                    height: 2,
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    decoration: BoxDecoration(
                      color: i <= activeIdx && !isFailed && !isRolledBack
                          ? (isDone ? c.done : c.primary)
                          : (i < activeIdx
                              ? (isRolledBack ? c.working : c.primary)
                              : c.divider),
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                    ),
                  ),
                ),
              _StepNode(
                index: i,
                label: steps[i].label,
                state: _nodeState(
                  i: i,
                  activeIdx: activeIdx,
                  isDone: isDone,
                  isFailed: isFailed,
                  isRolledBack: isRolledBack,
                ),
                compact: compact,
              ),
            ],
          ],
        ),
        if (command.isActive && command.stage == UpgradeStage.downloading) ...[
          SizedBox(height: compact ? 6 : 8),
          if (command.progress > 0)
            QingyaProgressBar(
              value: (command.progress / 100.0).clamp(0.02, 1.0),
              color: c.primary,
              height: compact ? 3.5 : 4.5,
            )
          else
            ClipRRect(
              borderRadius: BorderRadius.circular(QingyaRadius.pill),
              child: LinearProgressIndicator(
                minHeight: compact ? 3.5 : 4.5,
                backgroundColor: c.surfaceSubtle,
                valueColor: AlwaysStoppedAnimation<Color>(c.primary),
              ),
            ),
        ] else if (command.isActive &&
            (command.stage == UpgradeStage.verifying ||
                command.stage == UpgradeStage.restarting ||
                command.stage == UpgradeStage.awaitingOnline)) ...[
          SizedBox(height: compact ? 6 : 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            child: LinearProgressIndicator(
              minHeight: compact ? 3 : 3.5,
              backgroundColor: c.surfaceSubtle,
              valueColor: AlwaysStoppedAnimation<Color>(c.primary),
            ),
          ),
        ],
      ],
    );
  }

  _StepVisualState _nodeState({
    required int i,
    required int activeIdx,
    required bool isDone,
    required bool isFailed,
    required bool isRolledBack,
  }) {
    if (isDone) return _StepVisualState.completed;
    if (i < activeIdx) return _StepVisualState.completed;
    if (i == activeIdx) {
      if (isRolledBack) return _StepVisualState.rolledBack;
      if (isFailed) return _StepVisualState.failed;
      return _StepVisualState.active;
    }
    return _StepVisualState.pending;
  }
}

enum _StepVisualState { pending, active, completed, failed, rolledBack }

class _StepNode extends StatelessWidget {
  const _StepNode({
    required this.index,
    required this.label,
    required this.state,
    required this.compact,
  });

  final int index;
  final String label;
  final _StepVisualState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (Color dotBg, Color dotFg, Color textColor, IconData? icon) =
        switch (state) {
      _StepVisualState.completed => (
          c.done,
          Colors.white,
          c.textSecondary,
          Icons.check_rounded,
        ),
      _StepVisualState.active => (
          c.primary,
          Colors.white,
          c.primary,
          null,
        ),
      _StepVisualState.failed => (
          c.confirm,
          Colors.white,
          c.confirm,
          Icons.close_rounded,
        ),
      _StepVisualState.rolledBack => (
          c.working,
          Colors.white,
          c.working,
          Icons.undo_rounded,
        ),
      _StepVisualState.pending => (
          c.surfaceSubtle,
          c.textTertiary,
          c.textTertiary,
          null,
        ),
    };
    final size = compact ? 16.0 : 18.0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: dotBg,
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: icon != null
              ? Icon(icon, size: compact ? 10.5 : 12, color: dotFg)
              : Text(
                  '${index + 1}',
                  style: TextStyle(
                    fontSize: compact ? 9.5 : 10,
                    fontWeight: FontWeight.w700,
                    color: dotFg,
                    fontFeatures: kTabularFigures,
                  ),
                ),
        ),
        const SizedBox(height: 3),
        Text(
          label,
          style: TextStyle(
            fontSize: compact ? 10 : 10.5,
            fontWeight: state == _StepVisualState.active ||
                    state == _StepVisualState.failed ||
                    state == _StepVisualState.rolledBack
                ? FontWeight.w600
                : FontWeight.w500,
            color: textColor,
          ),
        ),
      ],
    );
  }
}

/// 单台设备的详细远程升级进度卡（设备详情页与单机展示用）。
class UpgradeDeviceProgressCard extends StatelessWidget {
  const UpgradeDeviceProgressCard({
    super.key,
    required this.command,
    this.machineName,
    this.onDismiss,
  });

  final MachineCommand command;
  final String? machineName;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (fg, bg) = _toneFor(c, command);
    final target = command.resolvedTargetVersion;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: command.isActive
              ? c.primary.withValues(alpha: 0.3)
              : fg.withValues(alpha: 0.35),
        ),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (command.isActive)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: fg,
                  ),
                )
              else
                Icon(
                  command.isSuccess
                      ? Icons.check_circle_rounded
                      : (command.isRolledBack
                          ? Icons.history_rounded
                          : Icons.error_outline_rounded),
                  size: 16,
                  color: fg,
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  machineName != null && machineName!.isNotEmpty
                      ? '$machineName${target.isNotEmpty ? ' · 目标 $target' : ''}'
                      : (target.isNotEmpty ? '远程升级至 $target' : '远程升级进度'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
                child: Text(
                  command.shortStageLabel,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: fg,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (command.isTerminal && onDismiss != null) ...[
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  onTap: onDismiss,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.close_rounded,
                      size: 15,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          UpgradeStepBar(command: command),
          const SizedBox(height: 9),
          Text(
            command.displayMessage,
            style: TextStyle(
              fontSize: 12,
              color: command.isActive || command.isSuccess
                  ? c.textSecondary
                  : fg,
              height: 1.35,
            ),
          ),
          if (command.isRolledBack) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: c.workingSoft,
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Text(
                '设备已自动切回旧版本并保持在线，无需人工抢修。',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: c.working,
                ),
              ),
            ),
          ],
          if (command.isActive) ...[
            const SizedBox(height: 4),
            Text(
              '升级流程由服务端托管，离开当前页面不会中断或丢失进度。',
              style: TextStyle(
                fontSize: 11,
                color: c.textTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 设备列表页顶部的全局升级任务面板（支持单台与多台批量并发进度追踪）。
class UpgradeFleetBanner extends StatelessWidget {
  const UpgradeFleetBanner({
    super.key,
    required this.commands,
    required this.machineNames,
    required this.onDismissOne,
    required this.onDismissFinished,
    this.onTapMachine,
  });

  final List<MachineCommand> commands;
  final Map<String, String> machineNames;
  final ValueChanged<String> onDismissOne;
  final VoidCallback onDismissFinished;
  final ValueChanged<String>? onTapMachine;

  @override
  Widget build(BuildContext context) {
    if (commands.isEmpty) return const SizedBox.shrink();
    if (commands.length == 1) {
      final cmd = commands.first;
      return UpgradeDeviceProgressCard(
        command: cmd,
        machineName: machineNames[cmd.machineId] ?? cmd.machineId,
        onDismiss: cmd.isTerminal ? () => onDismissOne(cmd.id) : null,
      );
    }

    final c = context.qingya;
    final activeCount = commands.where((e) => e.isActive).length;
    final doneCount = commands.where((e) => e.isSuccess).length;
    final rbCount = commands.where((e) => e.isRolledBack).length;
    final failCount = commands
        .where((e) => e.isTerminal && !e.isSuccess && !e.isRolledBack)
        .length;
    final hasFinished = commands.any((e) => e.isTerminal);

    final summaryParts = <String>[
      if (activeCount > 0) '进行中 $activeCount',
      if (doneCount > 0) '成功 $doneCount',
      if (rbCount > 0) '已回滚 $rbCount',
      if (failCount > 0) '失败 $failCount',
    ];

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(
          color: activeCount > 0
              ? c.primary.withValues(alpha: 0.3)
              : c.hairline,
        ),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (activeCount > 0)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: c.primary,
                  ),
                )
              else
                Icon(
                  failCount == 0 && rbCount == 0
                      ? Icons.check_circle_rounded
                      : Icons.info_outline_rounded,
                  size: 16,
                  color: failCount == 0 && rbCount == 0 ? c.done : c.working,
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  activeCount > 0
                      ? '批量远程升级（${summaryParts.join(' · ')}）'
                      : '远程升级结果（${summaryParts.join(' · ')}）',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (hasFinished)
                TextButton(
                  onPressed: onDismissFinished,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    minimumSize: const Size(0, 28),
                  ),
                  child: const Text('清除已完成', style: TextStyle(fontSize: 12)),
                ),
            ],
          ),
          if (activeCount > 0) ...[
            const SizedBox(height: 3),
            Text(
              '升级任务已托管至后端，切走页面也不会中断。',
              style: TextStyle(fontSize: 11, color: c.textTertiary),
            ),
          ],
          const SizedBox(height: 10),
          for (var i = 0; i < commands.length; i++) ...[
            if (i > 0) Divider(height: 16, color: c.divider),
            _FleetUpgradeItem(
              command: commands[i],
              machineName:
                  machineNames[commands[i].machineId] ?? commands[i].machineId,
              onTap: onTapMachine == null
                  ? null
                  : () => onTapMachine!(commands[i].machineId),
              onDismiss: commands[i].isTerminal
                  ? () => onDismissOne(commands[i].id)
                  : null,
            ),
          ],
        ],
      ),
    );
  }
}

class _FleetUpgradeItem extends StatelessWidget {
  const _FleetUpgradeItem({
    required this.command,
    required this.machineName,
    this.onTap,
    this.onDismiss,
  });

  final MachineCommand command;
  final String machineName;
  final VoidCallback? onTap;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final (fg, _) = _toneFor(c, command);
    final target = command.resolvedTargetVersion;

    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  target.isNotEmpty ? '$machineName · $target' : machineName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              UpgradeInlinePill(command: command),
              if (onDismiss != null) ...[
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  onTap: onDismiss,
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          UpgradeStepBar(command: command, compact: true),
          const SizedBox(height: 5),
          Text(
            command.displayMessage,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: command.isActive || command.isSuccess
                  ? c.textSecondary
                  : fg,
            ),
          ),
        ],
      ),
    );
  }
}

(Color fg, Color bg) _toneFor(QingyaPalette c, MachineCommand cmd) {
  if (cmd.isSuccess) return (c.done, c.doneSoft);
  if (cmd.isRolledBack) return (c.working, c.workingSoft);
  if (cmd.status == 'failed' || cmd.isTimedOut) return (c.confirm, c.confirmSoft);
  return (c.primary, c.primarySoft);
}
