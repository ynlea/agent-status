import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/repo/release_provider.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/domain/agent_meta.dart';
import 'package:qingya/domain/formatters.dart';
import 'package:qingya/domain/models.dart';

void main() {
  test('agentDisplayName maps all supported agents and falls back safely', () {
    expect(agentDisplayName('claude'), 'Claude');
    expect(agentDisplayName('codex'), 'Codex');
    expect(agentDisplayName('opencode'), 'OpenCode');
    expect(agentDisplayName('gemini'), 'Gemini CLI');
    expect(agentDisplayName('dsh'), 'DeepSeek');
    expect(agentDisplayName('antigravity'), 'Antigravity');
    expect(agentDisplayName('copilot'), 'Copilot CLI');
    expect(agentDisplayName('omp'), 'Oh My Pi');
    expect(agentDisplayName('omo'), 'OmO');
    expect(agentDisplayName('kimi'), 'Kimi');
    expect(agentDisplayName('qwen'), 'Qwen');
    expect(agentDisplayName('openclaw'), 'OpenClaw');
    expect(agentDisplayName('hermes'), 'Hermes');
    expect(agentDisplayName('cline'), 'Cline');
    expect(agentDisplayName('roo'), 'Roo Code');
    expect(agentDisplayName('kilo'), 'Kilo');
    expect(agentDisplayName('amp'), 'Amp');
    expect(agentDisplayName('droid'), 'Droid');
    expect(agentDisplayName('goose'), 'Goose');
    expect(agentDisplayName('zed'), 'Zed');
    expect(agentDisplayName('kiro'), 'Kiro');
    expect(agentDisplayName('grok'), 'Grok');
    expect(agentDisplayName('zcode'), 'ZCode');
    expect(agentDisplayName('codebuddy'), 'CodeBuddy');
    expect(agentDisplayName('workbuddy'), 'WorkBuddy');
    expect(agentDisplayName('newtool'), 'Newtool');
    expect(agentDisplayName(''), '未知渠道');
  });

  test('formatDurationSeconds formats compact session durations', () {
    expect(formatDurationSeconds(0), '—');
    expect(formatDurationSeconds(45), '45s');
    expect(formatDurationSeconds(120), '2m');
    expect(formatDurationSeconds(125), '2m 5s');
    expect(formatDurationSeconds(3660), '1h 1m');
  });

  test('UsageBreakdownGroup parses session_meta cleanly', () {
    final g = UsageBreakdownGroup.fromJson({
      'key': 'host\x1fopencode\x1fs1\x1fFix bug',
      'input_tokens': 100,
      'output_tokens': 50,
      'real_usage': 150,
      'event_count': 2,
      'priced': true,
      'session_meta': {
        'machine_id': 'm1',
        'machine_name': 'host',
        'agent': 'opencode',
        'session_id': 's1',
        'title': 'Fix bug',
        'cwd': '/work/app',
        'duration_sec': 95,
        'turn_count': 3,
        'subagent_count': 2,
      },
    });
    expect(g.sessionMeta, isNotNull);
    expect(g.sessionMeta!.title, 'Fix bug');
    expect(g.sessionMeta!.durationSec, 95);
    expect(g.sessionMeta!.turnCount, 3);
    expect(g.sessionMeta!.subagentCount, 2);
    expect(g.sessionMeta!.toJson()['subagent_count'], 2);
  });

  test('buildUsageAgentOptions keeps reported order, defaults, and selected value', () {
    expect(
      buildUsageAgentOptions(const [], null),
      ['claude', 'codex', 'pi'],
    );
    expect(
      buildUsageAgentOptions(const ['opencode', 'dsh', 'opencode'], null),
      ['opencode', 'dsh'],
    );
    expect(
      buildUsageAgentOptions(const ['opencode', 'claude'], 'hermes'),
      ['opencode', 'claude', 'hermes'],
    );
  });

  test('knownUsageAgentSlugs exposes all 26 supported agents', () {
    expect(knownUsageAgentSlugs.length, 26);
    expect(knownUsageAgentSlugs, contains('antigravity'));
    expect(knownUsageAgentSlugs, contains('workbuddy'));
  });

  test('SessionHistoryPage and SessionUsageData parse v2 fields cleanly', () {
    final page = SessionHistoryPage.fromJson({
      'total': 42,
      'limit': 30,
      'offset': 0,
      'has_more': true,
      'items': [
        {
          'machine_id': 'm1',
          'machine_name': 'dev-box',
          'agent': 'opencode',
          'session_id': 'root-1',
          'title': '优化历史会话',
          'cwd': '/work/agent-status',
          'first_at': '2026-12-01T10:00:00Z',
          'last_at': '2026-12-01T10:15:00Z',
          'duration_sec': 900,
          'turn_count': 4,
          'subagent_count': 2,
          'models': ['claude-sonnet-4-5', 'claude-opus-4-5'],
          'input_tokens': 3000,
          'output_tokens': 1000,
          'real_usage': 4000,
          'estimated_cost_usd': 0.55,
          'priced': true,
        },
      ],
    });
    expect(page.total, 42);
    expect(page.hasMore, isTrue);
    expect(page.items.length, 1);
    expect(page.items.first.subagentCount, 2);
    expect(page.items.first.models, ['claude-sonnet-4-5', 'claude-opus-4-5']);

    final detail = SessionUsageData.fromJson({
      'machine_id': 'm1',
      'agent': 'opencode',
      'session_id': 'root-1',
      'bucket_minutes': 5,
      'meta': {
        'machine_id': 'm1',
        'machine_name': 'dev-box',
        'agent': 'opencode',
        'session_id': 'root-1',
        'title': '优化历史会话',
        'subagent_count': 1,
        'models': ['claude-sonnet-4-5'],
      },
      'summary': {'input_tokens': 100, 'output_tokens': 50, 'real_usage': 150},
      'models': const [],
      'subagents': [
        {
          'session_id': 'sub-1',
          'title': '子任务',
          'input_tokens': 50,
          'output_tokens': 25,
          'real_usage': 75,
        },
      ],
      'series': const [],
    });
    expect(detail.meta?.title, '优化历史会话');
    expect(detail.subagents.length, 1);
    expect(detail.subagents.first.sessionId, 'sub-1');
  });

  test('Phase B pairing, release, and command result models parse cleanly', () {
    final cmd = MachineCommand.fromJson({
      'id': 'cmd-1',
      'machine_id': 'm1',
      'app': 'monitor',
      'type': 'get_usage_config',
      'status': 'succeeded',
      'result_json': '{"version":"v0.2.0","os":"windows","usage_wsl_mode":"both","usage_disabled_agents":["pi"]}',
    });
    expect(cmd.isSuccess, isTrue);
    expect(cmd.resultMap, isNotNull);
    final cfg = MonitorUsageConfig.fromJson(cmd.resultMap!);
    expect(cfg.os, 'windows');
    expect(cfg.usageWslMode, 'both');
    expect(cfg.usageDisabledAgents, ['pi']);

    final pairing = PairingTokenInfo.fromJson({
      'token': 'pt_abc123',
      'ttl_seconds': 600,
      'server_url': 'https://status.example.com',
      'linux_cmd': 'curl ...',
      'windows_cmd': 'irm ...',
    });
    expect(pairing.token, 'pt_abc123');
    expect(pairing.linuxCmd, 'curl ...');

    final rel = ReleaseInfo.fromJson({
      'version': '0.2.0',
      'tag': 'v0.2.0',
      'assets': [
        {
          'name': 'agent-status-monitor-linux-amd64',
          'os': 'linux',
          'arch': 'amd64',
          'sha256': 'abcd',
          'proxy_path': '/api/v1/releases/download?version=v0.2.0&os=linux&arch=amd64',
        },
      ],
    });
    expect(rel.tag, 'v0.2.0');
    expect(rel.assets.length, 1);
    expect(rel.assets.first.os, 'linux');
  });

  test('v3 helpers: agentShortCode, semver comparison, custom date filter', () {
    expect(agentShortCode('claude'), 'CL');
    expect(agentShortCode('antigravity'), 'AG');
    expect(agentShortCode('opencode'), 'OC');
    expect(agentShortCode('workbuddy'), 'WB');
    expect(agentShortCode(''), '--');

    expect(isMonitorVersionOutdated('v0.1.9', 'v0.2.0'), isTrue);
    expect(isMonitorVersionOutdated('0.2.0', 'v0.2.1'), isTrue);
    expect(isMonitorVersionOutdated('v0.2.1', 'v0.2.1'), isFalse);
    expect(isMonitorVersionOutdated('v0.3.0', 'v0.2.1'), isFalse);
    expect(isMonitorVersionOutdated('dev', 'v0.2.1'), isFalse);
    expect(isMonitorVersionOutdated('', 'v0.2.1'), isFalse);

    final base = SessionHistoryQueryState(
      customFrom: DateTime.utc(2026, 12, 1),
      customTo: DateTime.utc(2026, 12, 2),
      customDateLabel: '2026-12-01',
    );
    expect(base.hasCustomDate, isTrue);
    expect(base.customDateLabel, '2026-12-01');
    final cleared = base.copyWith(clearCustomDate: true);
    expect(cleared.hasCustomDate, isFalse);
    expect(cleared.customFrom, isNull);
  });
}
