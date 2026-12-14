import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/api/mcp_live_ws_client.dart';
import 'package:qingya/data/desktop/desktop_monitor.dart';
import 'package:qingya/data/prefs/active_connection.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/history_repository.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/data/repo/quota_repository.dart';
import 'package:qingya/data/repo/release_provider.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/upgrade_repository.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/pages/devices_page.dart';
import 'package:qingya/ui/pages/mcp_gateway_page.dart';
import 'package:qingya/ui/pages/settings_page.dart';
import 'package:qingya/ui/pages/welcome_page.dart';
import 'package:qingya/ui/widgets/common/command_palette.dart';
import 'package:qingya/ui/widgets/common/glass_surface.dart';
import 'package:qingya/ui/widgets/mcp/mcp_common_widgets.dart';
import 'package:qingya/ui/widgets/mcp/mcp_settings_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SeededStatusRepository extends StatusRepository {
  _SeededStatusRepository(super.ref, StatusSnapshot initial) {
    state = initial;
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<void> softRefresh() async {}
}

class _SeededQuotaRepository extends QuotaRepository {
  _SeededQuotaRepository(super.ref);

  @override
  Future<void> refresh({bool silent = false}) async {}
}

class _SeededSessionHistoryRepository extends SessionHistoryRepository {
  _SeededSessionHistoryRepository(super.ref);

  @override
  Future<void> refresh({bool reset = false}) async {}
}

class _SeededUpgradeRepository extends UpgradeRepository {
  _SeededUpgradeRepository(super.ref);

  @override
  Future<void> syncFromServer({bool silent = false}) async {}
}

class _SeededMcpRepository extends McpGatewayRepository {
  _SeededMcpRepository(
    super.ref, {
    McpGatewayState? initial,
    this.detectedClients = const [],
  }) {
    if (initial != null) {
      state = initial;
    }
  }

  List<MCPClientSetupStatus> detectedClients;
  int detectCalls = 0;

  @override
  Future<void> ensureInitialized() async {}

  @override
  Future<void> refreshAll({
    bool silent = false,
    bool includeObservability = true,
  }) async {}

  @override
  Future<MCPMachineDetailResponse?> loadMachineDetail(
    String machineId, {
    bool silent = false,
  }) async =>
      state.machineDetails[machineId];

  @override
  Future<List<MCPClientSetupStatus>> detectConnectedLocalGatewayClients({
    String? machineId,
  }) async {
    detectCalls++;
    return detectedClients;
  }
}

class _FakeMcpLiveWsClient extends McpLiveRoutingWsClient {
  _FakeMcpLiveWsClient({
    required super.baseUrl,
    required super.apiKey,
    required super.machineId,
  });

  bool connectCalled = false;
  bool disposed = false;

  @override
  void connect() {
    connectCalled = true;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

Future<(SharedPreferences, SettingsStore)> _createStore(
  Map<String, Object> initial, {
  required bool localModeSupported,
}) async {
  SharedPreferences.setMockInitialValues(initial);
  final prefs = await SharedPreferences.getInstance();
  final store = SettingsStore(
    prefs,
    localModeSupported: localModeSupported,
    applyDesktopMonitor: (_) async {},
    applyMobileMonitor: (_) async {},
  );
  return (prefs, store);
}

DesktopMonitorStateNotifier _staticMonitorNotifier(DesktopMonitorState state) {
  return DesktopMonitorStateNotifier(
    initial: state,
    stream: const Stream<DesktopMonitorState>.empty(),
  );
}

Machine _sampleLocalMachine({String id = 'local-win-1', String name = 'Workstation-A'}) {
  return Machine(
    machineId: id,
    machineName: name,
    platform: 'windows',
    arch: 'amd64',
    version: 'v0.6.0',
    online: true,
    lastSeenAt: DateTime.now(),
  );
}

MCPMachineOverviewItem _sampleMcpMachine({
  required String id,
  required String name,
  bool online = true,
  String listenAddr = '127.0.0.1:29136',
}) {
  return MCPMachineOverviewItem(
    machineId: id,
    machineName: name,
    online: online,
    summary: MCPMachineSummary(
      enabled: true,
      state: 'running',
      listenAddr: listenAddr,
      upstreamCount: 2,
      configVersion: 3,
    ),
  );
}

void main() {
  group('WelcomePage & SetupPage dual-entry onboarding', () {
    testWidgets(
      'Desktop WelcomePage shows Local Mode as primary and enables local mode on click',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) =
            await _createStore(const {}, localModeSupported: true);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const WelcomePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('本机直接使用（免部署）'), findsOneWidget);
        expect(find.text('立即使用本机模式'), findsOneWidget);
        expect(find.text('连接远端服务端（多设备同步）'), findsOneWidget);
        expect(find.text('先用演示数据体验'), findsOneWidget);

        await tester.tap(find.text('立即使用本机模式'));
        await tester.pumpAndSettle();

        expect(store.state.connectionMode, ConnectionMode.local);
        expect(store.state.isLocalMode, isTrue);
        expect(store.state.demoMode, isFalse);
        expect(store.state.isConfigured, isTrue);
      },
    );

    testWidgets(
      'Desktop WelcomePage secondary online entry expands form and switches to online mode',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) =
            await _createStore(const {}, localModeSupported: true);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const WelcomePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('连接远端服务端（多设备同步）'));
        await tester.pumpAndSettle();

        final fields = find.byType(TextField);
        expect(fields, findsNWidgets(2));
        await tester.enterText(fields.at(0), 'https://remote.example.com');
        await tester.enterText(fields.at(1), 'secret-token-123');
        await tester.tap(find.text('保存并连接'));
        await tester.pumpAndSettle();

        expect(store.state.connectionMode, ConnectionMode.online);
        expect(store.state.baseUrl, 'https://remote.example.com');
        expect(store.state.apiKey, 'secret-token-123');
        expect(store.state.demoMode, isFalse);
      },
    );

    testWidgets(
      'Non-desktop WelcomePage hides Local Mode and keeps online form + demo button',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) =
            await _createStore(const {}, localModeSupported: false);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const WelcomePage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('本机直接使用（免部署）'), findsNothing);
        expect(find.text('立即使用本机模式'), findsNothing);
        expect(find.text('服务地址'), findsOneWidget);
        expect(find.text('访问密钥'), findsOneWidget);
        expect(find.text('保存并连接'), findsOneWidget);
        expect(find.text('先用演示数据体验'), findsOneWidget);
      },
    );

    testWidgets(
      'SetupPage switches from Local Mode to Online Mode and shows gateway reminder when clients exist',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );
        late _SeededMcpRepository mcpRepo;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider.overrideWith((ref) {
                mcpRepo = _SeededMcpRepository(
                  ref,
                  detectedClients: const [
                    MCPClientSetupStatus(
                      client: 'claude',
                      displayName: 'Claude Code',
                      configured: true,
                    ),
                  ],
                );
                return mcpRepo;
              }),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SetupPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final fields = find.byType(TextField);
        await tester.enterText(fields.at(0), 'https://cloud.example.com');
        await tester.enterText(fields.at(1), 'cloud-key');
        await tester.tap(find.text('保存并连接'));
        await tester.pumpAndSettle();

        expect(store.state.connectionMode, ConnectionMode.online);
        expect(store.state.baseUrl, 'https://cloud.example.com');
        expect(store.state.apiKey, 'cloud-key');
        expect(mcpRepo.detectCalls, 1);
        expect(find.text('建议重写 MCP 网关配置'), findsOneWidget);
        expect(find.text('前往网关页重写配置'), findsOneWidget);
      },
    );
  });

  group('MainShell & CommandPalette Local Mode adaptation', () {
    testWidgets(
      'Local Mode sidebar renames 设备 to 本机, shows 本地单机 badge, and displays calm starting state',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );
        final startingMonitor = const DesktopMonitorState(
          supported: true,
          running: true,
          statusLabel: '正在启动本地服务…',
          localServerMode: true,
          localServerReady: false,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(startingMonitor),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  const StatusSnapshot(connected: false, loading: true),
                ),
              ),
              quotaRepositoryProvider
                  .overrideWith((ref) => _SeededQuotaRepository(ref)),
              sessionHistoryRepositoryProvider
                  .overrideWith((ref) => _SeededSessionHistoryRepository(ref)),
              upgradeRepositoryProvider
                  .overrideWith((ref) => _SeededUpgradeRepository(ref)),
              mcpGatewayRepositoryProvider
                  .overrideWith((ref) => _SeededMcpRepository(ref)),
              todayOverviewUsageProvider.overrideWith(
                (ref) => TodayOverviewRepositoryStub(ref),
              ),
            ],
            child: const QingyaApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('本地单机'), findsOneWidget);
        expect(find.text('本机'), findsOneWidget);
        expect(find.text('设备'), findsNothing);
        expect(find.text('正在启动本机服务…'), findsWidgets);
        expect(find.text('服务未连接，点击重试'), findsNothing);
        expect(find.text('服务连接已断开，正在等待恢复'), findsNothing);
      },
    );

    testWidgets(
      'QingyaDisconnectBanner shows local startup error with 重试启动 button',
      (tester) async {
        var retried = false;
        const failedConn = ActiveConnection(
          mode: ConnectionMode.local,
          isReady: false,
          isStarting: false,
          error: '本地服务端口被占用',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: QingyaTheme.light(),
            home: Scaffold(
              body: QingyaDisconnectBanner(
                connected: false,
                connection: failedConn,
                onRetryLocalStart: () => retried = true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('本地服务端口被占用'), findsOneWidget);
        expect(find.text('重试启动'), findsOneWidget);
        await tester.tap(find.text('重试启动'));
        await tester.pump();
        expect(retried, isTrue);
      },
    );

    testWidgets(
      'CommandPalette in Local Mode hides 添加新设备 and shows 查看本机 & 重启本机服务',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [_sampleLocalMachine()],
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => showQingyaCommandPalette(context, ref),
                      child: const Text('打开命令面板'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开命令面板'));
        await tester.pumpAndSettle();

        expect(find.text('添加新设备'), findsNothing);
        expect(find.text('查看本机'), findsOneWidget);

        // 搜索“重启”验证本地模式文案
        await tester.enterText(find.byType(TextField), '重启');
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('重启本机服务'), findsOneWidget);
      },
    );
  });

  group('DevicesPage single-machine Local Mode', () {
    testWidgets(
      'DevicesPage in Local Mode shows waiting state before first heartbeat without 添加设备',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  const StatusSnapshot(connected: true, machines: []),
                ),
              ),
              upgradeRepositoryProvider
                  .overrideWith((ref) => _SeededUpgradeRepository(ref)),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const DevicesPage(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('本机'), findsOneWidget);
        expect(find.text('正在等待本机首次心跳…'), findsOneWidget);
        expect(find.text('添加设备'), findsNothing);
        expect(find.text('一键升级'), findsNothing);
      },
    );

    testWidgets(
      'DevicesPage in Local Mode renders local machine detail directly and hides remote-only actions',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );
        final localMachine = _sampleLocalMachine(
          id: 'local-win-1',
          name: 'My-Local-PC',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [localMachine],
                  ),
                ),
              ),
              quotaRepositoryProvider
                  .overrideWith((ref) => _SeededQuotaRepository(ref)),
              upgradeRepositoryProvider
                  .overrideWith((ref) => _SeededUpgradeRepository(ref)),
              latestReleaseProvider.overrideWith(
                (_) async => const ReleaseInfo(
                  tag: 'v9.9.9',
                  version: '9.9.9',
                ),
              ),
              deviceUsageProvider(localMachine.machineId).overrideWith(
                (_) async {
                  final now = DateTime.now();
                  return DeviceUsageSummary(
                    today: UsageSummary(
                      from: now,
                      to: now,
                      metrics: const UsageMetrics(),
                    ),
                    weekTrend: UsageBreakdown(
                      from: now,
                      to: now,
                      groupBy: 'day',
                      groups: const [],
                    ),
                    byAgent: UsageBreakdown(
                      from: now,
                      to: now,
                      groupBy: 'agent',
                      groups: const [],
                    ),
                  );
                },
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const DevicesPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(DeviceDetailPage), findsOneWidget);
        expect(find.text('本机'), findsOneWidget);
        expect(find.text('My-Local-PC'), findsOneWidget);
        expect(find.text('本机管理'), findsOneWidget);

        // 本地能力全部保留
        expect(find.text('采集设置'), findsOneWidget);
        expect(find.text('状态接入'), findsOneWidget);
        expect(find.text('重新扫描'), findsOneWidget);
        expect(find.byTooltip('重命名'), findsOneWidget);

        // 多设备与远端专属操作全部隐藏
        expect(find.text('添加设备'), findsNothing);
        expect(find.text('一键升级'), findsNothing);
        expect(find.text('检查升级'), findsNothing);
        expect(find.text('立即升级'), findsNothing);
        expect(find.text('远程升级'), findsNothing);
        expect(find.byTooltip('删除设备'), findsNothing);
      },
    );
  });

  group('McpGatewayPage & Live Routing single-machine Local Mode', () {
    testWidgets(
      'McpGatewayPage in Local Mode auto-selects local machine, hides device menu, and uses activeConnection for live WS',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {
            'connection_mode': 'local',
            'base_url': 'https://stale-online.example.com',
            'api_key': 'stale-online-key',
          },
          localModeSupported: true,
        );

        final createdClients = <_FakeMcpLiveWsClient>[];
        final localMcp = _sampleMcpMachine(
          id: 'local-win-1',
          name: 'Local-Workstation',
        );
        final otherMcp = _sampleMcpMachine(
          id: 'remote-2',
          name: 'Remote-Server',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              mcpGatewayShellVisibleProvider.overrideWith((_) => true),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-secret-48hex',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [
                      _sampleLocalMachine(
                        id: 'local-win-1',
                        name: 'Local-Workstation',
                      ),
                    ],
                  ),
                ),
              ),
              mcpLiveWsClientFactoryProvider.overrideWithValue(({
                required String baseUrl,
                required String apiKey,
                required String machineId,
              }) {
                final c = _FakeMcpLiveWsClient(
                  baseUrl: baseUrl,
                  apiKey: apiKey,
                  machineId: machineId,
                );
                createdClients.add(c);
                return c;
              }),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _SeededMcpRepository(
                  ref,
                  initial: McpGatewayState(
                    initialized: true,
                    config: const MCPConfigSnapshot(version: 1),
                    overview: MCPMachinesOverviewResponse(
                      machines: [otherMcp, localMcp],
                    ),
                    machineDetails: {
                      localMcp.machineId: MCPMachineDetailResponse(
                        machineId: localMcp.machineId,
                        machineName: localMcp.machineName,
                        online: true,
                        summary: localMcp.summary,
                        override: MCPDeviceOverride(
                          machineId: localMcp.machineId,
                        ),
                      ),
                    },
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const McpGatewayPage(managedByShell: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 隐藏顶栏多机切换器；实时路由页保持干净顶栏不堆叠服务写操作
        expect(find.byType(McpHeaderDeviceMenu), findsNothing);
        expect(find.byTooltip('切换设备'), findsNothing);
        expect(find.text('一键导入'), findsNothing);
        expect(find.text('添加服务'), findsNothing);

        // 实时路由 WS 客户端必须绑定本地回环端点与本地 machineId（绝不使用旧联机凭据）
        expect(createdClients, isNotEmpty);
        final lastWs = createdClients.last;
        expect(lastWs.baseUrl, 'http://127.0.0.1:29135');
        expect(lastWs.apiKey, 'local-secret-48hex');
        expect(lastWs.machineId, 'local-win-1');
        expect(lastWs.connectCalled, isTrue);

        // 切至「工具服务」页签后保留单机添加服务（主按钮）与一键导入能力
        final element = tester.element(find.byType(McpGatewayPage));
        ProviderScope.containerOf(element)
            .read(mcpGatewayTabProvider.notifier)
            .state = kMcpTabServices;
        await tester.pumpAndSettle();
        expect(find.byType(McpHeaderDeviceMenu), findsNothing);
        expect(find.text('添加服务'), findsOneWidget);
        expect(find.text('一键导入'), findsWidgets);
      },
    );

    testWidgets(
      'McpGatewaySettingsSection hides multi-machine picker and sync list in Local Mode',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );
        final m1 = _sampleMcpMachine(id: 'local-win-1', name: 'Local-PC');
        final m2 = _sampleMcpMachine(id: 'remote-2', name: 'Remote-Box');

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _SeededMcpRepository(
                  ref,
                  initial: McpGatewayState(
                    initialized: true,
                    config: const MCPConfigSnapshot(version: 1),
                    overview: MCPMachinesOverviewResponse(machines: [m2, m1]),
                    machineDetails: {
                      m1.machineId: MCPMachineDetailResponse(
                        machineId: m1.machineId,
                        machineName: m1.machineName,
                        online: true,
                        summary: m1.summary,
                        override: MCPDeviceOverride(machineId: m1.machineId),
                      ),
                    },
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: McpGatewaySettingsSection(),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('开启本机网关'), findsOneWidget);
        expect(find.text('当前设备'), findsNothing);
        expect(find.textContaining('全部设备同步状态'), findsNothing);
      },
    );
  });

  group('SettingsPage hot-switch, local data dir & gateway reminder', () {
    testWidgets(
      'Local Mode connection settings show local info, locked monitor toggle, and trigger openLocalDataDir & restart',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {
            'connection_mode': 'local',
            'base_url': 'https://saved-online.example.com',
            'api_key': 'saved-online-key',
          },
          localModeSupported: true,
        );

        var openDirCount = 0;
        var restartCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    statusLabel: '本机服务运行中',
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    localDataDir: r'C:\Users\demo\AppData\Local\Qingya\local',
                    localDbPath:
                        r'C:\Users\demo\AppData\Local\Qingya\local\status.db',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [
                      _sampleLocalMachine(
                        id: 'local-win-1',
                        name: 'Local-Workstation',
                      ),
                    ],
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider
                  .overrideWith((ref) => _SeededMcpRepository(ref)),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: SettingsPage(
                section: SettingsSection.connection,
                onOpenLocalDataDir: () async {
                  openDirCount++;
                  return true;
                },
                onRestartDesktopMonitor: () async {
                  restartCount++;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('本地单机'), findsOneWidget);
        expect(find.text('联机服务端'), findsOneWidget);
        expect(find.text('http://127.0.0.1:29135'), findsOneWidget);
        expect(
          find.text(r'C:\Users\demo\AppData\Local\Qingya\local\status.db'),
          findsOneWidget,
        );
        expect(find.textContaining('从代理日志自动回填'), findsOneWidget);

        await tester.tap(find.text('打开本地数据库目录'));
        await tester.pumpAndSettle();
        expect(openDirCount, 1);

        await tester.tap(find.text('重启本机服务'));
        await tester.pumpAndSettle();
        expect(restartCount, 1);

        // 本机监测开关在本地单机模式下锁定开启（不可关闭）
        await tester.drag(find.byType(ListView), const Offset(0, -300));
        await tester.pumpAndSettle();
        final monitorSwitch = tester.widget<Switch>(find.byType(Switch).first);
        expect(monitorSwitch.value, isTrue);
        expect(monitorSwitch.onChanged, isNull);
        expect(find.text('https://saved-online.example.com'), findsOneWidget);
      },
    );

    testWidgets(
      'SettingsPage hot-switches Online <-> Local immediately and shows gateway re-apply reminder when clients are connected',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {
            'connection_mode': 'online',
            'base_url': 'https://online.example.com',
            'api_key': 'online-key',
          },
          localModeSupported: true,
        );
        var navigatedToGateway = 0;

        final monitorStream = StreamController<DesktopMonitorState>.broadcast();
        addTearDown(monitorStream.close);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => DesktopMonitorStateNotifier(
                  initial: const DesktopMonitorState(
                    supported: true,
                    running: true,
                    statusLabel: '运行中',
                    machineId: 'local-win-1',
                  ),
                  stream: monitorStream.stream,
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [
                      _sampleLocalMachine(
                        id: 'local-win-1',
                        name: 'Local-Workstation',
                      ),
                    ],
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider.overrideWith(
                (ref) => _SeededMcpRepository(
                  ref,
                  detectedClients: const [
                    MCPClientSetupStatus(
                      client: 'codex',
                      displayName: 'Codex CLI',
                      configured: true,
                    ),
                  ],
                ),
              ),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: SettingsPage(
                section: SettingsSection.connection,
                onOpenGatewayAfterSwitch: () => navigatedToGateway++,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Online -> Local 热切换 + 弹窗提醒
        await tester.tap(find.text('本地单机'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(store.state.connectionMode, ConnectionMode.local);
        expect(store.state.baseUrl, 'https://online.example.com');
        expect(store.state.apiKey, 'online-key');
        expect(find.text('建议重写 MCP 网关配置'), findsOneWidget);
        expect(find.textContaining('Codex CLI'), findsOneWidget);

        // 本地服务随后就绪
        monitorStream.add(
          const DesktopMonitorState(
            supported: true,
            running: true,
            statusLabel: '本机服务运行中',
            localServerMode: true,
            localServerReady: true,
            localBaseUrl: 'http://127.0.0.1:29135',
            localApiKey: 'local-key',
            machineId: 'local-win-1',
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('前往网关页重写配置'));
        await tester.pumpAndSettle();
        expect(navigatedToGateway, 1);

        // 2. Local -> Online 热切换（已有联机凭据直接切换 + 弹窗提醒）
        await tester.tap(find.text('联机服务端'));
        await tester.pumpAndSettle();

        expect(store.state.connectionMode, ConnectionMode.online);
        expect(store.state.baseUrl, 'https://online.example.com');
        expect(find.text('建议重写 MCP 网关配置'), findsOneWidget);
        await tester.tap(find.text('稍后处理'));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'SettingsPage Local -> Online opens SetupPage when online credentials are not yet configured',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {'connection_mode': 'local'},
          localModeSupported: true,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [
                      _sampleLocalMachine(
                        id: 'local-win-1',
                        name: 'Local-Workstation',
                      ),
                    ],
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider
                  .overrideWith((ref) => _SeededMcpRepository(ref)),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SettingsPage(section: SettingsSection.connection),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('联机服务端'));
        await tester.pumpAndSettle();

        expect(find.byType(SetupPage), findsOneWidget);
        expect(find.text('联机服务端设置'), findsOneWidget);
      },
    );

    testWidgets(
      'Non-desktop SettingsPage hides 运行模式 switcher and 本地单机 option',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {
            'base_url': 'https://online.example.com',
            'api_key': 'online-key',
          },
          localModeSupported: false,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [
                      _sampleLocalMachine(
                        id: 'local-win-1',
                        name: 'Local-Workstation',
                      ),
                    ],
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider
                  .overrideWith((ref) => _SeededMcpRepository(ref)),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SettingsPage(section: SettingsSection.connection),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('运行模式'), findsNothing);
        expect(find.text('本地单机'), findsNothing);
        expect(find.text('中心服务'), findsOneWidget);
        expect(find.text('https://online.example.com'), findsOneWidget);
      },
    );

    testWidgets(
      'Switching out of Demo Mode skips gateway client detection and never shows false reminder dialog',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          tester.view.reset();
        });

        final (prefs, store) = await _createStore(
          const {
            'demo_mode': true,
            'connection_mode': 'online',
          },
          localModeSupported: true,
        );
        late _SeededMcpRepository mcpRepo;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPrefsProvider.overrideWithValue(prefs),
              settingsProvider.overrideWith((_) => store),
              desktopMonitorStateProvider.overrideWith(
                (_) => _staticMonitorNotifier(
                  const DesktopMonitorState(
                    supported: true,
                    running: true,
                    statusLabel: '本机服务运行中',
                    localServerMode: true,
                    localServerReady: true,
                    localBaseUrl: 'http://127.0.0.1:29135',
                    localApiKey: 'local-key',
                    machineId: 'local-win-1',
                  ),
                ),
              ),
              statusRepositoryProvider.overrideWith(
                (ref) => _SeededStatusRepository(
                  ref,
                  StatusSnapshot(
                    connected: true,
                    machines: [
                      _sampleLocalMachine(
                        id: 'local-win-1',
                        name: 'Local-Workstation',
                      ),
                    ],
                  ),
                ),
              ),
              mcpGatewayRepositoryProvider.overrideWith((ref) {
                mcpRepo = _SeededMcpRepository(
                  ref,
                  detectedClients: const [
                    MCPClientSetupStatus(
                      client: 'claude-code',
                      displayName: 'Claude Code',
                      configured: true,
                    ),
                  ],
                );
                return mcpRepo;
              }),
            ],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: const SettingsPage(section: SettingsSection.connection),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('本地单机'));
        await tester.pumpAndSettle();

        expect(store.state.demoMode, isFalse);
        expect(store.state.connectionMode, ConnectionMode.local);
        expect(mcpRepo.detectCalls, 0);
        expect(find.text('建议重写 MCP 网关配置'), findsNothing);
      },
    );
  });
}

class TodayOverviewRepositoryStub extends TodayOverviewRepository {
  TodayOverviewRepositoryStub(super.ref) {
    final now = DateTime.now();
    state = AsyncData(
      TodayOverviewUsage(
        summary: UsageSummary(from: now, to: now, metrics: const UsageMetrics()),
        hourlyTrend: UsageBreakdown(
          from: now,
          to: now,
          groupBy: 'hour',
          groups: const [],
        ),
        hourlyByAgent: UsageBreakdown(
          from: now,
          to: now,
          groupBy: 'agent',
          groups: const [],
        ),
      ),
    );
  }

  @override
  Future<void> refresh({bool silent = false}) async {}
}
