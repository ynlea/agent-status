import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/usage_events_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/ui/pages/request_records_page.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ResponseModelEventsClient extends RestClient {
  _ResponseModelEventsClient({
    required super.baseUrl,
    required super.apiKey,
    required this.items,
  });

  final List<UsageEventItem> items;

  @override
  Future<UsageEventsPage> fetchUsageEvents({
    DateTime? from,
    DateTime? to,
    String? machineId,
    String? agent,
    String? model,
    String? sessionId,
    String? query,
    int limit = 50,
    String? cursor,
  }) async {
    return UsageEventsPage(
      items: items,
      total: items.length,
      summary: UsageMetrics(
        inputTokens: 3000,
        outputTokens: 600,
        realUsage: 3600,
        eventCount: items.length,
        priced: true,
        estimatedCostUsd: 0.02,
      ),
    );
  }

  @override
  Future<UsageBreakdown> fetchUsageBreakdown({
    required DateTime from,
    required DateTime to,
    String groupBy = 'model',
    String? machineId,
    String? agent,
    String? model,
  }) async {
    return UsageBreakdown(
      from: from,
      to: to,
      groupBy: groupBy,
      groups: const [],
    );
  }
}

void main() {
  test('UsageEventItem.fromJson parses response_model and distinct helper', () {
    final diff = UsageEventItem.fromJson(const {
      'dedupe_key': 'ag:1',
      'machine_id': 'm1',
      'agent': 'antigravity',
      'model': 'gemini-4-neon-high',
      'response_model': 'neon-s',
      'input_tokens': 1000,
      'output_tokens': 200,
    });
    expect(diff.responseModel, 'neon-s');
    expect(diff.hasResponseModel, isTrue);
    expect(diff.hasDistinctResponseModel, isTrue);

    final same = UsageEventItem.fromJson(const {
      'dedupe_key': 'cl:1',
      'machine_id': 'm1',
      'agent': 'claude',
      'model': 'claude-sonnet-5',
      'response_model': 'claude-sonnet-5',
    });
    expect(same.hasResponseModel, isTrue);
    expect(same.hasDistinctResponseModel, isFalse);

    final empty = UsageEventItem.fromJson(const {
      'dedupe_key': 'cx:1',
      'machine_id': 'm1',
      'agent': 'codex',
      'model': 'gpt-5.4',
    });
    expect(empty.hasResponseModel, isFalse);
    expect(empty.hasDistinctResponseModel, isFalse);
    expect(empty.hasThinkingLevel, isFalse);

    final withThinking = UsageEventItem.fromJson(const {
      'dedupe_key': 'pi:1',
      'machine_id': 'm1',
      'agent': 'pi',
      'model': 'gpt-5.4',
      'thinking_level': 'xhigh',
    });
    expect(withThinking.thinkingLevel, 'xhigh');
    expect(withThinking.hasThinkingLevel, isTrue);
  });

  testWidgets(
    'RequestRecordsPage annotates upstream response_model in desktop model column',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {
        'base_url': 'https://test.local',
        'api_key': 'k',
        'demo_mode': false,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();

      final items = [
        UsageEventItem(
          dedupeKey: 'ag:1',
          machineId: 'm1',
          machineName: '主力机',
          agent: 'antigravity',
          model: 'gemini-4-neon-high',
          responseModel: 'neon-s',
          thinkingLevel: 'high',
          sessionId: 's1',
          sessionTitle: '灰测验证',
          occurredAt: DateTime(2026, 12, 8, 13, 30),
          inputTokens: 2000,
          outputTokens: 400,
          realUsage: 2400,
        ),
        UsageEventItem(
          dedupeKey: 'cx:1',
          machineId: 'm1',
          machineName: '主力机',
          agent: 'codex',
          model: 'gpt-5.4',
          sessionId: 's2',
          sessionTitle: '无返回模型',
          occurredAt: DateTime(2026, 12, 8, 13, 20),
          inputTokens: 1000,
          outputTokens: 200,
          realUsage: 1200,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            usageEventsRepositoryProvider.overrideWith(
              (ref) => UsageEventsRepository(
                ref,
                clientFactory: (baseUrl, apiKey) => _ResponseModelEventsClient(
                  baseUrl: baseUrl,
                  apiKey: apiKey,
                  items: items,
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: QingyaTheme.light(),
            home: const Scaffold(body: RequestRecordsPage()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('gemini-4-neon-high'), findsOneWidget);
      expect(find.text('neon-s'), findsOneWidget);
      expect(find.text('上游'), findsOneWidget);
      expect(find.text('思考等级'), findsOneWidget);
      expect(find.text('high'), findsOneWidget);
      expect(find.text('-'), findsOneWidget);
      expect(find.text('gpt-5.4'), findsOneWidget);

      // 调用记录列表默认不展示会话列与会话标题，仅在打开的详情中展示
      expect(find.text('会话'), findsNothing);
      expect(find.text('灰测验证'), findsNothing);
      expect(find.text('无返回模型'), findsNothing);

      await tester.tap(find.text('gemini-4-neon-high'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('调用详情'), findsOneWidget);
      expect(find.text('灰测验证'), findsOneWidget);
      expect(find.text('查看所属会话'), findsOneWidget);
    },
  );
}
