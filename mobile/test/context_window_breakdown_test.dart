import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/charts/context_window_breakdown_card.dart';

void main() {
  test('SessionUsageData parses context_breakdown fields', () {
    final data = SessionUsageData.fromJson({
      'machine_id': 'm1',
      'agent': 'antigravity',
      'session_id': 's1',
      'context_breakdown': {
        'agent': 'antigravity',
        'session_id': 's1',
        'model': 'gemini-4-neon',
        'context_used': 469900,
        'context_limit': 1048576,
        'request_budget': 512000,
        'source': 'exact',
        'updated_at': '2026-12-07T08:00:00Z',
        'tool_results': 273900,
        'assistant_replies': 130300,
        'subagent_notices': 24400,
        'system_tools': 10600,
        'user_rules': 8700,
        'system_prompt': 8300,
        'compaction_summary': 5900,
        'skills': 3300,
        'mcp_tools': 2900,
        'user_messages': 1700,
      },
    });

    final cb = data.contextBreakdown;
    expect(cb, isNotNull);
    expect(cb!.sourceLabel, '原生实报');
    expect(cb.displayLimit, 512000);
    expect(cb.totalBuckets, 470000);
    expect(cb.usedRatio, closeTo(469900 / 512000, 0.0001));
  });

  testWidgets('ContextWindowBreakdownCard renders non-zero buckets and hides zeros',
      (tester) async {
    const breakdown = SessionContextBreakdown(
      agent: 'claude',
      sessionId: 's2',
      model: 'claude-sonnet-4-6',
      contextUsed: 20000,
      contextLimit: 200000,
      source: 'estimated',
      toolResults: 12000,
      assistantReplies: 4000,
      userMessages: 1000,
      systemOverhead: 3000,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: QingyaTheme.dark(),
        home: const Scaffold(
          body: Padding(
            padding: EdgeInsets.all(16),
            child: ContextWindowBreakdownCard(breakdown: breakdown),
          ),
        ),
      ),
    );

    expect(find.text('上下文窗口'), findsOneWidget);
    expect(find.text('估算校准'), findsOneWidget);
    expect(find.text('工具结果'), findsOneWidget);
    expect(find.text('模型回复'), findsOneWidget);
    expect(find.text('用户消息'), findsOneWidget);
    expect(find.text('系统固定开销'), findsOneWidget);
    // 零值项自动隐藏
    expect(find.text('MCP 工具'), findsNothing);
    expect(find.text('压缩摘要'), findsNothing);
  });
}
