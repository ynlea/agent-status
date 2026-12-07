import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qingya/data/desktop/island_models.dart';
import 'package:qingya/data/desktop/presenter/local_webhook_sink.dart';
import 'package:qingya/data/desktop/presenter/presenter_models.dart';
import 'package:qingya/domain/models.dart';

void main() {
  group('LocalWebhookConfig', () {
    test('validates http/https URLs and detects loopback addresses', () {
      expect(LocalWebhookConfig.parseValidUri(''), isNull);
      expect(LocalWebhookConfig.parseValidUri('ftp://127.0.0.1/x'), isNull);
      expect(
        LocalWebhookConfig.isLoopbackUrl('http://127.0.0.1:18765/events'),
        isTrue,
      );
      expect(
        LocalWebhookConfig.isLoopbackUrl('http://localhost:8080/hook'),
        isTrue,
      );
      expect(
        LocalWebhookConfig.isLoopbackUrl('https://example.com/hook'),
        isFalse,
      );
    });
  });

  group('LocalWebhookSink', () {
    test('dedups snapshots, sends announcements with bearer token, and handles test event', () async {
      final received = <({
        Uri url,
        Map<String, String> headers,
        Map<String, dynamic> body,
      })>[];

      final client = MockClient((req) async {
        received.add((
          url: req.url,
          headers: req.headers,
          body: jsonDecode(req.body) as Map<String, dynamic>,
        ));
        return http.Response('{"ok":true}', 200);
      });

      final sink = LocalWebhookSink(
        client: client,
        debounceDuration: Duration.zero,
      );
      sink.configure(
        const LocalWebhookConfig(
          enabled: true,
          url: 'http://127.0.0.1:18765/events',
          token: 'secret-tok',
        ),
      );
      await sink.onActivate();

      const snap1 = DesktopPresentationSnapshot(
        connected: true,
        onlineMachines: 1,
        workingSessions: 1,
        todayTokens: 12000,
      );
      await sink.onSnapshot(snap1);
      await sink.onSnapshot(snap1); // 同签名应去重
      await sink.flush();

      expect(received.length, 1);
      expect(received.first.body['schema_version'], 1);
      expect(received.first.body['event'], 'snapshot');
      expect(received.first.headers['Authorization'], 'Bearer secret-tok');

      final session = Session(
        machineId: 'm1',
        machineName: 'ThinkPad',
        agent: 'claude',
        sessionId: 's1',
        displayName: 's1',
        cwd: '/work/agent-status',
        state: SessionState.confirm,
        message: '等待审批',
      );
      await sink.onAnnouncement(
        DesktopAnnouncementEvent(
          announcement: IslandAnnouncement.fromSession(session),
        ),
      );
      await sink.flush();

      expect(received.length, 2);
      expect(received.last.body['event'], 'announcement');
      expect(
        (received.last.body['announcement'] as Map)['project_label'],
        'agent-status',
      );

      final testRes = await sink.sendTestEvent();
      expect(testRes.ok, isTrue);
      expect(received.last.body['event'], 'test');
      expect(sink.status.sentCount, 3);
      expect(sink.status.lastError, isNull);

      await sink.dispose();
    });

    test('records non-2xx failure without throwing', () async {
      final client = MockClient(
        (_) async => http.Response('server error', 502),
      );
      final sink = LocalWebhookSink(
        client: client,
        debounceDuration: Duration.zero,
      );
      final res = await sink.sendTestEvent(
        overrideConfig: const LocalWebhookConfig(
          enabled: true,
          url: 'http://127.0.0.1:18765/events',
        ),
      );
      expect(res.ok, isFalse);
      expect(res.statusCode, 502);
      expect(sink.status.lastError, contains('502'));
      await sink.dispose();
    });
  });
}
