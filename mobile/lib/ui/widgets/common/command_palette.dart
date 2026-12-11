import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/api/rest_client.dart';
import '../../../data/desktop/desktop_monitor.dart';
import '../../../data/desktop/desktop_platform.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/prefs/settings_store.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../pages/devices_page.dart';
import '../../pages/session_detail_page.dart';
import '../../shell/responsive_layout.dart';
import '../mcp/mcp_common_widgets.dart';
import '../mcp/mcp_settings_sheet.dart';
import '../skills/skill_common_widgets.dart';
import '../workspace/workspace_navigation.dart';
import 'agent_icon.dart';
import 'brand_mark.dart';
import 'glass_surface.dart';

/// 全局快捷搜索面板：
/// - 桌面端：居中毛玻璃弹框 + 键盘上下导航
/// - 手机端：圆角毛玻璃底部抽屉（去掉桌面键盘快捷键提示与技术术语）
Future<void> showQingyaCommandPalette(
  BuildContext context,
  WidgetRef ref,
) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 560,
    mobileHeightFactor: 0.86,
    expandMobileHeight: true,
    builder: (ctx) => _CommandPaletteBody(parentContext: context, ref: ref),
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

class _CommandPaletteBody extends StatefulWidget {
  const _CommandPaletteBody({
    required this.parentContext,
    required this.ref,
  });

  final BuildContext parentContext;
  final WidgetRef ref;

  @override
  State<_CommandPaletteBody> createState() => _CommandPaletteBodyState();
}

class _CommandPaletteBodyState extends State<_CommandPaletteBody> {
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
    final conn = widget.ref.read(activeConnectionProvider);
    if (conn.demoMode) {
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

    if (!conn.canRequestApi) {
      return;
    }
    if (mounted) setState(() => _searching = true);
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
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

  String _shortDir(String raw) {
    final norm = raw.trim().replaceAll('\\', '/');
    if (norm.isEmpty) return '';
    final parts = norm.split('/').where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return norm;
    return parts.last;
  }

  List<_PaletteItem> _buildItems() {
    final q = _ctrl.text.trim().toLowerCase();
    final navCtx = widget.parentContext;
    final ref = widget.ref;
    final settings = ref.read(settingsProvider);
    final conn = ref.read(activeConnectionProvider);
    final isLocalMode = conn.isLocalMode;
    final machines = ref.read(statusRepositoryProvider).machines;
    final wide = isWideLayout(navCtx);
    final out = <_PaletteItem>[];

    void closeAnd(VoidCallback fn) {
      Navigator.of(context).pop();
      fn();
    }

    final sessionItems = <_PaletteItem>[
      for (final item in _sessions)
        _PaletteItem(
          kind: _PaletteItemKind.session,
          title: item.title.isNotEmpty ? item.title : item.sessionId,
          subtitle: [
            if (_shortDir(item.cwd).isNotEmpty) _shortDir(item.cwd),
            item.machineName.isNotEmpty ? item.machineName : item.machineId,
          ].join(' · '),
          trailing: formatTokens(item.metrics.realUsage, empty: ''),
          agent: item.agent,
          onSelect: () => closeAnd(() {
            if (wide) {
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

    final machineItems = <_PaletteItem>[
      for (final m in machines)
        if (q.isEmpty ||
            '${m.machineName} ${m.platform} ${isLocalMode ? '本机' : ''}'
                .toLowerCase()
                .contains(q))
          _PaletteItem(
            kind: _PaletteItemKind.machine,
            title: isLocalMode ? '${m.machineName}（本机）' : m.machineName,
            subtitle: platformDisplayName(m.platform),
            trailing: m.online ? '在线' : '离线',
            online: m.online,
            onSelect: () => closeAnd(() {
              if (isLocalMode) {
                navCtx.go('/devices');
                return;
              }
              if (wide) {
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
                navCtx.push('/device/${Uri.encodeComponent(m.machineId)}');
              }
            }),
          ),
    ];

    final allActions = <_PaletteItem>[
      if (isLocalMode)
        _PaletteItem(
          kind: _PaletteItemKind.action,
          title: '查看本机',
          icon: Icons.computer_outlined,
          onSelect: () => closeAnd(() => navCtx.go('/devices')),
        )
      else
        _PaletteItem(
          kind: _PaletteItemKind.action,
          title: '添加新设备',
          icon: Icons.add_link_rounded,
          onSelect: () => closeAnd(() {
            unawaited(showAddDevicePairingDialog(navCtx, ref));
          }),
        ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '查看历史会话',
        icon: Icons.history_rounded,
        onSelect: () => closeAnd(() {
          if (wide) {
            navCtx.go('/sessions/history');
          } else {
            navCtx.push('/history');
          }
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '查看订阅额度',
        icon: Icons.donut_large_outlined,
        onSelect: () => closeAnd(() {
          if (wide) {
            navCtx.go('/quotas');
          } else {
            navCtx.push('/mobile-quotas');
          }
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '查看调用记录',
        icon: Icons.receipt_long_outlined,
        onSelect: () => closeAnd(() {
          if (wide) {
            navCtx.go('/records');
          } else {
            navCtx.push('/mobile-records');
          }
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开 Agent代理',
        icon: Icons.cable_outlined,
        onSelect: () => closeAnd(() {
          navigateToAgents(navCtx, ref);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开项目覆写',
        icon: Icons.folder_outlined,
        onSelect: () => closeAnd(() {
          navigateToProjects(navCtx, ref);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开网关实时路由',
        icon: Icons.hub_outlined,
        onSelect: () => closeAnd(() {
          navigateToMcpGateway(navCtx, ref, tabIndex: kMcpTabRouting);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开 MCP管理',
        icon: Icons.extension_outlined,
        onSelect: () => closeAnd(() {
          navigateToMcpGateway(navCtx, ref, tabIndex: kMcpTabServices);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开网关设置',
        icon: Icons.tune_rounded,
        onSelect: () => closeAnd(() {
          navigateToMcpGatewaySettings(navCtx);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开 SKILL管理',
        icon: Icons.auto_awesome_outlined,
        onSelect: () => closeAnd(() {
          navigateToSkills(navCtx, ref, tabIndex: kSkillTabLibrary);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开 SKILL市场',
        icon: Icons.explore_outlined,
        onSelect: () => closeAnd(() {
          navigateToSkills(navCtx, ref, tabIndex: kSkillTabDiscover);
        }),
      ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开技能管理设置',
        icon: Icons.tune_rounded,
        onSelect: () => closeAnd(() {
          navigateToSkillSettings(navCtx);
        }),
      ),
      if (settings.islandSproutEnabled)
        _PaletteItem(
          kind: _PaletteItemKind.action,
          title: '打开轻芽温室',
          icon: Icons.yard_outlined,
          onSelect: () => closeAnd(() {
            if (wide) {
              navCtx.go('/sprout');
            } else {
              navCtx.push('/mobile-sprout');
            }
          }),
        ),
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: Theme.of(context).brightness == Brightness.dark
            ? '切换为浅色外观'
            : '切换为深色外观',
        icon: Icons.contrast_rounded,
        onSelect: () => closeAnd(() {
          final scope = QingyaThemeToggleScope.maybeOf(navCtx);
          if (scope != null) {
            scope.onToggle();
            return;
          }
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
      _PaletteItem(
        kind: _PaletteItemKind.action,
        title: '打开设置',
        icon: Icons.tune_rounded,
        onSelect: () => closeAnd(() {
          if (wide) {
            navCtx.go('/settings');
          } else {
            navCtx.push('/mobile-settings');
          }
        }),
      ),
      if (isDesktopMonitorSupported)
        _PaletteItem(
          kind: _PaletteItemKind.action,
          title: isLocalMode ? '重启本机服务' : '重启本机采集服务',
          icon: Icons.restart_alt_rounded,
          onSelect: () => closeAnd(() {
            unawaited(DesktopMonitorController.instance.restart());
          }),
        ),
    ];

    final matchedActions = allActions.where((a) {
      if (q.isEmpty) return true;
      return a.title.toLowerCase().contains(q);
    }).toList();

    if (q.isNotEmpty) {
      out.addAll(sessionItems);
      out.addAll(machineItems);
      out.addAll(matchedActions);
    } else {
      out.addAll(sessionItems.take(5));
      out.addAll(machineItems.take(3));
      out.addAll(matchedActions.take(4));
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final isLocalMode = widget.ref.read(activeConnectionProvider).isLocalMode;
    final items = _buildItems();
    final safeIdx =
        items.isEmpty ? 0 : _selectedIdx.clamp(0, items.length - 1);

    return Focus(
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
          if (items.isNotEmpty) items[safeIdx].onSelect();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Column(
        mainAxisSize: wide ? MainAxisSize.min : MainAxisSize.max,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(16, wide ? 14 : 6, 14, 12),
            child: Row(
              children: [
                Icon(Icons.search_rounded, size: 19, color: c.textTertiary),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    focusNode: _focusNode,
                    autofocus: true,
                    onChanged: _onQueryChanged,
                    style: TextStyle(fontSize: 15, color: c.textPrimary),
                    decoration: InputDecoration(
                      hintText: isLocalMode
                          ? '搜索会话、本机或快捷操作'
                          : '搜索会话、设备或快捷操作',
                      hintStyle: TextStyle(fontSize: 14, color: c.textTertiary),
                      filled: false,
                      isDense: true,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                    ),
                  ),
                ),
                if (_searching)
                  SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: c.primary,
                    ),
                  )
                else if (_ctrl.text.isNotEmpty)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      _ctrl.clear();
                      _onQueryChanged('');
                    },
                    icon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: c.textTertiary,
                    ),
                  )
                else if (wide)
                  const KbdChip(label: 'Esc'),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Flexible(
            child: items.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 40),
                    child: Text(
                      '没有找到匹配结果',
                      style: TextStyle(fontSize: 13, color: c.textTertiary),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: wide,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    itemCount: items.length,
                    itemBuilder: (_, idx) {
                      final item = items[idx];
                      final selected = wide && idx == safeIdx;
                      return Material(
                        color: selected ? c.surfaceSubtle : Colors.transparent,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          onTap: item.onSelect,
                          onHover: (hovering) {
                            if (hovering && _selectedIdx != idx) {
                              setState(() => _selectedIdx = idx);
                            }
                          },
                          child: Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: wide ? 10 : 12,
                            ),
                            child: Row(
                              children: [
                                if (item.agent != null)
                                  AgentIcon(agent: item.agent!, size: 16)
                                else if (item.online != null)
                                  Container(
                                    width: 8,
                                    height: 8,
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color:
                                          item.online! ? c.online : c.offline,
                                      shape: BoxShape.circle,
                                    ),
                                  )
                                else
                                  Icon(
                                    item.icon ?? Icons.bolt_rounded,
                                    size: 17,
                                    color: selected
                                        ? c.textPrimary
                                        : c.textSecondary,
                                  ),
                                const SizedBox(width: 12),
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
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w500,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                      if (item.subtitle != null &&
                                          item.subtitle!.isNotEmpty) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          item.subtitle!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                if (item.trailing != null &&
                                    item.trailing!.isNotEmpty) ...[
                                  const SizedBox(width: 10),
                                  Text(
                                    item.trailing!,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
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
          if (wide) ...[
            Divider(height: 1, color: c.divider),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  const KbdChip(label: '↑↓'),
                  const SizedBox(width: 5),
                  Text(
                    '选择',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                  const SizedBox(width: 14),
                  const KbdChip(label: 'Enter'),
                  const SizedBox(width: 5),
                  Text(
                    '打开',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
