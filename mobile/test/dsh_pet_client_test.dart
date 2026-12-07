import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/data/desktop/pet/dsh_pet_client.dart';
import 'package:qingya/data/desktop/pet/dsh_pet_runtime_io.dart';
import 'package:qingya/data/desktop/pet/dsh_pet_sink.dart';
import 'package:qingya/data/desktop/presenter/presenter_models.dart';
import 'package:qingya/domain/models.dart';

Session _petSession({
  required String id,
  required SessionState state,
  String project = 'agent-status',
  String message = '执行命令',
}) {
  return Session(
    machineId: 'm1',
    machineName: 'ThinkPad',
    agent: 'codex',
    sessionId: id,
    displayName: id,
    cwd: '/work/$project',
    state: state,
    message: message,
  );
}

void main() {
  group('DshPetClient helpers & protocol', () {
    test('truncateTask respects 40 Unicode code points including CJK and emoji', () {
      const long = '🚀 这是一段非常非常非常非常非常非常非常非常非常非常非常非常非常非常非常非常长的任务描述';
      final truncated = DshPetClient.truncateTask(long);
      expect(truncated.runes.length, lessThanOrEqualTo(40));
      expect(truncated.endsWith('…'), isTrue);
      expect(DshPetClient.truncateTask('  换行\n文本  '), '换行 文本');
    });

    test('injects x-dsh-pet-token header and parses menu events contract', () async {
      final calls = <({String method, Uri url, String? token, String body})>[];
      final mock = MockClient((req) async {
        calls.add((
          method: req.method,
          url: req.url,
          token: req.headers['x-dsh-pet-token'],
          body: req.body,
        ));
        if (req.url.path == '/dsh-pet-7340/menu/events') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'events': {
                '查看实时摘要': 'main',
                '打开轻芽主窗口': null,
              },
            }),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{"ok":true}', 200);
      });

      final client = DshPetClient(
        connection: const DshPetConnection(
          baseUrl: 'http://127.0.0.1:43210',
          token: 'test-capability-token',
        ),
        client: mock,
      );

      expect(
        await client.setWorkStatus(
          state: DshPetWorkState.waiting,
          task: 'agent-status · 待确认',
        ),
        isTrue,
      );
      expect(
        await client.broadcast(
          petId: 'main',
          text: '测试气泡',
          durationMs: 6000,
          anim: false,
        ),
        isTrue,
      );
      final poll = await client.pollMenuEvents(owner: '轻芽', waitMs: 5000);
      expect(poll.ok, isTrue);
      expect(poll.clicked.length, 1);
      expect(poll.clicked.first.label, '查看实时摘要');
      expect(poll.clicked.first.petId, 'main');

      expect(calls[0].token, 'test-capability-token');
      expect(calls[0].url.path, '/dsh-pet-7340/work-status');
      expect(calls[1].url.path, '/dsh-pet-7340/broadcast');
      expect(calls[1].url.queryParameters['pet'], 'main');
      client.close();
    });

    test('detects unknown-owner for menu re-registration', () async {
      final mock = MockClient(
        (_) async => http.Response(
          jsonEncode({'ok': false, 'reason': 'unknown-owner'}),
          200,
        ),
      );
      final client = DshPetClient(
        connection: const DshPetConnection(baseUrl: 'http://127.0.0.1:43210'),
        client: mock,
      );
      final poll = await client.pollMenuEvents(owner: '轻芽', waitMs: 1000);
      expect(poll.ok, isFalse);
      expect(poll.needsReregister, isTrue);
      client.close();
    });
  });

  group('DshPetSink lifecycle & mapping', () {
    test('syncs work status, auto-clears done, broadcasts announcements, and handles menu actions', () async {
      final log = <String>[];
      var openedMain = 0;

      final mock = MockClient((req) async {
        final body = req.body.isEmpty ? '' : ' ${req.body}';
        log.add('${req.method} ${req.url.path}${req.url.hasQuery ? '?${req.url.query}' : ''}$body');
        return http.Response('{"ok":true}', 200);
      });

      const conn = DshPetConnection(
        baseUrl: 'http://127.0.0.1:43210',
        token: 'tok',
      );
      final sink = DshPetSink(
        getSettings: () => const AppSettings(
          desktopPresenterMode: DesktopPresenterMode.dshPet,
          dshPetTargetId: 'main',
        ),
        onOpenMainWindow: () async => openedMain++,
        onFetchTodayUsage: () async => (tokens: 18500000, costUsd: 1.45),
        ensureConnection: (_) async => conn,
        stopRuntime: () async => log.add('STOP_RUNTIME'),
        clientFactory: (c) => DshPetClient(connection: c, client: mock),
        doneAutoClearDuration: const Duration(milliseconds: 60),
        enableMenuPolling: false,
      );

      expect(sink.menuPollWaitMs, 5000);
      await sink.onActivate();
      expect(
        log.any((e) =>
            e.startsWith('POST /dsh-pet-7340/menu/item') &&
            e.contains('查看活跃会话') &&
            e.contains('查询今日用量')),
        isTrue,
      );

      final workingSnap = DesktopPresentationSnapshot(
        connected: true,
        filteredSessions: [
          _petSession(id: 'w1', state: SessionState.working, message: '重构插件层'),
        ],
        primarySession:
            _petSession(id: 'w1', state: SessionState.working, message: '重构插件层'),
        onlineMachines: 2,
        workingSessions: 1,
        todayTokens: 50000,
      );
      await sink.onSnapshot(workingSnap);
      await sink.onSnapshot(workingSnap); // 去重，不应重复写 work-status
      final workPosts = log.where((e) => e.startsWith('POST /dsh-pet-7340/work-status')).length;
      expect(workPosts, 1);

      // done 映射为 success，并在 doneAutoClearDuration 后自动 DELETE 清回空闲。
      final doneSnap = DesktopPresentationSnapshot(
        connected: true,
        filteredSessions: [
          _petSession(id: 'd1', state: SessionState.done, message: '测试完成'),
        ],
        primarySession:
            _petSession(id: 'd1', state: SessionState.done, message: '测试完成'),
        onlineMachines: 2,
        workingSessions: 0,
        doneSessions: 1,
        todayTokens: 50000,
      );
      await sink.onSnapshot(doneSnap);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await sink.flush();
      expect(
        log.any((e) => e.contains('"state":"success"')),
        isTrue,
      );
      expect(
        log.any((e) => e.startsWith('DELETE /dsh-pet-7340/work-status')),
        isTrue,
      );

      // 强提醒播报投喂（不加锁）。
      await sink.onAnnouncement(
        DesktopAnnouncementEvent(
          announcement: IslandAnnouncement.fromSession(
            _petSession(id: 'c1', state: SessionState.confirm, message: '请确认执行'),
          ),
        ),
      );
      expect(
        log.any((e) => e.startsWith('POST /dsh-pet-7340/broadcast?pet=main') && e.contains('请确认执行')),
        isTrue,
      );

      // 右键菜单：实时摘要 / 活跃会话 / 今日用量 / 打开主窗。
      await sink.handleMenuClick(DshPetSink.menuSummaryLabel, petId: 'main');
      expect(
        log.any((e) => e.contains('2 台在线 · 0 个进行中任务 · 50k')),
        isTrue,
      );
      await sink.handleMenuClick(DshPetSink.menuSessionsLabel, petId: 'main');
      expect(
        log.any((e) => e.contains('当前活跃会话（1）') && e.contains('测试完成')),
        isTrue,
      );
      await sink.handleMenuClick(DshPetSink.menuUsageLabel, petId: 'main');
      expect(
        log.any((e) => e.contains('今日真实用量：18.5M') && e.contains('1.45')),
        isTrue,
      );
      await sink.handleMenuClick(DshPetSink.menuOpenMainLabel);
      expect(openedMain, 1);

      await sink.onDeactivate();
      expect(
        log.any((e) => e.startsWith('DELETE /dsh-pet-7340/menu/item')),
        isTrue,
      );
      expect(log.contains('STOP_RUNTIME'), isTrue);
      await sink.dispose();
    });

    test('restarts menu poll loop cleanly after connection endpoint changes', () async {
      var firedOnce = false;
      var openedMain = 0;
      var activePort = 41001;

      final mock = MockClient((req) async {
        if (req.url.path == '/dsh-pet-7340/menu/events') {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          if (req.url.port == 41002 && !firedOnce) {
            firedOnce = true;
            return http.Response(
              jsonEncode({
                'ok': true,
                'events': {DshPetSink.menuOpenMainLabel: 'main'},
              }),
              200,
              headers: const {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response(
            jsonEncode({'ok': true, 'events': {}}),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{"ok":true}', 200);
      });

      final sink = DshPetSink(
        getSettings: () => const AppSettings(
          desktopPresenterMode: DesktopPresenterMode.dshPet,
          dshPetTargetId: 'main',
        ),
        onOpenMainWindow: () async => openedMain++,
        ensureConnection: (_) async => DshPetConnection(
          baseUrl: 'http://127.0.0.1:$activePort',
          token: 'tok',
        ),
        stopRuntime: () async {},
        clientFactory: (c) => DshPetClient(connection: c, client: mock),
        menuPollWaitMs: 50,
        enableMenuPolling: true,
      );

      await sink.onActivate();
      activePort = 41002;
      await sink.onSnapshot(const DesktopPresentationSnapshot(connected: true));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(openedMain, greaterThanOrEqualTo(1));
      await sink.dispose();
    });
  });

  group('DshPetRuntimeManager pure parsers', () {
    test('parses valid standalone-runtime.json and rejects malformed payloads', () {
      final ok = DshPetRuntimeManager.parseStandaloneRuntimeJson(
        '\uFEFF{"pid":12345,"port":43210,"token":"abc123token"}',
      );
      expect(ok, isNotNull);
      expect(ok!.pid, 12345);
      expect(ok.port, 43210);
      expect(ok.token, 'abc123token');

      expect(
        DshPetRuntimeManager.parseStandaloneRuntimeJson('{"pid":0,"port":3080,"token":"x"}'),
        isNull,
      );
      expect(
        DshPetRuntimeManager.parseStandaloneRuntimeJson('{"pid":10,"port":3080,"token":""}'),
        isNull,
      );
    });

    test('parses sha256sums.txt lines', () {
      const hex = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      final map = DshPetRuntimeManager.parseSha256Sums(
        '# comment\n$hex  ./dsh-pet-runtime-windows-amd64.zip\n',
      );
      expect(map['dsh-pet-runtime-windows-amd64.zip'], hex);
    });
  });
}
