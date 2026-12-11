import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/quota_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('QuotaListData parses quotas and diagnostics cleanly', () {
    final data = QuotaListData.fromJson({
      'quotas': [
        {
          'machine_id': 'm1',
          'machine_name': 'LinuxDev',
          'machine_online': true,
          'agent': 'antigravity',
          'account_key': 'al***@gmail.com',
          'account_label': 'al***@gmail.com',
          'plan_tier': 'Pro',
          'source': 'cli',
          'status': 'ok',
          'captured_at': '2026-12-06T14:00:00Z',
          'buckets': [
            {
              'id': 'gemini-5h',
              'group': 'Gemini Models',
              'label': '5h Limit',
              'window': '5h',
              'window_minutes': 300,
              'remaining_pct': 85.0,
              'used_pct': 15.0,
              'resets_at': '2026-12-06T17:00:00Z',
            },
            {
              'id': '3p-5h',
              'group': 'Claude and GPT models',
              'label': '5h Limit',
              'window': '5h',
              'window_minutes': 300,
              'remaining_pct': 100.0,
              'used_pct': 0.0,
              'idle': true,
            },
          ],
        },
      ],
      'diagnostics': {
        'm1': [
          {
            'agent': 'antigravity',
            'installed': true,
            'logged_in': true,
            'status': 'ok',
          },
          {
            'agent': 'claude',
            'installed': true,
            'logged_in': false,
            'status': 'not_logged_in',
            'message': '未检测到登录凭证',
          },
        ],
      },
    });

    expect(data.quotas.length, 1);
    final q = data.quotas.first;
    expect(q.activeBuckets.length, 1);
    expect(q.idleBuckets.length, 1);
    expect(q.lowestRemainingPct, 85.0);
    expect(data.diagnostics['m1']?.length, 2);
  });

  test('mergeQuotasForDisplay deduplicates same account across machines', () {
    final t1 = DateTime.utc(2026, 12, 6, 13, 0);
    final t2 = DateTime.utc(2026, 12, 6, 14, 0);
    final merged = mergeQuotasForDisplay([
      AgentQuotaSnapshot(
        machineId: 'm1',
        machineName: 'MacBook',
        machineOnline: true,
        agent: 'antigravity',
        accountKey: 'al***@gmail.com',
        status: 'ok',
        capturedAt: t1,
      ),
      AgentQuotaSnapshot(
        machineId: 'm2',
        machineName: 'LinuxBox',
        machineOnline: true,
        agent: 'antigravity',
        accountKey: 'al***@gmail.com',
        status: 'ok',
        capturedAt: t2,
      ),
      AgentQuotaSnapshot(
        machineId: 'm1',
        machineName: 'MacBook',
        machineOnline: true,
        agent: 'claude',
        accountKey: 'default',
        status: 'ok',
        capturedAt: t1,
      ),
      AgentQuotaSnapshot(
        machineId: 'm2',
        machineName: 'LinuxBox',
        machineOnline: true,
        agent: 'claude',
        accountKey: 'default',
        status: 'ok',
        capturedAt: t2,
      ),
    ]);

    // 同一账号的 antigravity 合并为 1 条；无账号标识 (default) 的 claude 保留按设备独立展示。
    expect(merged.length, 3);
    final agy = merged.firstWhere((m) => m.primary.agent == 'antigravity');
    expect(agy.primary.machineId, 'm2');
    expect(agy.machineNames, containsAll(['LinuxBox', 'MacBook']));
  });

  test('MergedAgentQuota falls back label/tier across sources and deduplicates low alerts', () {
    final t1 = DateTime.utc(2026, 12, 11, 12, 0);
    final t2 = DateTime.utc(2026, 12, 11, 13, 0);
    final state = QuotaState(
      quotas: [
        AgentQuotaSnapshot(
          machineId: 'm1',
          machineName: '笔记本#公司',
          machineOnline: true,
          agent: 'copilot',
          accountKey: 'user:ynlea',
          accountLabel: 'ynlea',
          planTier: 'individual',
          status: 'ok',
          capturedAt: t1,
          buckets: const [
            QuotaBucket(
              id: 'copilot-premium',
              label: 'Premium',
              window: 'monthly',
              remainingPct: 0,
            ),
          ],
        ),
        AgentQuotaSnapshot(
          machineId: 'm2',
          machineName: '笔记本#家',
          machineOnline: true,
          agent: 'copilot',
          accountKey: 'user:ynlea',
          accountLabel: '',
          planTier: '',
          status: 'ok',
          capturedAt: t2,
          buckets: const [
            QuotaBucket(
              id: 'copilot-premium',
              label: 'Premium',
              window: 'monthly',
              remainingPct: 0,
            ),
          ],
        ),
      ],
    );

    final merged = mergeQuotasForDisplay(state.quotas);
    expect(merged.length, 1);
    expect(merged.first.accountLabel, 'ynlea');
    expect(merged.first.planTier, 'individual');
    expect(merged.first.machineNames, containsAll(['笔记本#家', '笔记本#公司']));
    // 同一账号在两台设备都为 0%，预警去重后只计 1 条。
    expect(state.lowOrExpired().length, 1);
    // 隐藏 copilot 后，对应低额度预警不再计数。
    expect(state.lowOrExpired(hiddenAgents: const ['copilot']).length, 0);
  });

  test('SettingsStore persists and clears quotaHiddenAgents cleanly', () async {
    SharedPreferences.setMockInitialValues(const {});
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore(
      prefs,
      applyDesktopMonitor: (_) async {},
      applyMobileMonitor: (_) async {},
    );

    expect(store.state.quotaHiddenAgents, isEmpty);
    await store.setQuotaAgentHidden('Copilot', true);
    expect(store.state.quotaHiddenAgents, ['copilot']);
    expect(store.state.isQuotaAgentHidden('copilot'), isTrue);

    final reloaded = SettingsStore(
      prefs,
      applyDesktopMonitor: (_) async {},
      applyMobileMonitor: (_) async {},
    );
    expect(reloaded.state.quotaHiddenAgents, ['copilot']);

    await reloaded.clearQuotaHiddenAgents();
    expect(reloaded.state.quotaHiddenAgents, isEmpty);
    expect(prefs.getStringList('quota_hidden_agents'), isEmpty);
  });

  test('QuotaWindowBucketUsage parses window metrics and cost cleanly', () {
    final u = QuotaWindowBucketUsage.fromJson({
      'bucket_id': 'gemini-weekly',
      'window_start': '2026-12-06T01:14:50Z',
      'window_end': '2026-12-11T05:30:00Z',
      'supported': true,
      'real_usage': 42300000,
      'input_tokens': 38000000,
      'output_tokens': 4300000,
      'estimated_cost_usd': 18.6,
      'priced': true,
      'event_count': 128,
      'account_matched': true,
    });
    expect(u.bucketId, 'gemini-weekly');
    expect(u.supported, isTrue);
    expect(u.realUsage, 42300000);
    expect(u.estimatedCostUsd, 18.6);
    expect(u.priced, isTrue);
    expect(u.eventCount, 128);
    expect(u.accountMatched, isTrue);
    expect(u.windowStart, isNotNull);
  });
}
