import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/activity_timeline_card.dart';
import 'package:qingya/ui/widgets/common/recent_sessions_card.dart';

void main() {
  test('buildRecentSessionsList prioritizes live sessions, deduplicates, and preserves real titles',
      () {
    final now = DateTime(2026, 12, 7, 22, 50);
    final live = [
      Session(
        machineId: 'm1',
        machineName: 'ynlea',
        agent: 'antigravity',
        sessionId: 's1',
        displayName: 'agent-status',
        cwd: '/home/ynlea/projects/agent-status',
        state: SessionState.confirm,
        attentionReason: '等待确认发布标签',
        message: '合并手机通知栏并优化样式',
        updatedAt: now,
      ),
      Session(
        machineId: 'm1',
        machineName: 'ynlea',
        agent: 'claude',
        sessionId: 's2',
        displayName: 'agent-status',
        cwd: '/home/ynlea/projects/agent-status',
        state: SessionState.done,
        message: '',
        lastAssistantMessage: '已完成后台省电优化与单元测试。',
        updatedAt: now.subtract(const Duration(minutes: 2)),
      ),
    ];
    final hist = [
      SessionHistoryItem(
        machineId: 'm1',
        machineName: 'ynlea',
        agent: 'antigravity',
        sessionId: 's1',
        title: '合并手机通知栏并优化样式',
        cwd: '/home/ynlea/projects/agent-status',
        turnCount: 6,
        metrics: const UsageMetrics(
          realUsage: 120000,
          estimatedCostUsd: 0.45,
          priced: true,
        ),
        lastAt: now,
      ),
      SessionHistoryItem(
        machineId: 'm1',
        machineName: 'ynlea',
        agent: 'claude',
        sessionId: 's2',
        title: '后台监听省电优化',
        cwd: '/home/ynlea/projects/agent-status',
        turnCount: 3,
        metrics: const UsageMetrics(realUsage: 50000),
        lastAt: now.subtract(const Duration(minutes: 2)),
      ),
      SessionHistoryItem(
        machineId: 'm1',
        machineName: 'ynlea',
        agent: 'codex',
        sessionId: 's3',
        title: '排查夜间定时停服原因',
        cwd: '/home/ynlea/projects/agent-status',
        turnCount: 2,
        metrics: const UsageMetrics(realUsage: 18000),
        lastAt: now.subtract(const Duration(minutes: 20)),
      ),
    ];

    final list = buildRecentSessionsList(
      liveSessions: live,
      historyItems: hist,
      limit: 6,
    );
    expect(list.length, 3);
    expect(list[0].sessionId, 's1');
    expect(list[0].title, '合并手机通知栏并优化样式');
    expect(list[0].liveSnippet, '等待确认发布标签');
    expect(list[0].isConfirmSnippet, isTrue);
    expect(list[0].turnCount, 6);

    // s2 实时 message 为空时自动采用历史真实会话名，而不是目录名 agent-status
    expect(list[1].sessionId, 's2');
    expect(list[1].title, '后台监听省电优化');
    expect(list[1].liveSnippet, '已完成后台省电优化与单元测试。');

    expect(list[2].sessionId, 's3');
    expect(list[2].title, '排查夜间定时停服原因');
  });

  test('ActivityTimelineCard filters idle and empty state ping-pong noise', () {
    final now = DateTime(2026, 12, 7, 22, 50);
    final entries = [
      HistoryEntry(
        machineId: 'm1',
        agent: 'antigravity',
        sessionId: 's1',
        fromState: SessionState.done,
        toState: SessionState.idle,
        message: '合并手机通知栏',
        at: now,
      ),
      HistoryEntry(
        machineId: 'm1',
        agent: 'antigravity',
        sessionId: 's1',
        fromState: SessionState.working,
        toState: SessionState.done,
        message: '合并手机通知栏',
        detail: '已改为单条覆盖通知并重绘状态圆标',
        durationSec: 42,
        at: now.subtract(const Duration(minutes: 1)),
      ),
      HistoryEntry(
        machineId: 'm1',
        agent: 'antigravity',
        sessionId: 's1',
        fromState: SessionState.done,
        toState: SessionState.working,
        message: '合并手机通知栏',
        at: now.subtract(const Duration(minutes: 2)),
      ),
      HistoryEntry(
        machineId: 'm1',
        agent: 'antigravity',
        sessionId: 's1',
        fromState: SessionState.working,
        toState: SessionState.confirm,
        message: '合并手机通知栏',
        detail: '等待推送标签确认',
        durationSec: 18,
        at: now.subtract(const Duration(minutes: 3)),
      ),
    ];

    final meaningful = ActivityTimelineCard.selectMeaningfulEntries(entries);
    expect(meaningful.length, 2);
    expect(meaningful[0].toState, SessionState.done);
    expect(meaningful[0].detail, '已改为单条覆盖通知并重绘状态圆标');
    expect(meaningful[1].toState, SessionState.confirm);
    expect(meaningful[1].detail, '等待推送标签确认');
  });

  testWidgets(
      'RecentSessionsCard and single-session ActivityTimelineCard render cleanly on 360px phone',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = DateTime(2026, 12, 7, 22, 50);
    RecentSessionRowData? tapped;

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.light(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1.25),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              RecentSessionsCard(
                liveSessions: [
                  Session(
                    machineId: 'm1',
                    machineName: 'ynlea',
                    agent: 'antigravity',
                    sessionId: 's1',
                    displayName: 'agent-status',
                    cwd: '/home/ynlea/projects/agent-status',
                    state: SessionState.confirm,
                    attentionReason: '等待确认发布标签',
                    message: '合并手机通知栏并优化样式',
                    realUsage: 128000,
                    updatedAt: now,
                  ),
                ],
                historyItems: const [],
                onTapSession: (item) => tapped = item,
                onViewAll: () {},
              ),
              const SizedBox(height: 12),
              ActivityTimelineCard(
                title: '状态记录',
                subtitle: null,
                singleSession: true,
                sessionTitle: '合并手机通知栏并优化样式',
                entries: [
                  HistoryEntry(
                    machineId: 'm1',
                    machineName: 'ynlea',
                    agent: 'antigravity',
                    sessionId: 's1',
                    displayName: 'agent-status',
                    fromState: SessionState.working,
                    toState: SessionState.done,
                    message: '合并手机通知栏并优化样式',
                    detail: '已改为单条覆盖通知并重绘状态圆标',
                    durationSec: 42,
                    at: now,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    expect(find.text('最近活跃会话'), findsOneWidget);
    expect(find.text('合并手机通知栏并优化样式'), findsOneWidget);
    expect(find.text('等待确认发布标签'), findsOneWidget);
    expect(find.text('耗时 42s'), findsOneWidget);
    expect(find.text('已改为单条覆盖通知并重绘状态圆标'), findsOneWidget);

    await tester.tap(find.text('合并手机通知栏并优化样式'));
    await tester.pump();
    expect(tapped?.sessionId, 's1');
  });
}
