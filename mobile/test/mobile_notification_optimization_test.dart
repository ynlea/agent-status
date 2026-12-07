import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/monitor/monitor_bridge.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/session_detail_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const monitorChannel = MethodChannel('qingya/monitor');

  setUp(() {
    MonitorBridge.resetForTest();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(monitorChannel, null);
    MonitorBridge.resetForTest();
  });

  test('MobileNotificationTarget parses valid maps and rejects incomplete ones',
      () {
    final camel = MobileNotificationTarget.fromMap({
      'machineId': 'dev-1',
      'agent': 'claude',
      'sessionId': 'sess-42',
    });
    expect(camel, isNotNull);
    expect(camel!.machineId, 'dev-1');
    expect(camel.agent, 'claude');
    expect(camel.sessionId, 'sess-42');

    final snake = MobileNotificationTarget.fromMap({
      'machine_id': 'dev-2',
      'agent': 'codex',
      'session_id': 'sess-99',
    });
    expect(snake, isNotNull);
    expect(snake!.machineId, 'dev-2');

    expect(
      MobileNotificationTarget.fromMap({
        'machineId': 'dev-1',
        'agent': '',
        'sessionId': 'sess-42',
      }),
      isNull,
    );
    expect(MobileNotificationTarget.fromMap(null), isNull);
  });

  test('MonitorBridge syncs permissions, test notify, settings intents and taps',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    MonitorBridge.debugOverrideAndroid = true;

    final calls = <String>[];
    var testOk = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(monitorChannel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'syncAndStart':
          return {
            'ok': true,
            'started': true,
            'notificationPermission': true,
            'ignoringBatteryOptimizations': false,
          };
        case 'status':
          return {
            'configured': true,
            'notificationPermission': true,
            'ignoringBatteryOptimizations': true,
          };
        case 'sendTestNotification':
          return testOk
              ? {'ok': true}
              : {'ok': false, 'error': '请先授予系统通知权限后再试'};
        case 'openNotificationSettings':
        case 'openBatteryOptimizationSettings':
          return true;
        case 'consumePendingNotification':
          return {
            'machineId': 'thinkpad',
            'agent': 'claude',
            'sessionId': 'sess-cold',
          };
        default:
          return null;
      }
    });

    await MonitorBridge.apply(
      const AppSettings(
        baseUrl: 'https://status.example.com',
        apiKey: 'secret-key',
      ),
    );
    expect(MonitorBridge.notificationPermissionGranted, isTrue);
    expect(MonitorBridge.ignoringBatteryOptimizations, isFalse);

    await MonitorBridge.status();
    expect(MonitorBridge.ignoringBatteryOptimizations, isTrue);

    final okRes = await MonitorBridge.sendTestNotification();
    expect(okRes.ok, isTrue);

    testOk = false;
    final errRes = await MonitorBridge.sendTestNotification();
    expect(errRes.ok, isFalse);
    expect(errRes.error, contains('通知权限'));

    expect(await MonitorBridge.openNotificationSettings(), isTrue);
    expect(await MonitorBridge.openBatteryOptimizationSettings(), isTrue);

    final cold = await MonitorBridge.initNotificationTapListener();
    expect(cold, isNotNull);
    expect(cold!.sessionId, 'sess-cold');

    final warmFuture = MonitorBridge.notificationTaps.first;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      monitorChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('openNotificationSession', {
          'machineId': 'thinkpad',
          'agent': 'codex',
          'sessionId': 'sess-warm',
        }),
      ),
      (_) {},
    );
    final warm = await warmFuture;
    expect(warm.agent, 'codex');
    expect(warm.sessionId, 'sess-warm');
    expect(
      calls,
      containsAll([
        'syncAndStart',
        'status',
        'sendTestNotification',
        'openNotificationSettings',
        'openBatteryOptimizationSettings',
        'consumePendingNotification',
      ]),
    );
  });

  testWidgets('Mobile notification tap navigates directly to session detail',
      (tester) async {
    SharedPreferences.setMockInitialValues({'demo_mode': true});
    final prefs = await SharedPreferences.getInstance();

    final container = ProviderContainer(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const QingyaApp(),
      ),
    );
    await tester.pumpAndSettle();

    MonitorBridge.emitNotificationTapForTest(
      const MobileNotificationTarget(
        machineId: 'demo-mbp',
        agent: 'claude',
        sessionId: 'sess-demo-1',
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    final detailFinder = find.byType(SessionDetailPage);
    expect(detailFinder, findsOneWidget);
    final detail = tester.widget<SessionDetailPage>(detailFinder);
    expect(detail.machineId, 'demo-mbp');
    expect(detail.agent, 'claude');
    expect(detail.sessionId, 'sess-demo-1');
  });

  testWidgets(
      'SettingsPage renders mobile test notification and keep-alive controls on Android',
      (tester) async {
    MonitorBridge.debugOverrideAndroid = true;
    final calls = <String>[];
    var batteryIgnored = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(monitorChannel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'syncAndStart':
          return {
            'ok': true,
            'started': true,
            'notificationPermission': true,
            'ignoringBatteryOptimizations': batteryIgnored,
          };
        case 'status':
          return {
            'configured': true,
            'notificationPermission': true,
            'ignoringBatteryOptimizations': batteryIgnored,
          };
        case 'sendTestNotification':
          return {'ok': true};
        case 'openNotificationSettings':
        case 'openBatteryOptimizationSettings':
          return true;
        default:
          return null;
      }
    });

    SharedPreferences.setMockInitialValues({
      'base_url': 'https://status.example.com',
      'api_key': 'secret-key',
      'demo_mode': false,
    });
    final prefs = await SharedPreferences.getInstance();

    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: QingyaTheme.light(),
          home: const SettingsPage(section: SettingsSection.notifications),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final scrollable = find.byType(Scrollable).first;
    final testRow = find.text('发送测试通知');
    await tester.scrollUntilVisible(testRow, 200, scrollable: scrollable);
    expect(testRow, findsOneWidget);
    expect(find.text('系统通知设置'), findsOneWidget);
    expect(find.text('已授权'), findsOneWidget);

    final batteryRow = find.text('电池后台保活');
    await tester.scrollUntilVisible(batteryRow, 200, scrollable: scrollable);
    expect(batteryRow, findsOneWidget);
    expect(find.text('建议设为无限制'), findsOneWidget);

    await tester.tap(find.text('发送测试通知'));
    await tester.pumpAndSettle();
    expect(calls, contains('sendTestNotification'));
    expect(find.textContaining('已发送测试通知'), findsOneWidget);

    await tester.tap(find.text('系统通知设置'));
    await tester.pump();
    expect(calls, contains('openNotificationSettings'));

    batteryIgnored = true;
    await tester.tap(batteryRow);
    await tester.pump();
    expect(calls, contains('openBatteryOptimizationSettings'));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('已放行'), findsOneWidget);
  });
}
