import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/models/skill_models.dart';
import 'package:qingya/data/prefs/active_connection.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/data/repo/optimistic_queue.dart';
import 'package:qingya/data/repo/skill_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/models.dart';

const _kTestLiveConn = ActiveConnection(
  mode: ConnectionMode.online,
  demoMode: false,
  baseUrl: 'http://127.0.0.1:18080',
  apiKey: 'test-api-key',
  isReady: true,
);

class _StubMcpRestClient extends RestClient {
  _StubMcpRestClient({
    required http.Client client,
    this.onMonitorCommand,
  }) : super(
          baseUrl: _kTestLiveConn.baseUrl,
          apiKey: _kTestLiveConn.apiKey,
          httpClient: client,
        );

  final Future<MachineCommand> Function(
    String machineId,
    String type,
    Map<String, dynamic> payload,
  )? onMonitorCommand;

  final List<(String machineId, String type, Map<String, dynamic> payload)>
      monitorCommands = [];

  @override
  Future<MachineCommand> runMonitorCommand({
    required String machineId,
    required String type,
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 90),
  }) async {
    monitorCommands.add((machineId, type, payload));
    if (onMonitorCommand != null) {
      return onMonitorCommand!(machineId, type, payload);
    }
    return MachineCommand(
      id: 'cmd-${monitorCommands.length}',
      machineId: machineId,
      app: 'monitor',
      type: type,
      status: 'succeeded',
      resultJson: '{"ok": true}',
    );
  }
}

class _TestMcpRepo extends McpGatewayRepository {
  _TestMcpRepo(super.ref, this._fakeClient, {McpGatewayState? initialState}) {
    if (initialState != null) {
      state = initialState;
    }
  }

  final RestClient _fakeClient;

  @override
  RestClient createRestClient(String baseUrl, String apiKey) => _fakeClient;
}

class _TestSkillRepo extends SkillRepository {
  _TestSkillRepo(super.ref, this._fakeClient, {SkillState? initialState}) {
    if (initialState != null) {
      state = initialState;
    }
  }

  final RestClient _fakeClient;

  @override
  RestClient createRestClient(String baseUrl, String apiKey) => _fakeClient;
}

void main() {
  group('OptimisticIntentCoalescer', () {
    test('rapid ON -> OFF -> ON coalesces without redundant second request', () async {
      final coalescer = OptimisticIntentCoalescer<bool>();
      var uiValue = false;
      final executed = <bool>[];
      final gate1 = Completer<void>();

      final f1 = coalescer.submit(
        key: 'k1',
        currentConfirmed: false,
        desired: true,
        applyLocal: (v) => uiValue = v,
        execute: (v) async {
          executed.add(v);
          await gate1.future;
        },
        onError: (_, __) {},
      );
      expect(uiValue, isTrue);

      final f2 = coalescer.submit(
        key: 'k1',
        currentConfirmed: false,
        desired: false,
        applyLocal: (v) => uiValue = v,
        execute: (v) async => executed.add(v),
        onError: (_, __) {},
      );
      expect(uiValue, isFalse);

      final f3 = coalescer.submit(
        key: 'k1',
        currentConfirmed: false,
        desired: true,
        applyLocal: (v) => uiValue = v,
        execute: (v) async => executed.add(v),
        onError: (_, __) {},
      );
      expect(uiValue, isTrue);

      gate1.complete();
      final results = await Future.wait([f1, f2, f3]);
      expect(results, [true, true, true]);
      expect(executed, [true]);
      expect(uiValue, isTrue);
      expect(coalescer.hasAnyPending, isFalse);
      coalescer.dispose();
    });

    test('rapid ON -> OFF serializes and settles on final OFF state', () async {
      final coalescer = OptimisticIntentCoalescer<bool>();
      var uiValue = false;
      final executed = <bool>[];
      final gate1 = Completer<void>();

      final f1 = coalescer.submit(
        key: 'k1',
        currentConfirmed: false,
        desired: true,
        applyLocal: (v) => uiValue = v,
        execute: (v) async {
          executed.add(v);
          if (v) await gate1.future;
        },
        onError: (_, __) {},
      );
      final f2 = coalescer.submit(
        key: 'k1',
        currentConfirmed: false,
        desired: false,
        applyLocal: (v) => uiValue = v,
        execute: (v) async {
          executed.add(v);
        },
        onError: (_, __) {},
      );
      expect(uiValue, isFalse);

      gate1.complete();
      await Future.wait([f1, f2]);
      expect(executed, [true, false]);
      expect(uiValue, isFalse);
      coalescer.dispose();
    });

    test('surgical rollback on failure leaves concurrent sibling key intact and reapplyAll protects in-flight state', () async {
      final coalescer = OptimisticIntentCoalescer<bool>();
      final stateMap = <String, bool>{'a': false, 'b': false};
      final errors = <String>[];
      final gateB = Completer<void>();

      final fA = coalescer.submit(
        key: 'a',
        currentConfirmed: false,
        desired: true,
        applyLocal: (v) => stateMap['a'] = v,
        execute: (_) async => throw Exception('boom-a'),
        onError: (e, _) => errors.add('$e'),
      );
      final fB = coalescer.submit(
        key: 'b',
        currentConfirmed: false,
        desired: true,
        applyLocal: (v) => stateMap['b'] = v,
        execute: (_) => gateB.future,
        onError: (e, _) => errors.add('$e'),
      );

      // 模拟后台刷新覆盖为旧值，reapplyAll 应立刻恢复进行中的乐观态。
      stateMap['b'] = false;
      coalescer.reapplyAll();
      expect(stateMap['b'], isTrue);

      expect(await fA, isFalse);
      expect(stateMap['a'], isFalse);
      expect(stateMap['b'], isTrue);
      expect(errors.length, 1);

      gateB.complete();
      expect(await fB, isTrue);
      expect(stateMap, {'a': false, 'b': true});
      coalescer.dispose();
    });
  });

  group('McpGatewayRepository optimistic toggles', () {
    test('optimistic applyClient flips instantly, updates snapshot directly without listSnapshots or detail refetch, and rolls back on error', () async {
      final httpPaths = <String>[];
      final firstGate = Completer<void>();
      var failNext = false;

      final stubClient = _StubMcpRestClient(
        client: MockClient((req) async {
          httpPaths.add('${req.method} ${req.url.path}');
          return http.Response('{}', 200);
        }),
        onMonitorCommand: (machineId, type, payload) async {
          if (type == 'mcp_apply_client') {
            await firstGate.future;
          }
          if (failNext) {
            return MachineCommand(
              id: 'cmd-fail',
              machineId: machineId,
              app: 'monitor',
              type: type,
              status: 'failed',
              errorMessage: 'permission denied',
            );
          }
          final configured = type == 'mcp_apply_client';
          return MachineCommand(
            id: 'cmd-ok',
            machineId: machineId,
            app: 'monitor',
            type: type,
            status: 'succeeded',
            resultJson: jsonEncode({
              'ok': true,
              'client': payload['client'] ?? 'claude-code',
              'target_path': '/home/dev/.claude.json',
              'server_key': 'qingya',
              'configured': configured,
              'snapshot': {
                'id': configured ? 'snap-apply-1' : 'snap-unapply-1',
                'client': 'claude-code',
                'target_path': '/home/dev/.claude.json',
                'existed_before': true,
                'sha256_before': 'abc123',
                'server_key': 'qingya',
                'kind': configured ? 'apply' : 'remove',
              },
            }),
          );
        },
      );

      final initialState = McpGatewayState(
        initialized: true,
        config: const MCPConfigSnapshot(version: 3),
        machineDetails: {
          'm1': const MCPMachineDetailResponse(
            machineId: 'm1',
            machineName: 'DevBox',
            online: true,
            override: MCPDeviceOverride(machineId: 'm1'),
            clientStatuses: [
              MCPClientSetupStatus(
                client: 'claude-code',
                displayName: 'Claude Code',
                installed: true,
                configured: false,
                defaultPath: '/home/dev/.claude.json',
              ),
            ],
          ),
        },
      );

      late _TestMcpRepo repo;
      final container = ProviderContainer(
        overrides: [
          activeConnectionProvider.overrideWithValue(_kTestLiveConn),
          mcpGatewayRepositoryProvider.overrideWith((ref) {
            repo = _TestMcpRepo(ref, stubClient, initialState: initialState);
            return repo;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(mcpGatewayRepositoryProvider);

      final applyFuture = repo.applyClient(
        machineId: 'm1',
        clientId: 'claude-code',
        targetPath: '/home/dev/.claude.json',
        serverKey: 'qingya',
        optimistic: true,
      );

      // 同步帧内立即切换为已接入，且不锁页（busyHint == null）。
      expect(
        repo.state.machineDetails['m1']!.clientStatuses.first.configured,
        isTrue,
      );
      expect(repo.state.busyHint, isNull);

      firstGate.complete();
      final res = await applyFuture;
      expect(res, isNotNull);
      expect(res!.ok, isTrue);
      // 直接从命令结果写入快照，不额外触发 mcp_list_snapshots 或拉详情。
      expect(repo.state.snapshots['m1']?.first.id, 'snap-apply-1');
      expect(
        stubClient.monitorCommands.map((e) => e.$2).toList(),
        ['mcp_apply_client'],
      );
      expect(httpPaths, isEmpty);

      // 失败时仅回滚对应代理的 configured 状态。
      failNext = true;
      final unapplyFuture = repo.unapplyClient(
        machineId: 'm1',
        clientId: 'claude-code',
        targetPath: '/home/dev/.claude.json',
        serverKey: 'qingya',
        optimistic: true,
      );
      expect(
        repo.state.machineDetails['m1']!.clientStatuses.first.configured,
        isFalse,
      );
      final failRes = await unapplyFuture;
      expect(failRes, isNull);
      expect(
        repo.state.machineDetails['m1']!.clientStatuses.first.configured,
        isTrue,
      );
      expect(repo.state.error, isNotNull);
    });

    test('batchSetAgentVisibility flips all targets instantly, sends single batch POST, and rolls back cleanly on 500', () async {
      final requests = <http.Request>[];
      var shouldFail = false;

      final stubClient = _StubMcpRestClient(
        client: MockClient((req) async {
          requests.add(req);
          if (shouldFail) {
            return http.Response('{"error":"server error"}', 500);
          }
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          expect(body['client_id'], 'claude-code');
          return http.Response(
            jsonEncode({
              'ok': true,
              'version': 8,
              'updated_upstreams': [
                {
                  'id': 'context7',
                  'scope': 'global',
                  'transport': 'streamable_http',
                  'url': 'https://mcp.context7.com/mcp',
                  'enabled': true,
                  'agents': {
                    'deny': ['claude-code'],
                  },
                },
              ],
              'updated_overrides': [
                {
                  'machine_id': 'm1',
                  'local_upstreams': [
                    {
                      'id': 'local-fs',
                      'scope': 'global',
                      'transport': 'stdio',
                      'command': 'npx',
                      'enabled': true,
                      'agents': {
                        'deny': ['claude-code'],
                      },
                    },
                  ],
                },
              ],
            }),
            200,
          );
        }),
      );

      final initialState = McpGatewayState(
        initialized: true,
        config: const MCPConfigSnapshot(
          version: 7,
          upstreams: [
            MCPUpstreamTemplate(
              id: 'context7',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStreamableHTTP,
              url: 'https://mcp.context7.com/mcp',
              enabled: true,
            ),
          ],
          deviceOverrides: [
            MCPDeviceOverride(
              machineId: 'm1',
              localUpstreams: [
                MCPUpstreamTemplate(
                  id: 'local-fs',
                  scope: kMCPScopeGlobal,
                  transport: kMCPTransportStdio,
                  command: 'npx',
                  enabled: true,
                ),
              ],
            ),
          ],
        ),
      );

      late _TestMcpRepo repo;
      final container = ProviderContainer(
        overrides: [
          activeConnectionProvider.overrideWithValue(_kTestLiveConn),
          mcpGatewayRepositoryProvider.overrideWith((ref) {
            repo = _TestMcpRepo(ref, stubClient, initialState: initialState);
            return repo;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(mcpGatewayRepositoryProvider);

      final batchFuture = repo.batchSetAgentVisibility(
        clientId: 'claude-code',
        items: const [
          MCPAgentVisibilityBatchItem(
            scope: kMCPScopeGlobal,
            upstreamId: 'context7',
            enabled: false,
          ),
          MCPAgentVisibilityBatchItem(
            scope: 'device_local',
            machineId: 'm1',
            upstreamId: 'local-fs',
            enabled: false,
          ),
        ],
      );

      // 同步即切换完成。
      expect(
        repo.state.config!.upstreams.first.agents.isVisibleTo('claude-code'),
        isFalse,
      );
      expect(
        repo.state.config!.deviceOverrides.first.localUpstreams.first.agents
            .isVisibleTo('claude-code'),
        isFalse,
      );
      expect(repo.state.busyHint, isNull);

      await batchFuture;
      expect(requests.length, 1);
      expect(requests.first.url.path, '/api/v1/mcp/agents/visibility/batch');
      expect(repo.state.config!.version, 8);

      // 模拟再次批量开启失败 -> 精确回滚到关闭态。
      shouldFail = true;
      await repo.batchSetAgentVisibility(
        clientId: 'claude-code',
        items: const [
          MCPAgentVisibilityBatchItem(
            scope: kMCPScopeGlobal,
            upstreamId: 'context7',
            enabled: true,
          ),
          MCPAgentVisibilityBatchItem(
            scope: 'device_local',
            machineId: 'm1',
            upstreamId: 'local-fs',
            enabled: true,
          ),
        ],
      );
      expect(
        repo.state.config!.upstreams.first.agents.isVisibleTo('claude-code'),
        isFalse,
      );
      expect(
        repo.state.config!.deviceOverrides.first.localUpstreams.first.agents
            .isVisibleTo('claude-code'),
        isFalse,
      );
    });
  });

  group('SkillRepository optimistic toggles', () {
    test('toggleSkillEnabled and toggleAssignment flip instantly without busyHint and rollback surgically on failure', () async {
      final gateA = Completer<void>();
      final client = RestClient(
        baseUrl: _kTestLiveConn.baseUrl,
        apiKey: _kTestLiveConn.apiKey,
        httpClient: MockClient((req) async {
          if (req.url.path == '/api/v1/skills/s-a') {
            await gateA.future;
            return http.Response('{"error":"db locked"}', 500);
          }
          if (req.url.path == '/api/v1/skills/s-b') {
            return http.Response(
              jsonEncode({
                'ok': true,
                'version': 5,
                'skill': {
                  'id': 's-b',
                  'slug': 'skill-b',
                  'name': 'Skill B',
                  'enabled': false,
                },
              }),
              200,
            );
          }
          if (req.url.path == '/api/v1/skills/assignments') {
            return http.Response(
              jsonEncode({
                'ok': true,
                'version': 6,
                'assignment': {
                  'id': 'a-1',
                  'skill_id': 's-b',
                  'client_id': 'claude-code',
                  'scope': 'global',
                  'enabled': true,
                },
              }),
              200,
            );
          }
          return http.Response('{"ok":true,"version":7}', 200);
        }),
      );

      final initialState = SkillState(
        initialized: true,
        config: const SkillConfigSnapshot(
          version: 4,
          skills: [
            SkillRecord(
              id: 's-a',
              slug: 'skill-a',
              name: 'Skill A',
              enabled: true,
            ),
            SkillRecord(
              id: 's-b',
              slug: 'skill-b',
              name: 'Skill B',
              enabled: true,
            ),
          ],
        ),
      );

      late _TestSkillRepo repo;
      final container = ProviderContainer(
        overrides: [
          activeConnectionProvider.overrideWithValue(_kTestLiveConn),
          skillRepositoryProvider.overrideWith((ref) {
            repo = _TestSkillRepo(ref, client, initialState: initialState);
            return repo;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(skillRepositoryProvider);

      final skillA = repo.state.skills[0];
      final skillB = repo.state.skills[1];

      final fA = repo.toggleSkillEnabled(skillA, false);
      final fB = repo.toggleSkillEnabled(skillB, false);
      final fAssign = repo.toggleAssignment(
        skillId: 's-b',
        clientId: 'claude-code',
        enabled: true,
      );

      // 三项操作同步生效，全程无全局 busyHint 锁页。
      expect(repo.state.busyHint, isNull);
      expect(repo.state.skills[0].enabled, isFalse);
      expect(repo.state.skills[1].enabled, isFalse);
      expect(repo.state.isAssignedEnabled('s-b', 'claude-code'), isTrue);

      expect(await fB, isTrue);
      expect(await fAssign, isTrue);

      gateA.complete();
      expect(await fA, isFalse);

      // 仅 Skill A 回滚为 true，Skill B 与其分配规则保持不动。
      expect(repo.state.skills[0].enabled, isTrue);
      expect(repo.state.skills[1].enabled, isFalse);
      expect(repo.state.isAssignedEnabled('s-b', 'claude-code'), isTrue);
    });
  });
}
