import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/desktop_notification_models.dart';
import 'package:qingya/data/desktop/desktop_notifier_controller.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

Session _session({
  required String id,
  required SessionState state,
  String machineId = 'm1',
  String? machineName = 'Workstation',
  String agent = 'claude',
  String message = '处理任务',
  String parentSessionId = '',
  String cwd = '/home/dev/agent-status',
}) {
  return Session(
    machineId: machineId,
    machineName: machineName,
    agent: agent,
    sessionId: id,
    parentSessionId: parentSessionId,
    displayName: id,
    cwd: cwd,
    state: state,
    message: message,
  );
}

class _FakeStatusRepository extends StatusRepository {
  _FakeStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  void push(StatusSnapshot next) {
    state = next;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DesktopNotifyChannel settings persistence & migration', () {
    test('fresh prefs default to island enabled + island notify channel',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = SettingsStore(prefs);

      expect(store.state.islandEnabled, isTrue);
      expect(store.state.desktopNotifyChannel, DesktopNotifyChannel.island);
    });

    test('legacy island_enabled=false migrates to native notify channel',
        () async {
      SharedPreferences.setMockInitialValues({'island_enabled': false});
      final prefs = await SharedPreferences.getInstance();
      final store = SettingsStore(prefs);

      expect(store.state.islandEnabled, isFalse);
      expect(store.state.desktopNotifyChannel, DesktopNotifyChannel.native);
    });

    test('coexistence (islandEnabled=true + native) persists across reloads',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = SettingsStore(prefs);

      await store.save(
        store.state.copyWith(
          islandEnabled: true,
          desktopNotifyChannel: DesktopNotifyChannel.native,
        ),
      );

      final reloaded = SettingsStore(prefs);
      expect(reloaded.state.islandEnabled, isTrue);
      expect(reloaded.state.desktopNotifyChannel, DesktopNotifyChannel.native);
    });
  });

  group('DesktopNotificationPlanner', () {
    const nativeSettings = AppSettings(
      notifyEnabled: true,
      notifyConfirmLevel: NotificationLevel.alert,
      notifyWorkingLevel: NotificationLevel.silent,
      notifyDoneLevel: NotificationLevel.alert,
      notifyMuteInForeground: true,
      islandEnabled: true,
      desktopNotifyChannel: DesktopNotifyChannel.native,
    );

    test('returns empty when channel is island (mutual exclusion)', () {
      final items = DesktopNotificationPlanner.diffNotifications(
        previous: const [],
        next: [_session(id: 's1', state: SessionState.confirm)],
        settings: nativeSettings.copyWith(
          desktopNotifyChannel: DesktopNotifyChannel.island,
        ),
        isMainWindowForeground: false,
      );
      expect(items, isEmpty);
    });

    test('coexists with islandEnabled=true and maps alert vs silent levels',
        () {
      final prev = [
        _session(id: 'stay', state: SessionState.working),
      ];
      final next = [
        _session(id: 'stay', state: SessionState.working),
        _session(id: 'work', state: SessionState.working, message: '运行测试'),
        _session(id: 'done', state: SessionState.done, message: '构建完成'),
        _session(id: 'ask', state: SessionState.confirm, message: '等待确认'),
        _session(
          id: 'sub',
          parentSessionId: 'work',
          state: SessionState.confirm,
        ),
      ];

      final items = DesktopNotificationPlanner.diffNotifications(
        previous: prev,
        next: next,
        settings: nativeSettings,
        isMainWindowForeground: false,
      );

      expect(
        items.map((e) => (e.state, e.silent)).toList(),
        [
          (SessionState.confirm, false),
          (SessionState.done, false),
          (SessionState.working, true),
        ],
      );
      expect(items.first.title, '轻芽 · 需确认');
      expect(items.first.body, '等待确认');
      expect(items.first.attribution, 'Workstation · Claude · agent-status');
      for (final item in items) {
        expect(item.tag.length, lessThanOrEqualTo(16));
        expect(item.group.length, lessThanOrEqualTo(16));
      }
    });

    test('respects foreground mute toggle', () {
      final muted = DesktopNotificationPlanner.diffNotifications(
        previous: const [],
        next: [_session(id: 's1', state: SessionState.confirm)],
        settings: nativeSettings.copyWith(notifyMuteInForeground: true),
        isMainWindowForeground: true,
      );
      expect(muted, isEmpty);

      final allowed = DesktopNotificationPlanner.diffNotifications(
        previous: const [],
        next: [_session(id: 's1', state: SessionState.confirm)],
        settings: nativeSettings.copyWith(notifyMuteInForeground: false),
        isMainWindowForeground: true,
      );
      expect(allowed, hasLength(1));
    });

    test('respects muted machines, muted agents, and quiet hours', () {
      final dndSettings = nativeSettings.copyWith(
        notifyMutedMachines: const ['m-muted'],
        notifyMutedAgents: const ['codex'],
        notifyDndEnabled: true,
        notifyDndStartMinute: 23 * 60,
        notifyDndEndMinute: 8 * 60,
        notifyDndAllowConfirm: true,
      );

      final items = DesktopNotificationPlanner.diffNotifications(
        previous: const [],
        next: [
          _session(
            id: 'muted-machine',
            machineId: 'm-muted',
            state: SessionState.confirm,
          ),
          _session(
            id: 'muted-agent',
            agent: 'Codex',
            state: SessionState.confirm,
          ),
          _session(id: 'dnd-done', state: SessionState.done),
          _session(id: 'dnd-confirm', state: SessionState.confirm),
        ],
        settings: dndSettings,
        isMainWindowForeground: false,
        now: DateTime(2026, 12, 7, 23, 30),
      );

      expect(items, hasLength(1));
      expect(items.single.state, SessionState.confirm);
    });

    test('same session produces stable replacement tag across state changes',
        () {
      final first = DesktopNotificationPlanner.fromSession(
        _session(id: 'abc', state: SessionState.working),
        silent: true,
      );
      final second = DesktopNotificationPlanner.fromSession(
        _session(id: 'abc', state: SessionState.done),
        silent: false,
      );
      expect(first.tag, second.tag);
      expect(first.tag.length, 10);
    });
  });

  group('DesktopNotificationActivation payload codec', () {
    test('round-trips session identifiers containing special characters', () {
      final raw = DesktopNotificationActivation.encodeSessionPayload(
        machineId: 'mac|01/研发',
        agent: 'claude code',
        sessionId: 'sess|42?x=1',
      );
      final parsed = DesktopNotificationActivation.parse(raw);

      expect(parsed.hasSession, isTrue);
      expect(parsed.isTest, isFalse);
      expect(parsed.machineId, 'mac|01/研发');
      expect(parsed.agent, 'claude code');
      expect(parsed.sessionId, 'sess|42?x=1');
    });

    test('parses test and malformed payloads safely', () {
      final testAct = DesktopNotificationActivation.parse('test');
      expect(testAct.isTest, isTrue);
      expect(testAct.hasSession, isFalse);

      final malformed = DesktopNotificationActivation.parse('session|%ZZ|a|b');
      expect(malformed.hasSession, isFalse);
    });
  });

  group('DesktopNotifierController lifecycle', () {
    test('seeds cold-start baseline, enriches machine names, and prevents switch burst',
        () async {
      SharedPreferences.setMockInitialValues({
        'desktop_notify_channel': 'native',
        'island_enabled': true,
      });
      final prefs = await SharedPreferences.getInstance();
      final sent = <DesktopNotificationItem>[];
      var foreground = false;

      late _FakeStatusRepository fakeRepo;
      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          statusRepositoryProvider.overrideWith((ref) {
            fakeRepo = _FakeStatusRepository(
              ref,
              const StatusSnapshot(connected: false, sessions: []),
            );
            return fakeRepo;
          }),
          desktopNotifierControllerProvider.overrideWith((ref) {
            final ctrl = DesktopNotifierController(
              ref,
              isDesktop: true,
              isMainWindowForeground: () => foreground,
              sendNotification: (item) async {
                sent.add(item);
                return const DesktopNotifyResult.success();
              },
            );
            ref.onDispose(ctrl.dispose);
            return ctrl;
          }),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(desktopNotifierControllerProvider);

      // 1. Cold start first connected snapshot: baseline only, no burst.
      final machine = const Machine(
        machineId: 'm1',
        machineName: '主开发机',
        platform: 'windows',
        online: true,
      );
      fakeRepo.push(
        StatusSnapshot(
          connected: true,
          machines: [machine],
          sessions: [
            _session(
              id: 'existing',
              machineId: 'm1',
              machineName: null,
              state: SessionState.confirm,
            ),
          ],
        ),
      );
      expect(sent, isEmpty);

      // 2. Subsequent state transition fires notification with enriched machine name.
      fakeRepo.push(
        StatusSnapshot(
          connected: true,
          machines: [machine],
          sessions: [
            _session(
              id: 'existing',
              machineId: 'm1',
              machineName: null,
              state: SessionState.confirm,
            ),
            _session(
              id: 'fresh',
              machineId: 'm1',
              machineName: null,
              state: SessionState.done,
              message: '单测全部通过',
            ),
          ],
        ),
      );
      expect(sent, hasLength(1));
      expect(sent.single.title, '轻芽 · 已完成');
      expect(sent.single.attribution, contains('主开发机'));
      expect(sent.single.silent, isFalse);

      // 3. Switch to island, add new session while on island, switch back to native:
      //    must NOT burst the session that arrived while on island.
      final store = container.read(settingsProvider.notifier);
      await store.save(
        store.state.copyWith(desktopNotifyChannel: DesktopNotifyChannel.island),
      );
      fakeRepo.push(
        StatusSnapshot(
          connected: true,
          machines: [machine],
          sessions: [
            _session(
              id: 'existing',
              machineId: 'm1',
              machineName: null,
              state: SessionState.confirm,
            ),
            _session(
              id: 'fresh',
              machineId: 'm1',
              machineName: null,
              state: SessionState.done,
            ),
            _session(
              id: 'during-island',
              machineId: 'm1',
              machineName: null,
              state: SessionState.confirm,
            ),
          ],
        ),
      );
      expect(sent, hasLength(1));

      await store.save(
        store.state.copyWith(desktopNotifyChannel: DesktopNotifyChannel.native),
      );
      // Same snapshot emitted again after switching back must not re-fire.
      fakeRepo.push(
        StatusSnapshot(
          connected: true,
          machines: [machine],
          sessions: [
            _session(
              id: 'existing',
              machineId: 'm1',
              machineName: null,
              state: SessionState.confirm,
            ),
            _session(
              id: 'fresh',
              machineId: 'm1',
              machineName: null,
              state: SessionState.done,
            ),
            _session(
              id: 'during-island',
              machineId: 'm1',
              machineName: null,
              state: SessionState.confirm,
            ),
          ],
        ),
      );
      expect(sent, hasLength(1));

      // 4. Foreground mute stops popup while main window is focused.
      foreground = true;
      fakeRepo.push(
        StatusSnapshot(
          connected: true,
          machines: [machine],
          sessions: [
            _session(
              id: 'during-island',
              machineId: 'm1',
              machineName: null,
              state: SessionState.done,
            ),
          ],
        ),
      );
      expect(sent, hasLength(1));

      // 5. Explicit test notification always dispatches.
      final res = await ctrl.sendTestNotification();
      expect(res.ok, isTrue);
      expect(sent, hasLength(2));
      expect(sent.last.payload, 'test');
    });
  });

  group('SettingsPage desktop notification UI', () {
    testWidgets(
      'supports coexistence mode, native controls, and disabled-island warning',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        SharedPreferences.setMockInitialValues({
          'demo_mode': true,
          'island_enabled': true,
          'desktop_notify_channel': 'island',
        });
        final prefs = await SharedPreferences.getInstance();

        tester.view.physicalSize = const Size(1280, 1400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SettingsPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 桌面端设置页同样采用二级收纳：先展示分组入口，再按需进入子页
        expect(find.text('连接与服务'), findsOneWidget);
        expect(find.text('MCP 网关'), findsOneWidget);
        expect(find.text('通知提醒'), findsOneWidget);
        expect(find.text('外观与显示'), findsOneWidget);
        expect(find.text('关于与更新'), findsOneWidget);

        // 进入「通知提醒」二级子页验证桌面提醒方式与系统通知切换
        await tester.tap(find.text('通知提醒'));
        await tester.pumpAndSettle();

        expect(find.text('桌面提醒方式'), findsOneWidget);
        expect(find.text('应用在前台时不弹窗'), findsNothing);
        expect(find.text('发送测试通知'), findsNothing);

        // Switch notification channel to native while keeping island enabled.
        await tester.tap(find.text('系统通知'));
        await tester.pumpAndSettle();

        expect(find.text('应用在前台时不弹窗'), findsOneWidget);
        expect(find.text('发送测试通知'), findsOneWidget);

        // Switch back to island, then go to 外观与显示 to disable island.
        await tester.tap(find.text('灵动岛'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('外观与显示'));
        await tester.pumpAndSettle();
        expect(find.text('启用顶栏灵动岛'), findsOneWidget);
        final islandSwitch = find.descendant(
          of: find.ancestor(
            of: find.text('启用顶栏灵动岛'),
            matching: find.byType(Row),
          ),
          matching: find.byType(Switch),
        );
        await tester.tap(islandSwitch);
        await tester.pumpAndSettle();

        // 返回主页后切回「通知提醒」验证灵动岛已关闭告警与一键切换为系统通知
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('通知提醒'));
        await tester.pumpAndSettle();

        expect(find.text('顶栏灵动岛已关闭，当前不会弹出岛上播报'), findsOneWidget);
        expect(find.text('切换为系统通知'), findsOneWidget);

        // Quick-switch action recovers native notifications while staying tray-only.
        await tester.tap(find.text('切换为系统通知'));
        await tester.pumpAndSettle();
        expect(find.text('顶栏灵动岛已关闭，当前不会弹出岛上播报'), findsNothing);

        // 返回主页进入「连接与服务」验证桌面驻留状态已变为「托盘与系统通知」
        await tester.tap(find.byTooltip('返回'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('连接与服务'));
        await tester.pumpAndSettle();
        expect(find.text('托盘与系统通知'), findsOneWidget);
      },
    );
  });
}
