import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/api/rest_client.dart';
import '../../../data/desktop/desktop_monitor.dart';
import '../../../data/desktop/desktop_platform.dart';
import '../../../data/prefs/settings_store.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../pages/devices_page.dart';
import '../../pages/session_detail_page.dart';
import '../../shell/responsive_layout.dart';
import 'brand_mark.dart';
import 'dashboard_card.dart';

/// 全局命令与全文搜索面板（Ctrl+K / ⌘K）：
/// 支持 FTS5 历史会话实时检索、设备快速跳转、页面导航与高频快捷操作。
Future<void> showQingyaCommandPalette(
  BuildContext context,
  WidgetRef ref,
) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.42),
    builder: (ctx) => _CommandPaletteDialog(parentContext: context, ref: ref),
  );
}

enum _PaletteItemKind { action, machine, session }

class _PaletteItem {
  const _PaletteItem({
    required this.kind,
    required this.title,
    this.subtitle,
    this.trailing,
    this.icon,
    this.agent,
    this.online,
    required this.onSelect,
  });

  final _PaletteItemKind kind;
  final String title;
  final String? subtitle;
  final String? trailing;
  final IconData? icon;
  final String? agent;
  final bool? online;
  final VoidCallback onSelect;
}

class _CommandPaletteDialog extends StatefulWidget {
  const _CommandPaletteDialog({
    required this.parentContext,
    required this.ref,
  });

  final BuildContext parentContext;
  final WidgetRef ref;

  @override
  State<_CommandPaletteDialog> createState() => _CommandPaletteDialogState();
}

class _CommandPaletteDialogState extends State<_CommandPaletteDialog> {
  final _ctrl = TextEditingController();
  final _focusNode = FocusNode();
  Timer? _debounce;
  bool _searching = false;
  List<SessionHistoryItem> _sessions = const [];
  int _selectedIdx = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_searchSessions(''));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    setState(() => _selectedIdx = 0);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 200), () {
      unawaited(_searchSessions(value));
    });
  }

  Future<void> _searchSessions(String raw) async {
    final settings = widget.ref.read(settingsProvider);
    if (settings.demoMode) {
      final q = raw.trim().toLowerCase();
      final status = widget.ref.read(statusRepositoryProvider);
      final demo = status.sessions.where((s) {
        if (q.isEmpty) return true;
        return '${s.title} ${s.cwd} ${s.agent} ${s.machineName ?? ''}'
            .toLowerCase()
            .contains(q);
      }).take(6).map((s) {
        return SessionHistoryItem(
          machineId: s.machineId,
          machineName: s.machineName ?? s.machineId,
          agent: s.agent,
          sessionId: s.sessionId,
          title: s.title,
          cwd: s.cwd,
          lastAt: s.updatedAt,
          metrics: UsageMetrics(realUsage: s.realUsage ?? 0),
        );
      }).toList();
      if (mounted) {
        setState(() {
          _sessions = demo;
          _searching = false;
        });
      }
      return;
    }

    if (settings.baseUrl.trim().isEmpty || settings.apiKey.trim().isEmpty) {
      return;
    }
    if (mounted) setState(() => _searching = true);
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
      );
      final page = await client.fetchSessionHistory(
        query: raw.trim(),
        limit: 8,
        sort: 'last_at',
      );
      if (!mounted) return;
      setState(() {
        _sessions = page.items;
        _searching = false;
      });
    } catch (_) {
      if (mounted) setState(() => _searching = false);
    }
  }

  List<_PaletteItem> _buildItems() {
    final q = _ctrl.text.trim().toLowerCase();
    final navCtx = widget.parentContext;
    final ref = widget.ref;
    final settings = ref.read(settingsProvider);
    final machines = ref.read(statusRepositoryProvider).machines;
    final out = <_PaletteItem>[];

    void closeAnd(VoidCallback fn) {
      Navigator.of(context).pop();
      fn();
    }

    // 1. 历史会话匹配结果（有关键词时优先置顶）
    final sessionItems = <_PaletteItem>[
      for (final item in _sessions)
        _PaletteItem(
          kind: _PaletteItemKind.session,
          title: item.title.isNotEmpty ? item.title : item.sessionId,
          subtitle: [
            item.machineName.isNotEmpty ? item.machineName : item.machineId,
            if (item.cwd.isNotEmpty) item.cwd,
          ].join(' · '),
          trailing: formatTokens(item.metrics.realUsage, empty: '0'),
          agent: item.agent,
          onSelect: () => closeAnd(() {
            if (isWideLayout(navCtx)) {
              unawaited(
                showQingyaDetailDrawer(
                  navCtx,
                  title: item.title.isNotEmpty ? item.title : item.sessionId,
                  child: SessionDetailPage(
                    machineId: item.machineId,
                    agent: item.agent,
                    sessionId: item.sessionId,
                    embedded: true,
                  ),
                ),
              );
            } else {
              navCtx.push(
                '/sessions/${Uri.encodeComponent(item.machineId)}/${Uri.encodeComponent(item.agent)}/${Uri.encodeComponent(item.sessionId)}',
              );
            }
          }),
        ),
    ];

    // 2. 设备快速直达
    final machineItems = <_PaletteItem>[
      for (final m in machines)
        if (q.isEmpty ||
            '${m.machineName} ${m.machineId} ${m.platform} ${m.version}'
                .toLowerCase()
                .contains(q))
          _PaletteItem(
            kind: _PaletteItemKind.machine,
            title: m.machineName,
            subtitle: '${platformDisplayName(m.platform)}'
                '${m.version.isNotEmpty ? ' · ${m.version}' : ''}',
            trailing: m.online ? '在线' : '离线',
            online: m.online,
            onSelect: () => closeAnd(() {
              if (isWideLayout(navCtx)) {
                unawaited(
                  showQingyaDetailDrawer(
                    navCtx,
                    title: m.machineName,
                    child: DeviceDetailPage(
                      machineId: m.machineId,
                      embedded: true,
                    ),
                  ),
                );
              } else {
                navCtx.push('/devices/${m.machineId}');
              }
            }),
          ),
    ];

    // 3. 快捷导航与运维操作
    final allActions = <_PaletteItem>[
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '添加新设备（生成 10 分钟一次性配对命令）',
        subtitle: 'devices · pair · add',
        icon: Icons.add_link_rounded,
        onSelect: () => closeAnd(() {
          unawaited(showAddDevicePairingDialog(navCtx, ref));
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '跳转到 总览',
        subtitle: '/home · dashboard',
        icon: Icons.grid_view_rounded,
        onSelect: () => closeAnd(() => navCtx.go('/home')),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '跳转到 会话列表',
        subtitle: '/sessions · history',
        icon: Icons.chat_bubble_outline_rounded,
        onSelect: () => closeAnd(() => navCtx.go('/sessions')),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '跳转到 设备运维台',
        subtitle: '/devices · fleet',
        icon: Icons.dns_outlined,
        onSelect: () => closeAnd(() => navCtx.go('/devices')),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '跳转到 用量分析中心',
        subtitle: '/usage · cost · token',
        icon: Icons.bar_chart_rounded,
        onSelect: () => closeAnd(() => navCtx.go('/usage')),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '跳转到 调用记录',
        subtitle: '/records · requests · events · logs',
        icon: Icons.receipt_long_rounded,
        onSelect: () => closeAnd(() => navCtx.go('/records')),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '跳转到 系统设置',
        subtitle: '/settings',
        icon: Icons.tune_rounded,
        onSelect: () => closeAnd(() => navCtx.go('/settings')),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: settings.themeMode == AppThemeMode.dark
            ? '切换为 浅色主题'
            : '切换为 深色主题',
        subtitle: 'theme · dark · light',
        icon: Icons.contrast_rounded,
        onSelect: () => closeAnd(() {
          final next = settings.themeMode == AppThemeMode.dark
              ? AppThemeMode.light
              : AppThemeMode.dark;
          unawaited(
            ref.read(settingsProvider.notifier).save(
                  settings.copyWith(themeMode: next),
                ),
          );
        }),
      ),
      if (isDesktopMonitorSupported)
        _PaletteItem(
          kind: _PaletteItemKind.action,
          title: '重启本机内置监测端',
          subtitle: 'monitor · restart',
          icon: Icons.restart_alt_rounded,
          onSelect: () => closeAnd(() {
            unawaited(DesktopMonitorController.instance.restart());
          }),
        ),
    ];

    final matchedActions = allActions.where((a) {
      if (q.isEmpty) return true;
      return '${a.title} ${a.subtitle ?? ''}'.toLowerCase().contains(q);
    }).toList();

    if (q.isNotEmpty) {
      out.addAll(sessionItems);
      out.addAll(machineItems);
      out.addAll(matchedActions);
    } else {
      out.addAll(matchedActions.take(6));
      out.addAll(machineItems.take(4));
      out.addAll(sessionItems.take(5));
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final items = _buildItems();
    final safeIdx =
        items.isEmpty ? 0 : _selectedIdx.clamp(0, items.length - 1);

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 48),
      backgroundColor: c.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: c.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580, maxHeight: 520),
        child: Focus(
          onKeyEvent: (_, event) {
            if (event is! KeyDownEvent) return KeyEventResult.ignored;
            if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
              if (items.isNotEmpty) {
                setState(() => _selectedIdx = (safeIdx + 1) % items.length);
              }
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
              if (items.isNotEmpty) {
                setState(
                  () => _selectedIdx =
                      (safeIdx - 1 + items.length) % items.length,
                );
              }
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.enter) {
              if (items.isNotEmpty) {
                items[safeIdx].onSelect();
              }
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 顶部搜索输入栏
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
                child: Row(
                  children: [
                    Icon(
                      Icons.search_rounded,
                      size: 18,
                      color: c.textTertiary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _ctrl,
                        focusNode: _focusNode,
                        autofocus: true,
                        onChanged: _onQueryChanged,
                        style: TextStyle(fontSize: 14, color: c.textPrimary),
                        decoration: InputDecoration(
                          hintText: '搜索历史会话、设备或输入快捷操作…',
                          hintStyle: TextStyle(
                            fontSize: 13.5,
                            color: c.textTertiary,
                          ),
                          filled: false,
                          isDense: true,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                    if (_searching)
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: c.primary,
                        ),
                      )
                    else
                      const KbdChip(label: 'Esc'),
                  ],
                ),
              ),
              Divider(height: 1, color: c.border),
              // 结果列表
              Flexible(
                child: items.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 32),
                        child: Text(
                          '没有匹配的历史会话、设备或快捷操作',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: c.textTertiary,
                          ),
                        ),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 6,
                        ),
                        itemCount: items.length,
                        itemBuilder: (_, idx) {
                          final item = items[idx];
                          final selected = idx == safeIdx;
                          return Material(
                            color: selected
                                ? c.surfaceHover
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: item.onSelect,
                              onHover: (hovering) {
                                if (hovering && _selectedIdx != idx) {
                                  setState(() => _selectedIdx = idx);
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                child: Row(
                                  children: [
                                    if (item.agent != null)
                                      AgentBadge(
                                        agent: item.agent!,
                                        compact: true,
                                      )
                                    else if (item.online != null)
                                      Container(
                                        width: 8,
                                        height: 8,
                                        margin: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: item.online!
                                              ? c.online
                                              : c.offline,
                                          shape: BoxShape.circle,
                                        ),
                                      )
                                    else
                                      Icon(
                                        item.icon ?? Icons.bolt_rounded,
                                        size: 16,
                                        color: selected
                                            ? c.primary
                                            : c.textSecondary,
                                      ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            item.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            ),
                                          ),
                                          if (item.subtitle != null &&
                                              item.subtitle!.isNotEmpty)
                                            Text(
                                              item.subtitle!,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: c.textTertiary,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                    if (item.trailing != null &&
                                        item.trailing!.isNotEmpty) ...[
                                      const SizedBox(width: 8),
                                      Text(
                                        item.trailing!,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: c.textSecondary,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              Divider(height: 1, color: c.border),
              // 底部快捷键提示
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    const KbdChip(label: '↑↓'),
                    const SizedBox(width: 4),
                    Text(
                      '选择',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                    const SizedBox(width: 12),
                    const KbdChip(label: 'Enter'),
                    const SizedBox(width: 4),
                    Text(
                      '打开',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                    const Spacer(),
                    Text(
                      'FTS5 全文检索',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFamily: 'monospace',
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
