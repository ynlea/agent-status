import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/usage_events_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeEventsClient extends RestClient {
  _FakeEventsClient({
    required super.baseUrl,
    required super.apiKey,
    required this.onFetchEvents,
  });

  final Future<UsageEventsPage> Function(String baseUrl) onFetchEvents;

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
  }) =>
      onFetchEvents(baseUrl);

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

UsageEventItem _sampleEvent(String id, String machine) => UsageEventItem(
      dedupeKey: id,
      machineId: machine,
      machineName: machine,
      agent: 'claude',
      model: 'claude-sonnet-4-6',
      sessionId: 'sess-$id',
      occurredAt: DateTime(2026, 12, 7, 10, 0),
      inputTokens: 1000,
      outputTokens: 200,
      realUsage: 1200,
    );

void main() {
  testWidgets(
    'MainShell syncs branch 5 visibility so leaving 调用记录 stops background live refreshes',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(const {
        'demo_mode': true,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();

      late UsageEventsRepository recordsRepo;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            usageEventsRepositoryProvider.overrideWith((ref) {
              recordsRepo = UsageEventsRepository(
                ref,
                liveDebounce: const Duration(milliseconds: 20),
              );
              return recordsRepo;
            }),
          ],
          child: const QingyaApp(),
        ),
      );
      await tester.pumpAndSettle();

      // 初始在总览页，调用记录未激活
      final container = ProviderScope.containerOf(
        tester.element(find.byType(QingyaApp)),
      );
      // 切换到「调用记录」（分支 5）
      await tester.tap(find.text('调用记录'));
      await tester.pumpAndSettle();
      expect(
        container.read(usageEventsRepositoryProvider.notifier).isPageVisible,
        isTrue,
      );
      expect(recordsRepo.isPageVisible, isTrue);

      // 切离「调用记录」回到「设备」（分支 2）：可见状态立即降为 false
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();
      expect(recordsRepo.isPageVisible, isFalse);

      // 再次切回「调用记录」：可见状态恢复为 true
      await tester.tap(find.text('调用记录'));
      await tester.pumpAndSettle();
      expect(recordsRepo.isPageVisible, isTrue);
    },
  );

  test(
    'UsageEventsRepository clears cached events and reloads cleanly on server switch and demoMode toggle',
    () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://server-a.test',
        'api_key': 'key-a',
        'demo_mode': false,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();

      final fetchedUrls = <String>[];
      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          usageEventsRepositoryProvider.overrideWith(
            (ref) => UsageEventsRepository(
              ref,
              liveDebounce: const Duration(milliseconds: 20),
              clientFactory: (baseUrl, apiKey) => _FakeEventsClient(
                baseUrl: baseUrl,
                apiKey: apiKey,
                onFetchEvents: (url) async {
                  fetchedUrls.add(url);
                  final label = url.contains('server-a') ? 'machine-a' : 'machine-b';
                  return UsageEventsPage(
                    items: [_sampleEvent('ev-$label', label)],
                    total: 1,
                    nextCursor: 'cursor-$label',
                    hasMore: true,
                  );
                },
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final repo = container.read(usageEventsRepositoryProvider.notifier);
      repo.setPageVisible(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(fetchedUrls, ['https://server-a.test']);
      expect(
        container.read(usageEventsRepositoryProvider).items.first.machineId,
        'machine-a',
      );
      expect(
        container.read(usageEventsRepositoryProvider).nextCursor,
        'cursor-machine-a',
      );

      // 隐藏页面时收到实时事件不会立刻发请求
      repo.setPageVisible(false);
      repo.onUsageUpdated(machineId: 'machine-a');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fetchedUrls.length, 1);

      // 切换到 server-b：即使在隐藏态也会立即清空 server-a 的缓存列表与游标
      final curSettings = container.read(settingsProvider);
      await container.read(settingsProvider.notifier).save(
            curSettings.copyWith(baseUrl: 'https://server-b.test'),
          );
      final afterSwitchHidden = container.read(usageEventsRepositoryProvider);
      expect(afterSwitchHidden.items, isEmpty);
      expect(afterSwitchHidden.nextCursor, isEmpty);
      expect(afterSwitchHidden.initialized, isFalse);

      // 重新展示页面后加载 server-b 的数据
      repo.setPageVisible(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(fetchedUrls.last, 'https://server-b.test');
      expect(
        container.read(usageEventsRepositoryProvider).items.first.machineId,
        'machine-b',
      );

      // 页面可见时开启 demoMode：自动切换为演示数据，不残留 server-b 记录
      await container.read(settingsProvider.notifier).save(
            container.read(settingsProvider).copyWith(demoMode: true),
          );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final demoState = container.read(usageEventsRepositoryProvider);
      expect(demoState.initialized, isTrue);
      expect(demoState.items, isNotEmpty);
      expect(
        demoState.items.every((e) => e.machineId != 'machine-b'),
        isTrue,
      );
    },
  );
}
