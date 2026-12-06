import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/models.dart';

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
}
