import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/status_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/mcp_models.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../pages/session_detail_page.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import 'mcp_call_detail_sheet.dart';
import 'mcp_common_widgets.dart';

/// 网关客户端会话详情抽屉（宽屏右侧滑出 + 面包屑下钻监控会话 / 调用明细；手机底部弹层）。
Future<void> showMcpSessionDetailSheet(
  BuildContext context, {
  required String machineId,
  required String machineName,
  required MCPActiveSession session,
  String projectName = '',
  Color? projectColor,
}) {
  final displayTitle = session.clientName.isNotEmpty
      ? session.clientName
      : mcpClientDisplayName(session.clientKind);
  return showMcpDetailPanel<void>(
    context,
    title: displayTitle.isNotEmpty ? displayTitle : '网关会话详情',
    drawerWidth: 660,
    child: _McpSessionDetailBody(
      machineId: machineId,
      machineName: machineName,
      initialSession: session,
      projectName: projectName,
      projectColor: projectColor,
    ),
  );
}

class _McpSessionDetailBody extends ConsumerStatefulWidget {
  const _McpSessionDetailBody({
    required this.machineId,
    required this.machineName,
    required this.initialSession,
    required this.projectName,
    this.projectColor,
  });

  final String machineId;
  final String machineName;
  final MCPActiveSession initialSession;
  final String projectName;
  final Color? projectColor;

  @override
  ConsumerState<_McpSessionDetailBody> createState() =>
      _McpSessionDetailBodyState();
}

class _McpSessionDetailBodyState extends ConsumerState<_McpSessionDetailBody> {
  bool _syncing = false;

  Future<void> _syncSessionTools(MCPActiveSession sess) async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final res = await ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .flushPrefixCache(
            widget.machineId,
            sessionIds: [sess.sessionId],
          );
      if (!mounted) return;
      final ok = res != null && res.ok;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(ok ? '已同步最新工具列表到该连接' : '同步工具列表失败，请稍后重试'),
          ),
        );
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  void _openLinkedMonitorSession({
    required String agent,
    required String sessionId,
    required String title,
  }) {
    final stack = QingyaDrawerStack.maybeOf(context);
    if (stack != null || isWideLayout(context)) {
      unawaited(
        showQingyaDetailDrawer(
          context,
          title: title.isNotEmpty ? title : sessionId,
          child: SessionDetailPage(
            machineId: widget.machineId,
            agent: agent,
            sessionId: sessionId,
            embedded: true,
          ),
        ),
      );
      return;
    }
    Navigator.of(context).pop();
    context.push(
      '/sessions/${Uri.encodeComponent(widget.machineId)}/${Uri.encodeComponent(agent)}/${Uri.encodeComponent(sessionId)}',
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final gwState = ref.watch(mcpGatewayRepositoryProvider);
    final detail = gwState.detailFor(widget.machineId);

    // 若网关状态已有更新，使用最新会话快照；否则回退到打开时的初始快照
    MCPActiveSession sess = widget.initialSession;
    if (detail != null) {
      for (final item in detail.activeSessions) {
        if (item.sessionId == widget.initialSession.sessionId) {
          sess = item;
          break;
        }
      }
    }

    final linkageAsync = ref.watch(
      sessionMcpLinkageProvider(
        SessionMcpLinkageKey(
          machineId: widget.machineId,
          sessionId: sess.sessionId,
        ),
      ),
    );
    final linkage = linkageAsync.valueOrNull;

    // 合并按本连接 sessionId 查询到的调用记录 + 内存近期调用，避免混入其他连接记录
    final seenCallIds = <String>{};
    final sessionCalls = <MCPCallSummary>[
      for (final call in linkage?.calls.items ?? const <MCPCallSummary>[])
        if (call.sessionId == sess.sessionId && seenCallIds.add(call.callId))
          call,
      for (final call in gwState.callsPage?.items ?? const <MCPCallSummary>[])
        if (call.machineId == widget.machineId &&
            call.sessionId == sess.sessionId &&
            seenCallIds.add(call.callId))
          call,
    ]..sort(
        (a, b) => (b.occurredAt ?? DateTime(0))
            .compareTo(a.occurredAt ?? DateTime(0)),
      );

    // 解析关联监控会话：优先读连接上的 agentSessionId；兼容旧服务端时从本连接调用摘要回退读取
    String linkedAgentSessionId = sess.agentSessionId.trim();
    if (linkedAgentSessionId.isEmpty) {
      for (final call in sessionCalls) {
        if (call.agentSessionId.trim().isNotEmpty) {
          linkedAgentSessionId = call.agentSessionId.trim();
          break;
        }
      }
    }

    final statusSnap = ref.watch(statusRepositoryProvider);
    Session? liveMonitorSession;
    if (linkedAgentSessionId.isNotEmpty) {
      for (final s in statusSnap.sessions) {
        if (s.machineId == widget.machineId &&
            s.sessionId == linkedAgentSessionId) {
          liveMonitorSession = s;
          break;
        }
      }
    }

    final clientTitle = sess.clientName.isNotEmpty
        ? sess.clientName
        : mcpClientDisplayName(sess.clientKind);
    final agentSlug = mcpClientAgentSlug(
      sess.agentSlug.isNotEmpty ? sess.agentSlug : sess.clientKind,
      fallbackName: clientTitle,
    );

    final resolvedProjectName = widget.projectName.isNotEmpty
        ? widget.projectName
        : _resolveProjectName(
            gwState.config?.projects ?? const <MCPProject>[],
            sess.projectId,
          );
    final routeLabel = resolvedProjectName.isNotEmpty
        ? resolvedProjectName
        : (sess.autoMode ? '全局自动路由' : '全局路由');

    final isInFlight = sess.inFlightCalls > 0;
    final statusColor =
        isInFlight ? c.primary : (sess.pendingSync ? c.working : c.done);
    final statusLabel =
        isInFlight ? '调用中 (${sess.inFlightCalls})' : (sess.pendingSync ? '待同步' : '已连接');

    final resolvedAgentSlug = liveMonitorSession?.agent ??
        (sess.agentSlug.isNotEmpty ? sess.agentSlug : agentSlug);
    final resolvedMonitorTitle = liveMonitorSession?.title.isNotEmpty == true
        ? liveMonitorSession!.title
        : (sess.agentSessionName.isNotEmpty
            ? sess.agentSessionName
            : linkedAgentSessionId);
    final resolvedMonitorCwd = liveMonitorSession?.cwd.isNotEmpty == true
        ? liveMonitorSession!.cwd
        : sess.agentSessionCwd;
    final SessionState? resolvedMonitorState = liveMonitorSession != null
        ? liveMonitorSession.state
        : (sess.agentSessionState.isNotEmpty
            ? sessionStateFrom(sess.agentSessionState)
            : null);

    final inDrawer = QingyaDrawerStack.maybeOf(context) != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部标题栏
        Padding(
          padding: EdgeInsets.fromLTRB(20, inDrawer ? 16 : 10, 14, 14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AgentIcon(
                agent: agentSlug,
                size: 20,
                framed: true,
                frameSize: 36,
                borderRadius: 10,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            clientTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        McpTagPill(
                          label: statusLabel,
                          color: statusColor,
                          background: statusColor.withValues(
                            alpha: c.isDark ? 0.18 : 0.10,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      [
                        if (widget.machineName.isNotEmpty) widget.machineName,
                        routeLabel,
                        '${sess.toolCount} 个工具',
                        if (sess.configVersion > 0) '配置 v${sess.configVersion}',
                      ].join(' · '),
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
              ),
              if (sess.pendingSync) ...[
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: _syncing ? '同步中...' : '立即同步工具',
                  icon: Icons.sync_rounded,
                  compact: true,
                  onTap: _syncing ? null : () => unawaited(_syncSessionTools(sess)),
                ),
              ],
              if (!inDrawer) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),

        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            children: [
              // 1. 关联监控会话卡片（支持一键钻进完整 SessionDetailPage）
              DashboardCard(
                title: '关联监控会话',
                trailing: linkedAgentSessionId.isNotEmpty
                    ? McpTagPill(
                        label: sess.linkConfidence == kMCPLinkConfidenceExact
                            ? '精确匹配'
                            : '自动推断',
                        color: sess.linkConfidence == kMCPLinkConfidenceExact
                            ? c.done
                            : c.primary,
                        background:
                            (sess.linkConfidence == kMCPLinkConfidenceExact
                                    ? c.done
                                    : c.primary)
                                .withValues(alpha: c.isDark ? 0.16 : 0.10),
                      )
                    : null,
                child: linkedAgentSessionId.isEmpty
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '暂未关联到监控会话',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '当同客户端存在多个并发对话且无路径区分，或该连接尚未触发关联信号时，网关会保持留空以避免误关联。',
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.45,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      )
                    : InkWell(
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                        onTap: () => _openLinkedMonitorSession(
                          agent: resolvedAgentSlug,
                          sessionId: linkedAgentSessionId,
                          title: resolvedMonitorTitle,
                        ),
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: c.surfaceSubtle,
                            borderRadius: BorderRadius.circular(QingyaRadius.sm),
                            border: Border.all(
                              color: c.hairline.withValues(alpha: 0.65),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              AgentIcon(
                                agent: resolvedAgentSlug,
                                size: 18,
                                framed: true,
                                frameSize: 32,
                                borderRadius: 8,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            resolvedMonitorTitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            ),
                                          ),
                                        ),
                                        if (resolvedMonitorState != null) ...[
                                          const SizedBox(width: 8),
                                          McpTagPill(
                                            label: resolvedMonitorState.labelZh,
                                            color: c.stateColor(
                                              resolvedMonitorState,
                                            ),
                                            background: c.stateSoft(
                                              resolvedMonitorState,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    if (resolvedMonitorCwd.isNotEmpty) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        resolvedMonitorCwd,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: qingyaMonoStyle(
                                          size: 11,
                                          color: c.textTertiary,
                                          tabular: false,
                                        ),
                                      ),
                                    ],
                                    if (liveMonitorSession != null &&
                                        liveMonitorSession
                                            .message.trim().isNotEmpty) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        liveMonitorSession.message.trim(),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: c.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '查看详情',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: c.primary,
                                    ),
                                  ),
                                  const SizedBox(width: 2),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 16,
                                    color: c.primary,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
              ),
              const SizedBox(height: 14),

              // 2. 连接概览卡片
              DashboardCard(
                title: '连接概览',
                child: Column(
                  children: [
                    _MetaRow(
                      label: '连接编号',
                      value: sess.sessionId,
                      mono: true,
                      onCopy: () => copyMcpText(context, '连接编号', sess.sessionId),
                    ),
                    _MetaRow(
                      label: '路由范围',
                      value: routeLabel,
                    ),
                    if (sess.tokenName.isNotEmpty || sess.tokenSuffix.isNotEmpty)
                      _MetaRow(
                        label: '入口令牌',
                        value: [
                          if (sess.tokenName.isNotEmpty) sess.tokenName,
                          if (sess.tokenSuffix.isNotEmpty) sess.tokenSuffix,
                        ].join(' · '),
                        mono: sess.tokenName.isEmpty,
                      ),
                    _MetaRow(
                      label: '暴露工具',
                      value: '${sess.toolCount} 个',
                    ),
                    if (sess.connectedAt != null)
                      _MetaRow(
                        label: '建连时间',
                        value: formatRelativeTime(sess.connectedAt),
                      ),
                    if (sess.lastActiveAt != null)
                      _MetaRow(
                        label: '最近活跃',
                        value: formatRelativeTime(sess.lastActiveAt),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 3. 本连接近期调用记录
              DashboardCard(
                title: '本连接近期调用',
                subtitle: sessionCalls.isEmpty
                    ? '暂未记录到该连接发起的工具调用'
                    : '共展示最近 ${sessionCalls.length} 条（点击查看脱敏明细）',
                child: linkageAsync.isLoading && sessionCalls.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Center(
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: c.primary,
                            ),
                          ),
                        ),
                      )
                    : sessionCalls.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Text(
                              '当前连接处于已建连空闲状态，发起工具调用后会实时归集到这里。',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: c.textTertiary,
                              ),
                            ),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0;
                                  i < sessionCalls.length && i < 15;
                                  i++) ...[
                                if (i > 0)
                                  Divider(height: 1, color: c.divider),
                                InkWell(
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.xs),
                                  onTap: () => unawaited(
                                    showMcpCallDetailSheet(
                                      context,
                                      ref,
                                      summary: sessionCalls[i],
                                    ),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 9,
                                      horizontal: 4,
                                    ),
                                    child: Row(
                                      children: [
                                        McpCallStatusPill(
                                          status: sessionCalls[i].status,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            sessionCalls[i].toolName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: qingyaMonoStyle(
                                              size: 12,
                                              color: c.textPrimary,
                                              tabular: false,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          formatDurationMs(
                                            sessionCalls[i].durationMs,
                                          ),
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: c.textSecondary,
                                            fontFeatures: kTabularFigures,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          formatDateTimeCompact(
                                            sessionCalls[i].occurredAt,
                                          ),
                                          style: qingyaMonoStyle(
                                            size: 11,
                                            color: c.textTertiary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _resolveProjectName(List<MCPProject> projects, String projectId) {
    if (projectId.isEmpty) return projectId;
    for (final p in projects) {
      if (p.id == projectId) {
        return p.name.isNotEmpty ? p.name : p.id;
      }
    }
    return projectId;
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.label,
    required this.value,
    this.mono = false,
    this.onCopy,
  });

  final String label;
  final String value;
  final bool mono;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? qingyaMonoStyle(
                      size: 12,
                      color: c.textPrimary,
                      tabular: false,
                    )
                  : TextStyle(
                      fontSize: 12.5,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
            ),
          ),
          if (onCopy != null)
            IconButton(
              tooltip: '复制',
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
              onPressed: onCopy,
              icon: Icon(
                Icons.copy_rounded,
                size: 13.5,
                color: c.textTertiary,
              ),
            ),
        ],
      ),
    );
  }
}
