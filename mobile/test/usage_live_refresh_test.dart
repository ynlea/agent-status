import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/live_refresh_coordinator.dart';
import 'package:qingya/data/repo/quota_repository.dart';
import 'package:qingya/data/repo/release_provider.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/usage_cache.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeUsageRestClient extends RestClient {
  _FakeUsageRestClient() : super(baseUrl: 'https://example.test', apiKey: 'k');

  int realUsage = 120000000;
  int summaryCalls = 0;
  int breakdownCalls = 0;
  bool throwOnSummary = false;

  UsageMetrics _metrics() => UsageMetrics(
        inputTokens: (realUsage * 0.05).round(),
        outputTokens: (realUsage * 0.01).round(),
        cacheHitTokens: (realUsage * 0.94).round(),
        realUsage: realUsage,
        cacheHitRate: 0.94,
        estimatedCostUsd: realUsage / 1e6 * 0.3,
        eventCount: 100,
        priced: true,
      );

  @override
  Future<UsageSummary> fetchUsageSummary({
    required DateTime from,
    required DateTime to,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    summaryCalls++;
    if (throwOnSummary) {
      throw Exception('transient network error');
    }
    return UsageSummary(from: from, to: to, metrics: _metrics());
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
    breakdownCalls++;
    final key = switch (groupBy) {
      'agent' => 'claude',
      'machine' => 'm1',
      'project' => 'Dev\x1f/work/app',
      'day' => '2026-12-07',
      'hour' => '2026-12-07T10',
      'hour_agent' => '2026-12-07T10|claude',
      _ => 'claude-sonnet-4-6',
    };
    return UsageBreakdown(
      from: from,
      to: to,
      groupBy: groupBy,
      groups: [UsageBreakdownGroup(key: key, metrics: _metrics())],
    );
  }

  @override
  Future<SessionHistoryPage> fetchSessionHistory({
    String? query,
    String? machineId,
    String? agent,
    DateTime? from,
    DateTime? to,
    String sort = 'last_at',
    bool rollupSubagents = true,
    int limit = 30,
    int offset = 0,
  }) async {
    return const SessionHistoryPage();
  }
}

class _FixedQuotaRepository extends QuotaRepository {
  _FixedQuotaRepository(super.ref, QuotaState initial) {
    state = initial;
  }

  @override
  Future<void> refresh({bool silent = false}) async {}
}

class _FixedStatusRepository extends StatusRepository {
  _FixedStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<void> softRefresh() async {}
}

void main() {
  test('UsageDiskCache expires stale entries and isolates today by local day',
      () async {
    SharedPreferences.setMockInitialValues(const {});
    final prefs = await SharedPreferences.getInstance();
    final cache = UsageDiskCache(prefs);

    const q = UsageQueryState(preset: UsageRangePreset.today);
    expect(
      q.cacheRangeKeyAt(DateTime(2026, 12, 6, 23, 59)),
      'today:2026-12-06',
    );
    expect(
      q.cacheRangeKeyAt(DateTime(2026, 12, 7, 0, 1)),
      'today:2026-12-07',
    );

    const sampleSummary = UsageSummary(
      from: null,
      to: null,
      metrics: UsageMetrics(realUsage: 120000000, eventCount: 10),
    );
    const sampleBd = UsageBreakdown(
      from: null,
      to: null,
      groupBy: 'model',
      groups: [],
    );

    final expiredKey = cache.key(
      baseUrl: 'https://example.test',
      from: 'today:2026-12-07',
      to: '',
      groupBy: 'model|hour',
    );
    await cache.write(
      expiredKey,
      CachedUsage(
        savedAt: DateTime.now().subtract(const Duration(minutes: 15)),
        summary: sampleSummary,
        breakdown: sampleBd,
        trend: sampleBd,
      ),
    );
    expect(cache.read(expiredKey), isNull);

    final freshKey = cache.key(
      baseUrl: 'https://example.test',
      from: 'today:2026-12-07',
      to: '',
      groupBy: 'agent|hour',
    );
    await cache.write(
      freshKey,
      CachedUsage(
        savedAt: DateTime.now().subtract(const Duration(minutes: 2)),
        summary: sampleSummary,
        breakdown: sampleBd,
        trend: sampleBd,
      ),
    );
    expect(cache.read(freshKey)?.summary.metrics.realUsage, 120000000);
  });

  test(
      'Switching movers groupBy never regresses in-memory 190M back to stale 120M cache',
      () async {
    SharedPreferences.setMockInitialValues({
      'base_url': 'https://example.test',
      'api_key': 'secret',
      'demo_mode': false,
    });
    final prefs = await SharedPreferences.getInstance();
    final cache = UsageDiskCache(prefs);
    final now = DateTime.now();
    const todayQ = UsageQueryState(preset: UsageRangePreset.today);
    final staleBd = UsageBreakdown(
      from: DateTime(now.year, now.month, now.day),
      to: now,
      groupBy: 'agent',
      groups: const [
        UsageBreakdownGroup(
          key: 'claude',
          metrics: UsageMetrics(realUsage: 120000000, eventCount: 40),
        ),
      ],
    );
    // 模拟早些时候查看 agent 维度时留下的 120M 磁盘缓存。
    await cache.write(
      cache.key(
        baseUrl: 'https://example.test',
        from: todayQ.cacheRangeKeyAt(now),
        to: '',
        groupBy: 'agent|hour',
      ),
      CachedUsage(
        savedAt: now.subtract(const Duration(minutes: 2)),
        summary: UsageSummary(
          from: DateTime(now.year, now.month, now.day),
          to: now,
          metrics: const UsageMetrics(realUsage: 120000000, eventCount: 40),
        ),
        breakdown: staleBd,
        modelBreakdown: staleBd,
        agentBreakdown: staleBd,
        projectBreakdown: staleBd,
        machineBreakdown: staleBd,
        trend: staleBd,
        rhythmHourly: staleBd,
      ),
    );

    final fakeClient = _FakeUsageRestClient()..realUsage = 190000000;
    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _FixedStatusRepository(ref, const StatusSnapshot()),
        ),
        usageRepositoryProvider.overrideWith(
          (ref) => UsageRepository(
            ref,
            clientFactory: (_, __) => fakeClient,
            liveDebounce: const Duration(milliseconds: 20),
            fallbackPollInterval: const Duration(minutes: 10),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final repo = container.read(usageRepositoryProvider.notifier);
    await repo.refresh(forceNetwork: true);
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      190000000,
    );

    // 切换底部周期异动维度（时间/设备/渠道筛选均未变），不应把总用量回退到旧缓存 120M。
    await repo.setQuery(
      container.read(usageRepositoryProvider).query.copyWith(groupBy: 'agent'),
    );
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      190000000,
    );
  });

  test(
      'UsageRepository marks pending updates without auto-fetching, supports opt-in timed refresh, and resets on leave',
      () async {
    SharedPreferences.setMockInitialValues({
      'base_url': 'https://example.test',
      'api_key': 'secret',
      'demo_mode': false,
    });
    final prefs = await SharedPreferences.getInstance();
    final fakeClient = _FakeUsageRestClient()..realUsage = 120000000;

    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _FixedStatusRepository(ref, const StatusSnapshot()),
        ),
        usageRepositoryProvider.overrideWith(
          (ref) => UsageRepository(
            ref,
            clientFactory: (_, __) => fakeClient,
            liveDebounce: const Duration(milliseconds: 20),
            fallbackPollInterval: const Duration(minutes: 10),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final repo = container.read(usageRepositoryProvider.notifier);
    await repo.refresh(forceNetwork: true);
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      120000000,
    );

    // 页面可见时收到 usage_updated：默认不自动重拉接口，仅亮起待刷新提示点。
    repo.setPageVisible(true);
    final callsAfterVisible = fakeClient.summaryCalls;
    fakeClient.realUsage = 190000000;
    repo.onUsageUpdated(machineId: 'm1', agents: const ['claude'], accepted: 2);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(fakeClient.summaryCalls, callsAfterVisible);
    expect(container.read(usageHasPendingUpdatesProvider), isTrue);

    // 手动开启定时自动刷新后，按周期拉取最新数据并消除待刷新提示点。
    repo.setAutoRefresh(
      PageAutoRefreshInterval.sec30,
      intervalOverrideForTest: const Duration(milliseconds: 35),
    );
    expect(
      container.read(usageAutoRefreshProvider),
      PageAutoRefreshInterval.sec30,
    );
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      190000000,
    );
    expect(container.read(usageHasPendingUpdatesProvider), isFalse);

    // 离开页面时自动刷新立即失效并重置为关闭，隐藏期间不发请求；切回页面按需补刷一次。
    repo.setPageVisible(false);
    expect(
      container.read(usageAutoRefreshProvider),
      PageAutoRefreshInterval.off,
    );
    final callsBeforeHiddenUpdate = fakeClient.summaryCalls;
    fakeClient.realUsage = 250000000;
    repo.onUsageUpdated(machineId: 'm1', agents: const ['claude'], accepted: 3);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(fakeClient.summaryCalls, callsBeforeHiddenUpdate);

    repo.setPageVisible(true);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      container.read(usageRepositoryProvider).summary?.metrics.realUsage,
      250000000,
    );
  });

  test(
      'TodayOverviewRepository marks pending updates without auto-fetching, supports opt-in timed refresh, and preserves data on error',
      () async {
    SharedPreferences.setMockInitialValues({
      'base_url': 'https://example.test',
      'api_key': 'secret',
      'demo_mode': false,
    });
    final prefs = await SharedPreferences.getInstance();
    final fakeClient = _FakeUsageRestClient()..realUsage = 120000000;

    final container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        statusRepositoryProvider.overrideWith(
          (ref) => _FixedStatusRepository(ref, const StatusSnapshot()),
        ),
        todayOverviewUsageProvider.overrideWith(
          (ref) => TodayOverviewRepository(
            ref,
            clientFactory: (_, __) => fakeClient,
            liveDebounce: const Duration(milliseconds: 20),
            fallbackPollInterval: const Duration(minutes: 10),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final repo = container.read(todayOverviewUsageProvider.notifier);
    await repo.refresh();
    expect(
      container
          .read(todayOverviewUsageProvider)
          .valueOrNull
          ?.summary
          .metrics
          .realUsage,
      120000000,
    );

    // 可见时收到 usage_updated 只亮提示点，不自动拉接口。
    repo.setPageVisible(true);
    final callsBeforeSignal = fakeClient.summaryCalls;
    fakeClient.realUsage = 190000000;
    repo.onUsageUpdated();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(fakeClient.summaryCalls, callsBeforeSignal);
    expect(container.read(overviewHasPendingUpdatesProvider), isTrue);

    // 开启定时自动刷新后定时拉取并清掉提示点；离开页面立即关闭失效。
    repo.setAutoRefresh(
      PageAutoRefreshInterval.min1,
      intervalOverrideForTest: const Duration(milliseconds: 35),
    );
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(
      container
          .read(todayOverviewUsageProvider)
          .valueOrNull
          ?.summary
          .metrics
          .realUsage,
      190000000,
    );
    expect(container.read(overviewHasPendingUpdatesProvider), isFalse);

    repo.setPageVisible(false);
    expect(
      container.read(overviewAutoRefreshProvider),
      PageAutoRefreshInterval.off,
    );

    // 静默刷新遇到瞬时网络错误时应保留 190M，不冲成空。
    fakeClient.throwOnSummary = true;
    await repo.refresh(silent: true);
    expect(
      container
          .read(todayOverviewUsageProvider)
          .valueOrNull
          ?.summary
          .metrics
          .realUsage,
      190000000,
    );
  });

  testWidgets('HomePage does not display low-quota alert banner',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();
    final lowQuota = AgentQuotaSnapshot(
      machineId: 'm1',
      machineName: 'DevBox',
      machineOnline: true,
      agent: 'copilot',
      accountKey: 'acct',
      status: 'ok',
      capturedAt: DateTime.now(),
      buckets: const [
        QuotaBucket(
          id: 'monthly',
          label: 'Monthly',
          window: 'monthly',
          remainingPct: 0.0,
          usedPct: 100.0,
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          quotaRepositoryProvider.overrideWith(
            (ref) => _FixedQuotaRepository(
              ref,
              QuotaState(quotas: [lowQuota], initialized: true),
            ),
          ),
          latestReleaseProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(
          theme: QingyaTheme.dark(),
          home: const HomePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('剩余额度偏低'), findsNothing);
    expect(find.text('今日用量'), findsOneWidget);
  });
}
