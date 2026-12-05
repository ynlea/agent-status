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
import '../widgets/prototype_widgets.dart';

/// 设置页：桌面端居中限宽（最大 760px），不再拉满整屏；统一使用新设计令牌。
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
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final c = ctx.qingya;
          return AlertDialog(
            title: Text('发现新版本 ${result.tag}'),
            content: Text(
              result.releaseNotes.isEmpty
                  ? '当前 ${result.localVersion}，是否下载并安装？\n来源：GitHub Release'
                  : result.releaseNotes.length > 400
                      ? '${result.releaseNotes.substring(0, 400)}…'
                      : result.releaseNotes,
              style: TextStyle(
                fontSize: 13,
                color: c.textSecondary,
                height: 1.4,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('稍后'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 38),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('下载安装'),
              ),
            ],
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

    final list = ListView(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        wide ? 18 : 10,
        wide ? 24 : 16,
        32,
      ),
      children: [
        PageTopBar(
          title: '设置',
          subtitle: '服务连接、通知提醒、外观主题与更新',
          connected: snapshot.connected,
        ),
        const SizedBox(height: 18),
        const QingyaSectionCaption('连接设置'),
        QingyaGroupCard(
          children: [
            _SettingsValueRow(
              icon: Icons.dns_outlined,
              label: '服务地址',
              value: settings.baseUrl.isEmpty ? '未配置' : settings.baseUrl,
              onTap: () => context.push('/setup'),
            ),
            Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
            _SettingsValueRow(
              icon: Icons.key_outlined,
              label: '访问密钥',
              value: settings.apiKey.isEmpty ? '未配置' : '••••••••••••',
              onTap: () => context.push('/setup'),
            ),
            Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
            _SettingsValueRow(
              icon: isQingyaDesktop
                  ? Icons.desktop_windows_outlined
                  : Icons.notifications_active_outlined,
              label: isQingyaDesktop ? '桌面驻留' : '后台监测',
              value: isQingyaDesktop ? '灵动岛 + 系统托盘' : _monitorStatus,
              onTap: isQingyaDesktop ? null : _refreshMonitorLabel,
            ),
          ],
        ),
        if (isDesktopMonitorSupported) ...[
          const SizedBox(height: 20),
          const QingyaSectionCaption('本机内置监测端'),
          QingyaGroupCard(
            children: [
              _SettingsSwitchRow(
                label: '启用本机内置监测端',
                subtitle: '桌面端自动托管本机代理采集，并自动停用旧的独立监测服务',
                value: settings.desktopMonitorEnabled,
                onChanged: (value) =>
                    save(settings.copyWith(desktopMonitorEnabled: value)),
              ),
              Divider(height: 1, indent: 14, endIndent: 14, color: c.divider),
              _SettingsValueRow(
                icon: _desktopMonitor.running
                    ? Icons.play_circle_outline_rounded
                    : Icons.pause_circle_outline_rounded,
                label: '运行状态',
                value: _desktopMonitor.pid != null
                    ? '${_desktopMonitor.statusLabel} · PID ${_desktopMonitor.pid}'
                    : _desktopMonitor.statusLabel,
                accentValue: _desktopMonitor.running,
                onTap: settings.desktopMonitorEnabled && !settings.demoMode
                    ? () => unawaited(DesktopMonitorController.instance.restart())
                    : null,
              ),
              if (_desktopMonitor.binaryPath.isNotEmpty) ...[
                Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
                _SettingsValueRow(
                  icon: Icons.memory_rounded,
                  label: '监测程序',
                  value: _desktopMonitor.binaryPath,
                ),
              ],
              if (_desktopMonitor.configPath.isNotEmpty) ...[
                Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
                _SettingsValueRow(
                  icon: Icons.tune_rounded,
                  label: '配置文件',
                  value: _desktopMonitor.configPath,
                ),
              ],
              if ((_desktopMonitor.lastError ?? '').isNotEmpty) ...[
                Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                  child: Text(
                    _desktopMonitor.lastError!,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.confirm,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
        if (isQingyaDesktop) ...[
          const SizedBox(height: 20),
          const QingyaSectionCaption('桌面灵动岛'),
          QingyaGroupCard(
            children: [
              _SettingsSwitchRow(
                label: '启用顶栏灵动岛',
                subtitle: '关闭主窗口后自动收起为屏幕顶部微胶囊，点击展开迷你指挥面板',
                value: settings.islandEnabled,
                onChanged: (value) =>
                    save(settings.copyWith(islandEnabled: value)),
              ),
            ],
          ),
        ],
        const SizedBox(height: 20),
        const QingyaSectionCaption('通知与筛选规则'),
        QingyaGroupCard(
          children: [
            _SettingsSwitchRow(
              label: '接收通知（总开关）',
              value: allNotifications,
              onChanged: (value) => save(
                settings.copyWith(
                  notifyConfirm: value,
                  notifyWorking: value,
                  notifyDone: value,
                ),
              ),
            ),
            Divider(height: 1, indent: 14, endIndent: 14, color: c.divider),
            _SettingsSwitchRow(
              label: '需确认（红色）',
              dotColor: c.confirm,
              value: settings.notifyConfirm,
              onChanged: (value) =>
                  save(settings.copyWith(notifyConfirm: value)),
            ),
            Divider(height: 1, indent: 14, endIndent: 14, color: c.divider),
            _SettingsSwitchRow(
              label: '工作中（黄色）',
              dotColor: c.working,
              value: settings.notifyWorking,
              onChanged: (value) =>
                  save(settings.copyWith(notifyWorking: value)),
            ),
            Divider(height: 1, indent: 14, endIndent: 14, color: c.divider),
            _SettingsSwitchRow(
              label: '已完成（绿色）',
              dotColor: c.done,
              value: settings.notifyDone,
              onChanged: (value) => save(settings.copyWith(notifyDone: value)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            isQingyaDesktop
                ? '三类开关同时决定哪些状态进入顶栏灵动岛提醒。开启上方「本机内置监测端」即可自动采集本机代理数据。'
                : '开启后通知栏会显示「轻芽后台监听」，点「后台监测」可手动重新拉起。演示模式不启后台服务。',
            style: TextStyle(
              fontSize: 11.5,
              color: c.textTertiary,
              height: 1.4,
            ),
          ),
        ),
        const SizedBox(height: 20),
        const QingyaSectionCaption('外观主题'),
        QingyaGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '主题模式',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '深浅双主题同等适配桌面与手机',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: c.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  SegmentedToggle<AppThemeMode>(
                    value: settings.themeMode,
                    options: const [
                      (AppThemeMode.system, '系统'),
                      (AppThemeMode.light, '浅色'),
                      (AppThemeMode.dark, '深色'),
                    ],
                    onChanged: (mode) => save(settings.copyWith(themeMode: mode)),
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
              label: '灵动岛外观预览',
              value: '交互式查看 4 种形态',
              onTap: () => context.push('/island-preview'),
            ),
            Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
            _SettingsValueRow(
              icon: Icons.info_outline_rounded,
              label: '版本信息',
              value: ref.watch(packageInfoProvider).when(
                    data: (info) => info.versionWithBuild,
                    loading: () => '…',
                    error: (_, __) => 'v0.5.0',
                  ),
            ),
            Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
            _SettingsValueRow(
              icon: Icons.system_update_alt_rounded,
              label: '检查更新',
              value: _downloading
                  ? (_updateHint ?? '下载中…')
                  : (_checkingUpdate
                      ? '检查中…'
                      : (_updateHint ??
                          (isQingyaDesktop
                              ? 'GitHub Release (Windows)'
                              : 'GitHub Release'))),
              onTap: (_checkingUpdate || _downloading) ? null : _checkForUpdate,
            ),
            if (_downloading)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LinearProgressIndicator(
                      value: _downloadProgress,
                      minHeight: 4,
                      borderRadius: BorderRadius.circular(4),
                      color: c.primary,
                      backgroundColor: c.primarySoft,
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () => setState(() => _cancelDownload = true),
                        child: Text(
                          '取消下载',
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (settings.demoMode) ...[
              Divider(height: 1, indent: 44, endIndent: 14, color: c.divider),
              _SettingsValueRow(
                icon: Icons.logout_rounded,
                label: '演示模式',
                value: '退出演示并配置真实服务',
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
      body: SafeArea(
        bottom: false,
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
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        child: Row(
          children: [
            Icon(icon, size: 18, color: c.textSecondary),
            const SizedBox(width: 12),
            Text(
              label,
              style: TextStyle(
                fontSize: 13.5,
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
                  fontSize: 12,
                  fontWeight: accentValue ? FontWeight.w600 : FontWeight.w400,
                  color: accentValue ? c.primary : c.textSecondary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
            if (onTap != null) ...[
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: c.textTertiary,
              ),
            ],
          ],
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
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 7, 10, 7),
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
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: c.textPrimary,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textTertiary,
                      height: 1.3,
                    ),
                  ),
                ],
              ],
            ),
          ),
          Transform.scale(
            scale: 0.85,
            child: Switch(value: value, onChanged: onChanged),
          ),
        ],
      ),
    );
  }
}
