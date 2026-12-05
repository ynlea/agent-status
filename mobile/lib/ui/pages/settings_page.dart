import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_monitor.dart';
import '../../data/desktop/desktop_platform.dart';
import '../../data/monitor/monitor_bridge.dart';
import '../../data/prefs/package_info_provider.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/status_repository.dart';
import '../../data/update/app_update_service.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/prototype_widgets.dart';

/// 设置页：统一半透明吸顶页头，桌面端居中限宽，技术诊断信息默认折叠收纳。
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  String _monitorStatus = MonitorBridge.lastStatus;
  DesktopMonitorState _desktopMonitor = DesktopMonitorController.instance.state;
  StreamSubscription<DesktopMonitorState>? _desktopMonitorSub;
  final _updater = AppUpdateService();
  bool _checkingUpdate = false;
  bool _downloading = false;
  bool _cancelDownload = false;
  double? _downloadProgress;
  String? _updateHint;

  Future<void> _refreshMonitorLabel() async {
    final s = ref.read(settingsProvider);
    await MonitorBridge.apply(s);
    await DesktopMonitorController.instance.apply(s);
    if (!mounted) return;
    setState(() {
      _monitorStatus = MonitorBridge.lastStatus;
      _desktopMonitor = DesktopMonitorController.instance.state;
    });
  }

  @override
  void initState() {
    super.initState();
    _desktopMonitorSub =
        DesktopMonitorController.instance.stateStream.listen((next) {
      if (!mounted) return;
      setState(() => _desktopMonitor = next);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshMonitorLabel();
    });
  }

  @override
  void dispose() {
    unawaited(_desktopMonitorSub?.cancel() ?? Future.value());
    super.dispose();
  }

  Future<void> _checkForUpdate() async {
    if (_checkingUpdate || _downloading) return;
    setState(() {
      _checkingUpdate = true;
      _updateHint = '正在检查…';
    });
    try {
      final info = await ref.read(packageInfoProvider.future);
      final result = await _updater.checkLatest(info.version);
      if (!mounted) return;
      if (!result.ok) {
        setState(() => _updateHint = result.message ?? '检查失败');
        return;
      }
      if (!result.hasUpdate) {
        setState(() => _updateHint = '已是最新（${result.tag}）');
        return;
      }
      if (result.apkUrl == null || result.apkUrl!.isEmpty) {
        setState(() => _updateHint = '发现 ${result.tag}，但未找到安装包');
        return;
      }
      setState(() => _updateHint = '发现 ${result.tag}');
      final go = await showQingyaAdaptiveSheet<bool>(
        context: context,
        desktopMaxWidth: 440,
        builder: (ctx) {
          final c = ctx.qingya;
          final notes = result.releaseNotes.isEmpty
              ? '当前版本 ${result.localVersion}，是否下载并安装新版本？'
              : result.releaseNotes.length > 420
                  ? '${result.releaseNotes.substring(0, 420)}…'
                  : result.releaseNotes;
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '发现新版本 ${result.tag}',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  notes,
                  style: TextStyle(
                    fontSize: 13,
                    color: c.textSecondary,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('稍后'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('下载安装'),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      );
      if (go == true && mounted) {
        await _downloadAndInstall(result);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _updateHint = '检查失败：$e');
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _downloadAndInstall(AppUpdateCheckResult result) async {
    final url = result.apkUrl;
    if (url == null || url.isEmpty) return;
    setState(() {
      _downloading = true;
      _cancelDownload = false;
      _downloadProgress = 0;
      _updateHint = '下载中…';
    });
    try {
      final file = await _updater.downloadApk(
        url: url,
        tag: result.tag,
        isCancelled: () => _cancelDownload,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            if (total != null && total > 0) {
              _downloadProgress = (received / total).clamp(0.0, 1.0);
              final mb = (received / 1024 / 1024).toStringAsFixed(1);
              final tmb = (total / 1024 / 1024).toStringAsFixed(1);
              _updateHint = '下载中 $mb / $tmb MB';
            } else {
              _downloadProgress = null;
              final mb = (received / 1024 / 1024).toStringAsFixed(1);
              _updateHint = '下载中 $mb MB';
            }
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _downloadProgress = 1;
        _updateHint = '正在打开安装…';
      });
      await _updater.installApk(file.path);
      if (!mounted) return;
      setState(() => _updateHint = '已调起系统安装');
    } catch (e) {
      if (!mounted) return;
      setState(() => _updateHint = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _downloading = false;
          _downloadProgress = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final settings = ref.watch(settingsProvider);
    final snapshot = ref.watch(statusRepositoryProvider);
    final allNotifications =
        settings.notifyConfirm && settings.notifyWorking && settings.notifyDone;

    Future<void> save(AppSettings next) async {
      await ref.read(settingsProvider.notifier).save(next);
      await ref.read(statusRepositoryProvider.notifier).refresh();
      await _refreshMonitorLabel();
    }

    final hasDiagnostics = _desktopMonitor.pid != null ||
        _desktopMonitor.binaryPath.isNotEmpty ||
        _desktopMonitor.configPath.isNotEmpty;

    final list = ListView(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        wide ? 18 : 14,
        wide ? 24 : 16,
        MediaQuery.paddingOf(context).bottom + 32,
      ),
      children: [
        QingyaDisconnectBanner(
          connected: snapshot.connected,
          error: snapshot.error,
          onRetry: () => ref.read(statusRepositoryProvider.notifier).refresh(),
        ),
        const QingyaSectionCaption('连接'),
        QingyaGroupCard(
          children: [
            _SettingsValueRow(
              icon: Icons.dns_outlined,
              label: '服务地址',
              value: settings.baseUrl.isEmpty ? '未配置' : settings.baseUrl,
              onTap: () => context.push('/setup'),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: Icons.key_outlined,
              label: '访问密钥',
              value: settings.apiKey.isEmpty ? '未配置' : '••••••••••••',
              onTap: () => context.push('/setup'),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: isQingyaDesktop
                  ? Icons.desktop_windows_outlined
                  : Icons.notifications_active_outlined,
              label: isQingyaDesktop ? '桌面驻留' : '后台监测',
              value: isQingyaDesktop ? '灵动岛与托盘' : _monitorStatus,
              onTap: isQingyaDesktop ? null : _refreshMonitorLabel,
            ),
          ],
        ),
        if (isDesktopMonitorSupported) ...[
          const SizedBox(height: 20),
          const QingyaSectionCaption('本机监测'),
          QingyaGroupCard(
            children: [
              _SettingsSwitchRow(
                label: '自动监测本机',
                subtitle: '连接服务后自动采集本机活跃会话与用量',
                value: settings.desktopMonitorEnabled,
                onChanged: (value) =>
                    save(settings.copyWith(desktopMonitorEnabled: value)),
              ),
              Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
              _SettingsValueRow(
                icon: _desktopMonitor.running
                    ? Icons.play_circle_outline_rounded
                    : Icons.pause_circle_outline_rounded,
                label: '运行状态',
                value: _desktopMonitor.statusLabel,
                accentValue: _desktopMonitor.running,
                onTap: settings.desktopMonitorEnabled && !settings.demoMode
                    ? () => unawaited(DesktopMonitorController.instance.restart())
                    : null,
              ),
              if ((_desktopMonitor.lastError ?? '').isNotEmpty) ...[
                Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Text(
                    _desktopMonitor.lastError!,
                    style: TextStyle(
                      fontSize: 12,
                      color: c.confirm,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (hasDiagnostics) ...[
            const SizedBox(height: 10),
            QingyaCollapsibleSection(
              title: '诊断信息',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_desktopMonitor.pid != null)
                    _DiagRow(
                      label: '进程编号',
                      value: '${_desktopMonitor.pid}',
                    ),
                  if (_desktopMonitor.binaryPath.isNotEmpty)
                    _DiagRow(
                      label: '监测程序',
                      value: _desktopMonitor.binaryPath,
                    ),
                  if (_desktopMonitor.configPath.isNotEmpty)
                    _DiagRow(
                      label: '配置文件',
                      value: _desktopMonitor.configPath,
                    ),
                ],
              ),
            ),
          ],
        ],
        if (isQingyaDesktop) ...[
          const SizedBox(height: 20),
          const QingyaSectionCaption('桌面灵动岛'),
          QingyaGroupCard(
            children: [
              _SettingsSwitchRow(
                label: '启用顶栏灵动岛',
                subtitle: '关闭主窗口后收起为屏幕顶部状态胶囊',
                value: settings.islandEnabled,
                onChanged: (value) =>
                    save(settings.copyWith(islandEnabled: value)),
              ),
            ],
          ),
        ],
        const SizedBox(height: 20),
        const QingyaSectionCaption('通知提醒'),
        QingyaGroupCard(
          children: [
            _SettingsSwitchRow(
              label: '接收通知',
              value: allNotifications,
              onChanged: (value) => save(
                settings.copyWith(
                  notifyConfirm: value,
                  notifyWorking: value,
                  notifyDone: value,
                ),
              ),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _SettingsSwitchRow(
              label: '需确认',
              dotColor: c.confirm,
              value: settings.notifyConfirm,
              onChanged: (value) =>
                  save(settings.copyWith(notifyConfirm: value)),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _SettingsSwitchRow(
              label: '工作中',
              dotColor: c.working,
              value: settings.notifyWorking,
              onChanged: (value) =>
                  save(settings.copyWith(notifyWorking: value)),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            _SettingsSwitchRow(
              label: '已完成',
              dotColor: c.done,
              value: settings.notifyDone,
              onChanged: (value) => save(settings.copyWith(notifyDone: value)),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const QingyaSectionCaption('外观'),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: wide
                  ? Row(
                      children: [
                        Expanded(
                          child: Text(
                            '主题模式',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        SegmentedToggle<AppThemeMode>(
                          value: settings.themeMode,
                          options: const [
                            (AppThemeMode.system, '跟随系统'),
                            (AppThemeMode.light, '浅色'),
                            (AppThemeMode.dark, '深色'),
                          ],
                          onChanged: (mode) =>
                              save(settings.copyWith(themeMode: mode)),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '主题模式',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SegmentedToggle<AppThemeMode>(
                            value: settings.themeMode,
                            options: const [
                              (AppThemeMode.system, '跟随系统'),
                              (AppThemeMode.light, '浅色'),
                              (AppThemeMode.dark, '深色'),
                            ],
                            onChanged: (mode) =>
                                save(settings.copyWith(themeMode: mode)),
                          ),
                        ),
                      ],
                    ),
            ),
            Divider(height: 1, indent: 16, endIndent: 16, color: c.divider),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: wide
                  ? Row(
                      children: [
                        Expanded(
                          child: Text(
                            '色板风格',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        SegmentedToggle<AppColorPreset>(
                          value: settings.colorPreset,
                          options: const [
                            (AppColorPreset.neutral, '石墨纸白'),
                            (AppColorPreset.slate, '冷岩薄雾'),
                            (AppColorPreset.warm, '森墨暖砂'),
                          ],
                          onChanged: (preset) =>
                              save(settings.copyWith(colorPreset: preset)),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '色板风格',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SegmentedToggle<AppColorPreset>(
                            value: settings.colorPreset,
                            options: const [
                              (AppColorPreset.neutral, '石墨纸白'),
                              (AppColorPreset.slate, '冷岩薄雾'),
                              (AppColorPreset.warm, '森墨暖砂'),
                            ],
                            onChanged: (preset) =>
                                save(settings.copyWith(colorPreset: preset)),
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const QingyaSectionCaption('关于与更新'),
        QingyaGroupCard(
          children: [
            _SettingsValueRow(
              icon: Icons.layers_outlined,
              label: '灵动岛预览',
              value: '查看 4 种形态',
              onTap: () => context.push('/island-preview'),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: Icons.info_outline_rounded,
              label: '版本',
              value: ref.watch(packageInfoProvider).when(
                    data: (info) => info.versionWithBuild,
                    loading: () => '…',
                    error: (_, __) => 'v0.5.0',
                  ),
            ),
            Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
            _SettingsValueRow(
              icon: Icons.system_update_alt_rounded,
              label: '检查更新',
              value: _downloading
                  ? (_updateHint ?? '下载中…')
                  : (_checkingUpdate
                      ? '检查中…'
                      : (_updateHint ?? '检查新版本')),
              onTap: (_checkingUpdate || _downloading) ? null : _checkForUpdate,
            ),
            if (_downloading)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      child: LinearProgressIndicator(
                        value: _downloadProgress,
                        minHeight: 4,
                        color: c.primary,
                        backgroundColor: c.surfaceSubtle,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () => setState(() => _cancelDownload = true),
                        child: Text(
                          '取消下载',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (settings.demoMode) ...[
              Divider(height: 1, indent: 46, endIndent: 16, color: c.divider),
              _SettingsValueRow(
                icon: Icons.logout_rounded,
                label: '演示模式',
                value: '退出并连接真实服务',
                accentValue: true,
                onTap: () async {
                  await save(settings.copyWith(demoMode: false));
                  if (context.mounted) context.go('/welcome');
                },
              ),
            ],
          ],
        ),
      ],
    );

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '设置',
            maxWidth: 760,
            leading: !wide
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () => context.canPop()
                        ? context.pop()
                        : context.go('/home'),
                  )
                : null,
          ),
          Expanded(
            child: wide
                ? Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: list,
                    ),
                  )
                : list,
          ),
        ],
      ),
    );
  }
}

class _SettingsValueRow extends StatelessWidget {
  const _SettingsValueRow({
    required this.icon,
    required this.label,
    required this.value,
    this.onTap,
    this.accentValue = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final VoidCallback? onTap;
  final bool accentValue;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 50),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              Icon(icon, size: 18, color: c.textSecondary),
              const SizedBox(width: 12),
              Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight:
                        accentValue ? FontWeight.w600 : FontWeight.w400,
                    color: accentValue ? c.primary : c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (onTap != null) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 17,
                  color: c.textTertiary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsSwitchRow extends StatelessWidget {
  const _SettingsSwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.dotColor,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
        child: Row(
          children: [
            if (dotColor != null) ...[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: c.textPrimary,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            Switch(value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

class _DiagRow extends StatelessWidget {
  const _DiagRow({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SelectableText(
              value,
              style: qingyaMonoStyle(
                size: 11.5,
                color: c.textSecondary,
                tabular: false,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
