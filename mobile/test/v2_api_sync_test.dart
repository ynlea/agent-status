import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/api/mcp_api.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/api/ws_client.dart';
import 'package:qingya/data/desktop/desktop_monitor_io.dart';
import 'package:qingya/data/models/skill_models.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/models.dart';

void main() {
  const sampleMs = 1765719590000;
  final sampleUtc = DateTime.fromMillisecondsSinceEpoch(sampleMs, isUtc: true);

  group('Qingya v2 domain models & TimestampMs parsing', () {
    test('parses integer epoch ms timestamps and v2 fields across core models', () {
      final machine = Machine.fromJson({
        'machine_id': 'm-rust-1',
        'machine_name': 'Rust Box',
        'name_locked': true,
        'platform': 'linux',
        'arch': 'amd64',
        'version': '2.0.0',
        'last_seen_at_ms': sampleMs,
        'online': true,
      });
      expect(machine.nameLocked, isTrue);
      expect(machine.lastSeenAt?.toUtc(), sampleUtc);

      final session = Session.fromJson({
        'machine_id': 'm-rust-1',
        'agent': 'roo',
        'session_id': 's-1',
        'display_name': 'v2 sync',
        'state': 'confirm',
        'updated_at_ms': sampleMs,
        'started_at_ms': sampleMs - 60000,
      });
      expect(session.agent, 'roo');
      expect(session.state, SessionState.confirm);
      expect(session.updatedAt?.toUtc(), sampleUtc);
      expect(
        session.startedAt?.toUtc(),
        DateTime.fromMillisecondsSinceEpoch(sampleMs - 60000, isUtc: true),
      );

      final history = HistoryEntry.fromJson({
        'id': 9,
        'machine_id': 'm-rust-1',
        'agent': 'claude',
        'session_id': 's-1',
        'from_state': 'working',
        'to_state': 'done',
        'at_ms': sampleMs,
      });
      expect(history.fromState, SessionState.working);
      expect(history.toState, SessionState.done);
      expect(history.at?.toUtc(), sampleUtc);
    });

    test('parses v2 usage summary, trends, heatmap, rhythm, rankings, and events', () {
      final summary = UsageSummary.fromJson({
        'from_ms': sampleMs - 3600000,
        'to_ms': sampleMs,
        'input_tokens': 1000,
        'output_tokens': 500,
        'cache_write_tokens': 200,
        'cache_write_1h_tokens': 50,
        'cache_read_tokens': 300,
        'real_usage': 2000,
        'previous_metrics': {
          'input_tokens': 400,
          'output_tokens': 100,
          'real_usage': 500,
        },
      });
      expect(summary.from?.toUtc(),
          DateTime.fromMillisecondsSinceEpoch(sampleMs - 3600000, isUtc: true));
      expect(summary.to?.toUtc(), sampleUtc);
      expect(summary.metrics.cacheHitTokens, 300);
      expect(summary.metrics.cacheWrite1hTokens, 50);
      expect(summary.previousMetrics?.realUsage, 500);

      final trends = UsageTrendsData.fromJson({
        'period': 'days7',
        'from_ms': sampleMs - 86400000,
        'to_ms': sampleMs,
        'group_by': 'day',
        'series': [
          {
            'bucket': '2026-12-14',
            'bucket_start_ms': sampleMs,
            'input_tokens': 100,
            'cache_read_tokens': 25,
            'real_usage': 125,
          },
        ],
      });
      expect(trends.series.single.bucket, '2026-12-14');
      expect(trends.series.single.bucketStart?.toUtc(), sampleUtc);
      expect(trends.series.single.metrics.cacheHitTokens, 25);

      final heatmap = UsageHeatmapData.fromJson({
        'weeks': 24,
        'from_ms': sampleMs - 86400000,
        'to_ms': sampleMs,
        'max_real_usage': 9000,
        'cells': [
          {
            'date': '2026-12-14',
            'weekday': 1,
            'real_usage': 9000,
            'estimated_cost_usd': 1.25,
            'event_count': 12,
          },
        ],
      });
      expect(heatmap.weeks, 24);
      expect(heatmap.cells.single.date, '2026-12-14');
      expect(heatmap.cells.single.realUsage, 9000);

      final rhythm = UsageRhythmData.fromJson({
        'from_ms': sampleMs - 86400000,
        'to_ms': sampleMs,
        'max_real_usage': 4200,
        'cells': [
          {'weekday': 1, 'hour': 14, 'real_usage': 4200, 'event_count': 7},
        ],
      });
      expect(rhythm.cells.single.hour, 14);
      expect(rhythm.cells.single.realUsage, 4200);

      final rankings = UsageRankingsData.fromJson({
        'dimension': 'model',
        'from_ms': sampleMs - 86400000,
        'to_ms': sampleMs,
        'total_real_usage': 10000,
        'items': [
          {
            'key': 'claude-sonnet-4-5',
            'label': 'Claude Sonnet 4.5',
            'share_pct': 60.0,
            'real_usage': 6000,
          },
        ],
      });
      expect(rankings.items.single.sharePct, 60.0);
      expect(rankings.items.single.metrics.realUsage, 6000);

      final ev = UsageEventItem.fromJson({
        'id': 1,
        'machine_id': 'm-rust-1',
        'agent': 'codex',
        'session_id': 's-1',
        'model': 'gpt-5',
        'occurred_at_ms': sampleMs,
        'cache_read_tokens': 444,
        'real_usage': 1000,
      });
      expect(ev.occurredAt?.toUtc(), sampleUtc);
      expect(ev.cacheHitTokens, 444);
    });

    test('supports 10-variant QuotaStatus, MCP device_override, and Skill git_ref', () {
      for (final s in QuotaStatus.values) {
        expect(quotaStatusFrom(s.apiValue), s);
      }

      final snap = AgentQuotaSnapshot.fromJson({
        'machine_id': 'm-rust-1',
        'agent': 'claude',
        'account_key': 'acct-1',
        'status': 'rate_limited',
        'error_reason': '429 Too Many Requests',
        'captured_at_ms': sampleMs,
        'buckets': [
          {
            'id': 'session_5h',
            'window': '5h',
            'remaining_pct': 12.5,
            'resets_at_ms': sampleMs + 3600000,
          },
        ],
      });
      expect(snap.quotaStatus, QuotaStatus.rateLimited);
      expect(snap.errorReason, '429 Too Many Requests');
      expect(snap.capturedAt?.toUtc(), sampleUtc);
      expect(
        snap.buckets.single.resetsAt?.toUtc(),
        DateTime.fromMillisecondsSinceEpoch(sampleMs + 3600000, isUtc: true),
      );

      final mcpDetail = MCPMachineDetailResponse.fromJson({
        'machine_id': 'm-rust-1',
        'device_override': {
          'machine_id': 'm-rust-1',
          'updated_at_ms': sampleMs,
        },
      });
      expect(mcpDetail.override.machineId, 'm-rust-1');
      expect(mcpDetail.override.updatedAt?.toUtc(), sampleUtc);

      final origin = SkillOrigin.fromJson({
        'kind': 'github',
        'git_ref': 'main',
      });
      expect(origin.ref, 'main');
      expect(origin.toJson()['git_ref'], 'main');
    });
  });

  group('Qingya v2 REST, WS envelope & single-binary CLI contracts', () {
    test('RestClient uses /api/v2 routes, X-Qingya-Key header, ms query params, and v2 error envelope', () async {
      final seenRequests = <http.Request>[];
      final mockHttp = MockClient((req) async {
        seenRequests.add(req);
        expect(req.headers['Authorization'], 'Bearer qy-secret');
        expect(req.headers['X-Qingya-Key'], 'qy-secret');

        switch ('${req.method} ${req.url.path}') {
          case 'GET /api/v2/usage/summary':
            return http.Response(
              jsonEncode({
                'from_ms': sampleMs - 3600000,
                'to_ms': sampleMs,
                'real_usage': 500,
              }),
              200,
            );
          case 'GET /api/v2/history':
            return http.Response(
              jsonEncode({
                'items': [
                  {
                    'id': 1,
                    'machine_id': 'm1',
                    'agent': 'claude',
                    'session_id': 's1',
                    'from_state': 'working',
                    'to_state': 'done',
                    'at_ms': sampleMs,
                  },
                ],
              }),
              200,
            );
          case 'POST /api/v2/pairing/tokens':
            return http.Response(
              jsonEncode({
                'token': 'pt_v2',
                'expires_at_ms': sampleMs + 600000,
                'ttl_seconds': 600,
                'server_url': 'https://qy.example.com',
              }),
              200,
            );
          case 'POST /api/v2/quotas/window-usage':
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            final buckets = body['buckets'] as List;
            expect(
              (buckets.first as Map)['resets_at_ms'],
              sampleMs,
            );
            expect(req.headers['Content-Type'], startsWith('application/json'));
            return http.Response(jsonEncode({'buckets': []}), 200);
          case 'GET /api/v2/mcp/calls':
            return http.Response(
              jsonEncode({'items': [], 'total': 0, 'limit': 50, 'offset': 0}),
              200,
            );
          case 'POST /api/v2/skills/install':
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'error': {
                    'code': 'high_risk_blocked',
                    'message': '高风险技能已被策略拦截',
                  },
                }),
              ),
              422,
              headers: const {
                'content-type': 'application/json; charset=utf-8',
              },
            );
          default:
            return http.Response(
              jsonEncode({
                'error': {
                  'code': 'not_found',
                  'message': 'unexpected ${req.method} ${req.url.path}',
                },
              }),
              404,
            );
        }
      });

      final client = RestClient(
        baseUrl: 'https://qy.example.com/api/v2/',
        apiKey: 'qy-secret',
        httpClient: mockHttp,
      );

      final from = DateTime.fromMillisecondsSinceEpoch(
        sampleMs - 3600000,
        isUtc: true,
      );
      final to = sampleUtc;
      final summary = await client.fetchUsageSummary(from: from, to: to);
      expect(summary.metrics.realUsage, 500);
      expect(
        seenRequests.last.url.queryParameters['from_ms'],
        '${from.millisecondsSinceEpoch}',
      );
      expect(
        seenRequests.last.url.queryParameters['to_ms'],
        '${to.millisecondsSinceEpoch}',
      );

      final history = await client.fetchHistory();
      expect(history.single.toState, SessionState.done);

      final pairing = await client.createPairingToken();
      expect(pairing.token, 'pt_v2');
      expect(pairing.expiresAt?.toUtc(),
          DateTime.fromMillisecondsSinceEpoch(sampleMs + 600000, isUtc: true));

      await client.fetchQuotaWindowUsage(
        agent: 'claude',
        accountKey: 'acct-1',
        machineIds: const ['m1'],
        buckets: [
          QuotaBucket(
            id: 'b1',
            label: '5 小时窗口',
            window: '5h',
            resetsAt: sampleUtc,
          ),
        ],
      );

      await client.fetchMcpCalls(from: from, to: to);
      expect(
        seenRequests.last.url.queryParameters['from_ms'],
        '${from.millisecondsSinceEpoch}',
      );

      try {
        final res = await client.httpClient.post(
          client.apiUri('/api/v2/skills/install'),
          headers: client.apiHeaders(json: true),
          body: '{}',
        );
        client.ensureOk(res);
        fail('Expected RestException on 422 high_risk_blocked');
      } on RestException catch (e) {
        expect(e.statusCode, 422);
        expect(e.code, 'high_risk_blocked');
        expect(e.isHighRiskBlocked, isTrue);
        expect(e.toString(), '高风险技能已被策略拦截');
      }
    });

    test('WsEnvelope and qingya --version output parsing match v2 spec', () {
      final env = WsEnvelope.fromJson({
        'seq': 42,
        'at_ms': sampleMs,
        'type': kWsEventQuotaAlert,
        'payload': {'agent': 'claude', 'remaining_pct': 8.5},
      });
      expect(env.seq, 42);
      expect(env.atMs, sampleMs);
      expect(env.type, 'quota_alert');
      expect(env.payload['agent'], 'claude');

      expect(
        DesktopMonitorController.parseProbedVersionOutput('qingya 2.0.0\n'),
        '2.0.0',
      );
      expect(
        DesktopMonitorController.parseProbedVersionOutput('v2.1.3'),
        'v2.1.3',
      );
    });
  });
}
