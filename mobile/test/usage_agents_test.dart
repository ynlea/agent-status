import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/repo/release_provider.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/data/repo/usage_events_repository.dart';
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

  test('UsageEventsPage, UsageEventItem, formatDurationMs, and demo filter work cleanly', () {
    expect(formatDurationMs(0), '—');
    expect(formatDurationMs(420), '420ms');
    expect(formatDurationMs(1850), '1.85s');
    expect(formatDurationMs(12400), '12.4s');
    expect(formatDurationMs(72000), '1m 12s');

    final page = UsageEventsPage.fromJson({
      'total': 128,
      'limit': 50,
      'has_more': true,
      'next_cursor': 'abc123',
      'summary': {
        'input_tokens': 1000,
        'output_tokens': 500,
        'cache_hit_tokens': 4000,
        'real_usage': 5500,
        'event_count': 128,
        'estimated_cost_usd': 1.23,
        'priced': true,
      },
      'items': [
        {
          'dedupe_key': 'm1:claude:msg1',
          'machine_id': 'm1',
          'machine_name': '工作站',
          'agent': 'claude',
          'model': 'claude-sonnet-4-6',
          'session_id': 's1',
          'session_title': '排查请求记录',
          'cwd': '/work/agent-status',
          'occurred_at': '2026-12-01T10:00:00Z',
          'input_tokens': 500,
          'output_tokens': 200,
          'cache_write_tokens': 1000,
          'cache_write_1h_tokens': 300,
          'cache_hit_tokens': 3000,
          'real_usage': 4700,
          'cache_hit_rate': 0.6667,
          'estimated_cost_usd': 0.015,
          'cost_source': 'reported',
          'priced': true,
          'prompt_tier': 1,
          'duration_ms': 1420,
          'is_turn_start': true,
        },
      ],
    });
    expect(page.total, 128);
    expect(page.hasMore, isTrue);
    expect(page.nextCursor, 'abc123');
    expect(page.summary?.eventCount, 128);
    expect(page.items.length, 1);
    final ev = page.items.first;
    expect(ev.cacheWrite5mTokens, 700);
    expect(ev.shortProject, 'agent-status');
    expect(ev.costSource, 'reported');
    expect(ev.toUsageMetrics().realUsage, 4700);

    final demo = demoUsageEventsPage(
      const UsageEventsQueryState(range: UsageEventsRange.all, agent: 'codex'),
    );
    expect(demo.items, isNotEmpty);
    expect(demo.items.every((e) => e.agent == 'codex'), isTrue);
  });

  test('Session confidence/attentionReason and MonitorStatusConfig parse cleanly', () {
    final sConfirm = Session.fromJson({
      'machine_id': 'm1',
      'agent': 'claude',
      'session_id': 's1',
      'display_name': 'proj',
      'state': 'confirm',
      'confidence': 'exact',
      'attention_reason': '等待命令审批',
      'message': '运行单测',
    });
    expect(sConfirm.state, SessionState.confirm);
    expect(sConfirm.confidence, 'exact');
    expect(sConfirm.attentionReason, '等待命令审批');
    expect(sConfirm.isInferred, isFalse);

    final sInferred = Session.fromJson({
      'machine_id': 'm1',
      'agent': 'zed',
      'session_id': 'z1',
      'display_name': 'zed-proj',
      'state': 'working',
      'confidence': 'inferred',
      'message': '改样式',
    });
    expect(sInferred.isInferred, isTrue);

    final statusCfg = MonitorStatusConfig.fromJson({
      'version': 'v0.3.0',
      'os': 'linux',
      'arch': 'amd64',
      'markers_dir': '/home/dev/.agent-status/markers',
      'status_disabled_agents': ['zed'],
      'status_modes': {'codex': 'file'},
      'agents': [
        {
          'agent': 'claude',
          'paradigm': 'hook',
          'installed': true,
          'hook_installed': true,
          'supports_hook': true,
          'supports_confirm': true,
          'supports_done': true,
          'supports_subagent': true,
          'mode': 'auto',
          'capabilities': ['Hook 事件', '待确认', '完成态', '子代理'],
        },
      ],
      'results': [
        {
          'agent': 'claude',
          'action': 'install',
          'ok': true,
          'message': '已配置 11 个生命周期 Hook',
        },
      ],
    });
    expect(statusCfg.markersDir, '/home/dev/.agent-status/markers');
    expect(statusCfg.statusDisabledAgents, ['zed']);
    expect(statusCfg.statusModes['codex'], 'file');
    expect(statusCfg.agents.length, 1);
    expect(statusCfg.agents.first.hookInstalled, isTrue);
    expect(statusCfg.results.length, 1);
    expect(statusCfg.results.first.ok, isTrue);
  });
}
