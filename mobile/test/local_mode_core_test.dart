import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/desktop/desktop_monitor_io.dart';
import 'package:qingya/data/prefs/active_connection.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/data/repo/release_provider.dart';
import 'package:qingya/data/repo/session_history_repository.dart';
import 'package:qingya/data/repo/sprout_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/upgrade_repository.dart';
import 'package:qingya/data/repo/usage_cache.dart';
import 'package:qingya/data/repo/usage_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/domain/sprout_garden.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingUpgradeClient extends RestClient {
  _RecordingUpgradeClient({required super.baseUrl, required super.apiKey});

  int fetchCommandsCalls = 0;

  @override
  Future<List<MachineCommand>> fetchCommands({
    String? machineId,
    String? type,
    bool activeOnly = false,
    int recentSec = 900,
    int limit = 50,
  }) async {
    fetchCommandsCalls++;
    return const [];
  }
}

class _NoopStatusRepository extends StatusRepository {
  _NoopStatusRepository(super.ref);

  @override
  Future<void> refresh() async {}

  @override
  Future<void> softRefresh() async {}
}

class _ControlledMcpRepository extends McpGatewayRepository {
  _ControlledMcpRepository(this._testRef) : super(_testRef);

  final Ref _testRef;
  int refreshAllCalls = 0;

  @override
  Future<void> refreshAll({
    bool silent = false,
    bool includeObservability = true,
  }) async {
    refreshAllCalls++;
    final conn = _testRef.read(activeConnectionProvider);
    if (!conn.canRequestApi && !conn.demoMode) {
      state = McpGatewayState(
        loading: conn.isLocalMode && conn.isStarting,
        initialized: !(conn.isLocalMode && conn.isStarting),
      );
      return;
    }
    state = state.copyWith(
      loading: false,
      initialized: true,
      config: MCPConfigSnapshot(version: refreshAllCalls),
    );
  }

  void seedState(McpGatewayState next) {
    state = next;
  }
}

class _ControlledSessionHistoryClient extends RestClient {
  _ControlledSessionHistoryClient({
    required super.baseUrl,
    required super.apiKey,
    required this.onFetch,
  });

  final Future<SessionHistoryPage> Function(String baseUrl) onFetch;

  @override
  Future<SessionHistoryPage> fetchSessionHistory({
    String? query,
    String? machineId,
    String? agent,
    DateTime? from,
    DateTime? to,
    String sort = 'last_at',
    bool rollupSubagents = true,
    int limit = 30,
    int offset = 0,
  }) =>
      onFetch(baseUrl);
}

class _ControlledSproutClient extends RestClient {
  _ControlledSproutClient({
    required super.baseUrl,
    required super.apiKey,
    required this.onFetch,
  });

  final Future<SproutGardenSnapshot> Function(String baseUrl) onFetch;

  @override
  Future<SproutGardenSnapshot> fetchSproutGarden({int days = 90}) =>
      onFetch(baseUrl);
}

class _ControlledUsageClient extends RestClient {
  _ControlledUsageClient({
    required super.baseUrl,
    required super.apiKey,
    required this.onFetchSummary,
  });

  final Future<UsageSummary> Function(String baseUrl) onFetchSummary;

  @override
  Future<UsageSummary> fetchUsageSummary({
    required DateTime from,
    required DateTime to,
    String? machineId,
    String? agent,
    String? model,
  }) =>
      onFetchSummary(baseUrl);

  @override
  Future<UsageBreakdown> fetchUsageBreakdown({
    required DateTime from,
    required DateTime to,
    String groupBy = 'model',
    String? machineId,
    String? agent,
    String? model,
  }) async =>
      UsageBreakdown(from: from, to: to, groupBy: groupBy, groups: const []);
}

SproutGardenSnapshot _sampleSproutGarden(String today, int totalBlooms) {
  return SproutGardenSnapshot.fromJson({
    'today': today,
    'window_days': 90,
    'summary': {
      'total_blooms': totalBlooms,
      'total_active_days': totalBlooms,
      'total_score': totalBlooms * 300,
      'current_streak': 1,
      'longest_streak': 1,
      'best_day_score': 300,
      'best_day': today,
      'tree_level': 1,
      'tree_title': '新芽',
      'next_level_blooms': 10,
    },
    'profile': {
      'equipped_pot': 'terracotta',
      'since_day': today,
      'updated_at': '${today}T00:00:00Z',
    },
    'lottery': {
      'version': 2,
      'pity_threshold': 10,
      'pity_progress': 0,
      'today_draw_available': false,
      'today_drawn': false,
    },
    'days': const [],
  });
}

void main() {
  group('ConnectionMode & AppSettings', () {
    test('ConnectionMode storage serialization defaults safely to online', () {
      expect(ConnectionMode.online.storageValue, 'online');
      expect(ConnectionMode.local.storageValue, 'local');
      expect(ConnectionMode.fromStorage(null), ConnectionMode.online);
      expect(ConnectionMode.fromStorage(''), ConnectionMode.online);
      expect(ConnectionMode.fromStorage('online'), ConnectionMode.online);
      expect(ConnectionMode.fromStorage('ONLINE'), ConnectionMode.online);
      expect(ConnectionMode.fromStorage('unknown'), ConnectionMode.online);
      expect(ConnectionMode.fromStorage('local'), ConnectionMode.local);
      expect(ConnectionMode.fromStorage('  LoCaL '), ConnectionMode.local);
    });

    test('AppSettings getters handle online, local, demo and preserve online creds', () {
      const empty = AppSettings();
      expect(empty.connectionMode, ConnectionMode.online);
      expect(empty.isOnlineMode, isTrue);
      expect(empty.isLocalMode, isFalse);
      expect(empty.hasOnlineCredentials, isFalse);
      expect(empty.isConfigured, isFalse);

      final online = empty.copyWith(
        baseUrl: 'https://status.example.com',
        apiKey: 'online-secret-key',
      );
      expect(online.isOnlineMode, isTrue);
      expect(online.isLocalMode, isFalse);
      expect(online.hasOnlineCredentials, isTrue);
      expect(online.isConfigured, isTrue);

      // 切换到本地模式时必须保留在线模式凭据，且即使无在线凭据也视为已配置。
      final localWithSavedOnline = online.copyWith(
        connectionMode: ConnectionMode.local,
      );
      expect(localWithSavedOnline.isLocalMode, isTrue);
      expect(localWithSavedOnline.isOnlineMode, isFalse);
      expect(localWithSavedOnline.baseUrl, 'https://status.example.com');
      expect(localWithSavedOnline.apiKey, 'online-secret-key');
      expect(localWithSavedOnline.hasOnlineCredentials, isTrue);
      expect(localWithSavedOnline.isConfigured, isTrue);

      const pureLocal = AppSettings(connectionMode: ConnectionMode.local);
      expect(pureLocal.isLocalMode, isTrue);
      expect(pureLocal.hasOnlineCredentials, isFalse);
      expect(pureLocal.isConfigured, isTrue);

      final demo = localWithSavedOnline.copyWith(demoMode: true);
      expect(demo.isLocalMode, isFalse);
      expect(demo.isOnlineMode, isFalse);
      expect(demo.isConfigured, isTrue);
    });
  });

  group('SettingsStore migration & mode switching', () {
    test('legacy prefs without connection_mode stay seamlessly on online mode', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://legacy.example.com',
        'api_key': 'legacy-key',
        'demo_mode': false,
        'desktop_monitor_enabled': true,
      });
      final prefs = await SharedPreferences.getInstance();
      final desktopApplied = <AppSettings>[];
      final mobileApplied = <AppSettings>[];

      final store = SettingsStore(
        prefs,
        localModeSupported: true,
        applyDesktopMonitor: (s) async => desktopApplied.add(s),
        applyMobileMonitor: (s) async => mobileApplied.add(s),
      );

      expect(store.state.connectionMode, ConnectionMode.online);
      expect(store.state.isOnlineMode, isTrue);
      expect(store.state.baseUrl, 'https://legacy.example.com');
      expect(store.state.apiKey, 'legacy-key');
      expect(desktopApplied.length, 1);
      expect(mobileApplied.length, 1);
    });

    test('enableLocalMode and switchToOnlineMode persist mode and preserve online credentials', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://cloud.example.com',
        'api_key': 'cloud-key',
        'demo_mode': false,
      });
      final prefs = await SharedPreferences.getInstance();
      final desktopApplied = <AppSettings>[];
      final mobileApplied = <AppSettings>[];

      final store = SettingsStore(
        prefs,
        localModeSupported: true,
        applyDesktopMonitor: (s) async => desktopApplied.add(s),
        applyMobileMonitor: (s) async => mobileApplied.add(s),
      );

      await store.enableLocalMode();
      expect(store.state.connectionMode, ConnectionMode.local);
      expect(store.state.isLocalMode, isTrue);
      expect(store.state.demoMode, isFalse);
      expect(store.state.baseUrl, 'https://cloud.example.com');
      expect(store.state.apiKey, 'cloud-key');
      expect(prefs.getString('connection_mode'), 'local');
      expect(desktopApplied.last.connectionMode, ConnectionMode.local);
      expect(mobileApplied.last.connectionMode, ConnectionMode.local);

      // 不传参数切回在线模式时，沿用已保存的在线凭据。
      await store.switchToOnlineMode();
      expect(store.state.connectionMode, ConnectionMode.online);
      expect(store.state.isOnlineMode, isTrue);
      expect(store.state.baseUrl, 'https://cloud.example.com');
      expect(store.state.apiKey, 'cloud-key');
      expect(prefs.getString('connection_mode'), 'online');

      // 传入新凭据切回在线模式时，裁剪空白并落盘更新。
      await store.enableLocalMode();
      await store.switchToOnlineMode(
        baseUrl: '  https://next.example.com  ',
        apiKey: '  next-key  ',
      );
      expect(store.state.connectionMode, ConnectionMode.online);
      expect(store.state.baseUrl, 'https://next.example.com');
      expect(store.state.apiKey, 'next-key');
      expect(prefs.getString('base_url'), 'https://next.example.com');
      expect(prefs.getString('api_key'), 'next-key');
    });

    test('non-desktop platforms coerce stored local mode to online and block enableLocalMode', () async {
      SharedPreferences.setMockInitialValues({
        'connection_mode': 'local',
        'base_url': 'https://mobile.example.com',
        'api_key': 'mobile-key',
      });
      final prefs = await SharedPreferences.getInstance();

      final store = SettingsStore(
        prefs,
        localModeSupported: false,
        applyDesktopMonitor: (_) async {},
        applyMobileMonitor: (_) async {},
      );

      expect(store.state.connectionMode, ConnectionMode.online);
      expect(store.state.isLocalMode, isFalse);

      await store.enableLocalMode();
      expect(store.state.connectionMode, ConnectionMode.online);

      await store.save(
        store.state.copyWith(connectionMode: ConnectionMode.local),
      );
      expect(store.state.connectionMode, ConnectionMode.online);
    });
  });

  group('DesktopMonitorController local server config & ready file', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('local_mode_core_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('resolveLocalDataDirFor resolves isolated Windows and Linux paths', () {
      expect(
        DesktopMonitorController.resolveLocalDataDirFor(
          isWindows: true,
          environment: {'LOCALAPPDATA': r'C:\Users\Alice\AppData\Local'},
          pathSeparator: r'\',
        ),
        r'C:\Users\Alice\AppData\Local\Qingya\local',
      );
      expect(
        DesktopMonitorController.resolveLocalDataDirFor(
          isWindows: true,
          environment: {'USERPROFILE': r'C:\Users\Alice'},
          pathSeparator: r'\',
        ),
        r'C:\Users\Alice\AppData\Local\Qingya\local',
      );
      expect(
        DesktopMonitorController.resolveLocalDataDirFor(
          isWindows: false,
          environment: {
            'XDG_DATA_HOME': '/custom/data',
            'HOME': '/home/alice',
          },
          pathSeparator: '/',
        ),
        '/custom/data/qingya/local',
      );
      expect(
        DesktopMonitorController.resolveLocalDataDirFor(
          isWindows: false,
          environment: {
            'XDG_DATA_HOME': '   ',
            'HOME': '/home/alice',
          },
          pathSeparator: '/',
        ),
        '/home/alice/.local/share/qingya/local',
      );
    });

    test('ensureLocalSecretAt generates once, persists 48-hex secret, and enforces 0600 on Unix', () async {
      final localDir = '${tempDir.path}/local';
      final first = await DesktopMonitorController.ensureLocalSecretAt(localDir);
      expect(first, matches(RegExp(r'^[0-9a-f]{48}$')));

      final second = await DesktopMonitorController.ensureLocalSecretAt(localDir);
      expect(second, first);

      final secretFile = File('$localDir/local-secret.key');
      expect(await secretFile.exists(), isTrue);
      if (!Platform.isWindows) {
        final stat = await secretFile.stat();
        expect(stat.mode & 0x1ff, 0x180); // 0600
      }
    });

    test('syncLocalConfigAt writes fully isolated local-monitor.json and builds exact args', () async {
      final localDir = '${tempDir.path}/isolated-local';
      final secret = await DesktopMonitorController.ensureLocalSecretAt(localDir);
      final synced = await DesktopMonitorController.syncLocalConfigAt(
        localDir: localDir,
        localSecret: secret,
        platform: 'linux',
        defaultHostName: 'dev-workstation',
      );

      expect(synced.path, '$localDir/local-monitor.json');
      expect(synced.dbPath, '$localDir/agent-status-local.db');
      expect(synced.readyFilePath, '$localDir/local-server.ready.json');
      expect(synced.machineId, 'dev-workstation');

      final doc = jsonDecode(await File(synced.path).readAsString())
          as Map<String, dynamic>;
      expect(doc['server_url'], '');
      expect(doc['key'], secret);
      expect(doc['machine_id'], 'dev-workstation');
      expect(doc['machine_name'], 'dev-workstation');
      expect(doc['platform'], 'linux');
      expect(doc['usage_state_file'], '$localDir/usage-cursors.json');
      expect(doc['quota_state_file'], '$localDir/quota-cache.json');
      expect(doc['mcp_data_dir'], '$localDir/mcp');
      expect(doc['usage_state_file'].toString(), isNot(contains('.agent-status')));

      final args = DesktopMonitorController.buildLocalServerArgs(
        dbPath: synced.dbPath,
        readyFilePath: synced.readyFilePath,
        configPath: synced.path,
      );
      expect(args, [
        '-local-server',
        '-local-addr',
        '127.0.0.1:29135',
        '-local-db',
        synced.dbPath,
        '-local-ready-file',
        synced.readyFilePath,
        '-config',
        synced.path,
      ]);
    });

    test('parseReadyFileContent validates PID and loopback base_url strictly', () {
      final ok = DesktopMonitorController.parseReadyFileContent(
        jsonEncode({
          'pid': 4242,
          'base_url': 'http://127.0.0.1:29135/',
          'listen_addr': '127.0.0.1:29135',
          'db_path': '/tmp/agent-status-local.db',
          'machine_id': 'workstation-1',
          'version': '0.9.0',
          'started_at': '2026-12-09T12:00:00Z',
        }),
        expectedPid: 4242,
      );
      expect(ok, isNotNull);
      expect(ok!.pid, 4242);
      expect(ok.baseUrl, 'http://127.0.0.1:29135');
      expect(ok.machineId, 'workstation-1');

      // PID 不匹配必须拒绝
      expect(
        DesktopMonitorController.parseReadyFileContent(
          jsonEncode({'pid': 9999, 'base_url': 'http://127.0.0.1:29135'}),
          expectedPid: 4242,
        ),
        isNull,
      );
      // 非回环地址必须拒绝
      expect(
        DesktopMonitorController.parseReadyFileContent(
          jsonEncode({'pid': 4242, 'base_url': 'http://192.168.1.10:29135'}),
          expectedPid: 4242,
        ),
        isNull,
      );
      // 空 base_url 必须拒绝
      expect(
        DesktopMonitorController.parseReadyFileContent(
          jsonEncode({'pid': 4242, 'base_url': ''}),
          expectedPid: 4242,
        ),
        isNull,
      );
    });

    test('waitForLocalServerReady resolves on file appearance and aborts on child exit', () async {
      final readyPath = '${tempDir.path}/local-server.ready.json';
      var exited = false;

      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 60), () async {
          await File(readyPath).writeAsString(
            jsonEncode({
              'pid': 7777,
              'base_url': 'http://127.0.0.1:39123',
              'db_path': '${tempDir.path}/agent-status-local.db',
            }),
          );
        }),
      );

      final info = await DesktopMonitorController.waitForLocalServerReady(
        readyFilePath: readyPath,
        expectedPid: 7777,
        hasChildExited: () => exited,
        timeout: const Duration(seconds: 2),
        pollInterval: const Duration(milliseconds: 20),
      );
      expect(info, isNotNull);
      expect(info!.baseUrl, 'http://127.0.0.1:39123');

      // 子进程提前退出时立即返回 null
      final missingPath = '${tempDir.path}/never-created.ready.json';
      exited = true;
      final aborted = await DesktopMonitorController.waitForLocalServerReady(
        readyFilePath: missingPath,
        expectedPid: 8888,
        hasChildExited: () => exited,
        timeout: const Duration(seconds: 5),
        pollInterval: const Duration(milliseconds: 20),
      );
      expect(aborted, isNull);
    });

    test('computeModeSignature distinguishes online/local/demo and ignores desktopMonitorEnabled in local mode', () {
      const online = AppSettings(
        baseUrl: 'https://s.example.com',
        apiKey: 'k1',
        connectionMode: ConnectionMode.online,
        desktopMonitorEnabled: true,
      );
      const onlineDisabled = AppSettings(
        baseUrl: 'https://s.example.com',
        apiKey: 'k1',
        connectionMode: ConnectionMode.online,
        desktopMonitorEnabled: false,
      );
      const localEvenWhenOnlineDisabled = AppSettings(
        baseUrl: 'https://s.example.com',
        apiKey: 'k1',
        connectionMode: ConnectionMode.local,
        desktopMonitorEnabled: false,
      );
      const demo = AppSettings(
        baseUrl: 'https://s.example.com',
        apiKey: 'k1',
        connectionMode: ConnectionMode.local,
        demoMode: true,
      );

      final sigOnline = DesktopMonitorController.computeModeSignature(online);
      final sigOnlineDisabled =
          DesktopMonitorController.computeModeSignature(onlineDisabled);
      final sigLocal = DesktopMonitorController.computeModeSignature(
        localEvenWhenOnlineDisabled,
        localDataDir: '/tmp/qingya/local',
      );
      final sigDemo = DesktopMonitorController.computeModeSignature(demo);

      expect(sigOnline, 'online|https://s.example.com|k1');
      expect(sigOnlineDisabled, 'online:disabled');
      expect(sigLocal, 'local|/tmp/qingya/local');
      expect(sigDemo, 'demo');
      expect({sigOnline, sigOnlineDisabled, sigLocal, sigDemo}.length, 4);
    });
  });

  group('activeConnectionProvider & repository integration', () {
    test('switches cleanly between online, local-starting, local-error, local-ready, and demo', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://online.example.com',
        'api_key': 'online-key',
        'demo_mode': false,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();
      final monitorStream = StreamController<DesktopMonitorState>.broadcast();
      addTearDown(monitorStream.close);

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            (ref) => SettingsStore(
              prefs,
              localModeSupported: true,
              applyDesktopMonitor: (_) async {},
              applyMobileMonitor: (_) async {},
            ),
          ),
          desktopMonitorStateProvider.overrideWith(
            (ref) => DesktopMonitorStateNotifier(
              initial: const DesktopMonitorState(
                supported: true,
                localDataDir: '/data/qingya/local',
                localDbPath: '/data/qingya/local/agent-status-local.db',
              ),
              stream: monitorStream.stream,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      // 1. 初始在线模式
      var conn = container.read(activeConnectionProvider);
      expect(conn.isOnlineMode, isTrue);
      expect(conn.isLocalMode, isFalse);
      expect(conn.isReady, isTrue);
      expect(conn.canRequestApi, isTrue);
      expect(conn.baseUrl, 'https://online.example.com');
      expect(conn.apiKey, 'online-key');

      // 2. 切到本地模式（启动中）
      await container.read(settingsProvider.notifier).enableLocalMode();
      conn = container.read(activeConnectionProvider);
      expect(conn.isLocalMode, isTrue);
      expect(conn.isReady, isFalse);
      expect(conn.isStarting, isTrue);
      expect(conn.canRequestApi, isFalse);
      expect(conn.baseUrl, isEmpty);
      expect(conn.error, isNull);

      // 3. 本地服务启动报错
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          localServerMode: true,
          localServerReady: false,
          localDataDir: '/data/qingya/local',
          localDbPath: '/data/qingya/local/agent-status-local.db',
          lastError: '未找到内置本地服务组件',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      conn = container.read(activeConnectionProvider);
      expect(conn.isLocalMode, isTrue);
      expect(conn.isReady, isFalse);
      expect(conn.isStarting, isFalse);
      expect(conn.error, '未找到内置本地服务组件');

      // 4. 本地服务就绪
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          running: true,
          pid: 1024,
          machineId: 'local-host',
          localServerMode: true,
          localServerReady: true,
          localBaseUrl: 'http://127.0.0.1:29135',
          localApiKey: '0123456789abcdef0123456789abcdef0123456789abcdef',
          localDataDir: '/data/qingya/local',
          localDbPath: '/data/qingya/local/agent-status-local.db',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      conn = container.read(activeConnectionProvider);
      expect(conn.isLocalMode, isTrue);
      expect(conn.isReady, isTrue);
      expect(conn.isStarting, isFalse);
      expect(conn.canRequestApi, isTrue);
      expect(conn.baseUrl, 'http://127.0.0.1:29135');
      expect(conn.apiKey, '0123456789abcdef0123456789abcdef0123456789abcdef');
      expect(conn.localMachineId, 'local-host');

      // 5. 演示模式优先覆盖
      await container.read(settingsProvider.notifier).enableDemo();
      conn = container.read(activeConnectionProvider);
      expect(conn.demoMode, isTrue);
      expect(conn.isReady, isTrue);
      expect(conn.isLocalMode, isFalse);
      expect(conn.canRequestApi, isFalse);
    });

    test('local mode skips server-hosted release checks and upgrade sync', () async {
      SharedPreferences.setMockInitialValues({
        'connection_mode': 'local',
        'base_url': 'https://online.example.com',
        'api_key': 'online-key',
      });
      final prefs = await SharedPreferences.getInstance();
      final upgradeClient = _RecordingUpgradeClient(
        baseUrl: 'http://127.0.0.1:29135',
        apiKey: 'local-secret',
      );

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            (ref) => SettingsStore(
              prefs,
              localModeSupported: true,
              applyDesktopMonitor: (_) async {},
              applyMobileMonitor: (_) async {},
            ),
          ),
          desktopMonitorStateProvider.overrideWith(
            (ref) => DesktopMonitorStateNotifier(
              initial: const DesktopMonitorState(
                supported: true,
                running: true,
                localServerMode: true,
                localServerReady: true,
                localBaseUrl: 'http://127.0.0.1:29135',
                localApiKey: 'local-secret',
              ),
              stream: const Stream<DesktopMonitorState>.empty(),
            ),
          ),
          statusRepositoryProvider.overrideWith(
            (ref) => _NoopStatusRepository(ref),
          ),
          upgradeRepositoryProvider.overrideWith(
            (ref) => UpgradeRepository(
              ref,
              clientFactory: (_, __) => upgradeClient,
              pollInterval: const Duration(hours: 1),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final latestRelease = await container.read(latestReleaseProvider.future);
      expect(latestRelease, isNull);

      await container.read(upgradeRepositoryProvider.notifier).syncFromServer();
      expect(upgradeClient.fetchCommandsCalls, 0);
    });

    test('UsageDiskCache separates cache keys between local and online modes', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final cache = UsageDiskCache(prefs);

      final onlineKey = cache.key(
        baseUrl: 'http://127.0.0.1:29135',
        mode: 'online',
        from: '2026-12-09',
        to: '',
        groupBy: 'model|hour',
      );
      final localKey = cache.key(
        baseUrl: 'http://127.0.0.1:29135',
        mode: 'local',
        from: '2026-12-09',
        to: '',
        groupBy: 'model|hour',
      );
      expect(onlineKey, isNot(localKey));
    });

    test('McpGatewayRepository resets stale state on mode switch and detects connected gateway clients', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://online.example.com',
        'api_key': 'online-key',
      });
      final prefs = await SharedPreferences.getInstance();
      final monitorStream = StreamController<DesktopMonitorState>.broadcast();
      addTearDown(monitorStream.close);

      late _ControlledMcpRepository mcpRepo;
      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            (ref) => SettingsStore(
              prefs,
              localModeSupported: true,
              applyDesktopMonitor: (_) async {},
              applyMobileMonitor: (_) async {},
            ),
          ),
          desktopMonitorStateProvider.overrideWith(
            (ref) => DesktopMonitorStateNotifier(
              initial: const DesktopMonitorState(
                supported: true,
                machineId: 'my-pc',
              ),
              stream: monitorStream.stream,
            ),
          ),
          mcpGatewayRepositoryProvider.overrideWith((ref) {
            mcpRepo = _ControlledMcpRepository(ref);
            return mcpRepo;
          }),
        ],
      );
      addTearDown(container.dispose);

      // 注入本机已写入 MCP 网关配置的客户端状态
      container.read(mcpGatewayRepositoryProvider);
      mcpRepo.seedState(
        const McpGatewayState(
          initialized: true,
          machineDetails: {
            'my-pc': MCPMachineDetailResponse(
              machineId: 'my-pc',
              override: MCPDeviceOverride(machineId: 'my-pc'),
              clientStatuses: [
                MCPClientSetupStatus(
                  client: 'claude_code',
                  displayName: 'Claude Code',
                  configured: true,
                ),
                MCPClientSetupStatus(
                  client: 'codex',
                  displayName: 'Codex',
                  configured: false,
                  pathStates: [
                    MCPClientPathState(path: '/home/u/.codex/config.toml', configured: true),
                  ],
                ),
                MCPClientSetupStatus(
                  client: 'opencode',
                  displayName: 'OpenCode',
                  configured: false,
                ),
              ],
            ),
          },
        ),
      );

      final connected = container.read(connectedGatewayClientsProvider);
      expect(connected.map((e) => e.client).toList(), ['claude_code', 'codex']);
      expect(container.read(hasConnectedGatewayClientsProvider), isTrue);

      // 切到本地模式（尚未就绪）时必须清空旧在线模式的 MCP 缓存，防止串数据。
      await container.read(settingsProvider.notifier).enableLocalMode();
      await Future<void>.delayed(Duration.zero);
      expect(container.read(mcpGatewayRepositoryProvider).machineDetails, isEmpty);
      expect(container.read(hasConnectedGatewayClientsProvider), isFalse);
      expect(mcpRepo.refreshAllCalls, 1);

      // 本地服务就绪后自动触发重新加载。
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          running: true,
          machineId: 'my-pc',
          localServerMode: true,
          localServerReady: true,
          localBaseUrl: 'http://127.0.0.1:29135',
          localApiKey: '0123456789abcdef0123456789abcdef0123456789abcdef',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await container.pump();
      expect(mcpRepo.refreshAllCalls, 2);
      expect(container.read(mcpGatewayRepositoryProvider).initialized, isTrue);
    });

    test('ActiveConnection.endpointKey distinguishes local:starting, local:error, and local:ready', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://online.example.com',
        'api_key': 'online-key',
      });
      final prefs = await SharedPreferences.getInstance();
      final monitorStream = StreamController<DesktopMonitorState>.broadcast();
      addTearDown(monitorStream.close);

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            (ref) => SettingsStore(
              prefs,
              localModeSupported: true,
              applyDesktopMonitor: (_) async {},
              applyMobileMonitor: (_) async {},
            ),
          ),
          desktopMonitorStateProvider.overrideWith(
            (ref) => DesktopMonitorStateNotifier(
              initial: const DesktopMonitorState(supported: true),
              stream: monitorStream.stream,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(settingsProvider.notifier).enableLocalMode();
      final startingKey = container.read(activeConnectionProvider).endpointKey;
      expect(startingKey, 'local:starting');

      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          localServerMode: true,
          localServerReady: false,
          lastError: '端口被安全软件拦截',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final errorKey = container.read(activeConnectionProvider).endpointKey;
      expect(errorKey, 'local:error:端口被安全软件拦截');
      expect(errorKey, isNot(startingKey));

      // 重试回到启动中，endpointKey 再次切换
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          localServerMode: true,
          localServerReady: false,
          lastError: null,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(container.read(activeConnectionProvider).endpointKey, 'local:starting');

      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          running: true,
          localServerMode: true,
          localServerReady: true,
          localBaseUrl: 'http://127.0.0.1:29135',
          localApiKey: 'local-secret-48',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(activeConnectionProvider).endpointKey,
        'local:http://127.0.0.1:29135|local-secret-48',
      );
    });

    test('SessionHistoryRepository preserves load intent across online -> local:starting -> local:error -> local:ready', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://online.example.com',
        'api_key': 'online-key',
      });
      final prefs = await SharedPreferences.getInstance();
      final monitorStream = StreamController<DesktopMonitorState>.broadcast();
      addTearDown(monitorStream.close);

      final fetchedUrls = <String>[];
      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            (ref) => SettingsStore(
              prefs,
              localModeSupported: true,
              applyDesktopMonitor: (_) async {},
              applyMobileMonitor: (_) async {},
            ),
          ),
          desktopMonitorStateProvider.overrideWith(
            (ref) => DesktopMonitorStateNotifier(
              initial: const DesktopMonitorState(supported: true),
              stream: monitorStream.stream,
            ),
          ),
          sessionHistoryRepositoryProvider.overrideWith(
            (ref) => SessionHistoryRepository(
              ref,
              clientFactory: (baseUrl, apiKey) =>
                  _ControlledSessionHistoryClient(
                baseUrl: baseUrl,
                apiKey: apiKey,
                onFetch: (url) async {
                  fetchedUrls.add(url);
                  final mid = url.contains('127.0.0.1') ? 'local-pc' : 'cloud-vm';
                  return SessionHistoryPage(
                    items: [
                      SessionHistoryItem(
                        machineId: mid,
                        machineName: mid,
                        agent: 'claude',
                        sessionId: 'sess-$mid',
                        title: 'demo',
                      ),
                    ],
                    total: 1,
                    hasMore: false,
                  );
                },
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      // 1. 在线模式下加载历史会话
      await container.read(sessionHistoryRepositoryProvider.notifier).ensureLoaded();
      expect(fetchedUrls, ['https://online.example.com']);
      expect(
        container.read(sessionHistoryRepositoryProvider).items.single.machineId,
        'cloud-vm',
      );

      // 2. 切本地模式（启动中）：清空旧数据并进入 loading
      await container.read(settingsProvider.notifier).enableLocalMode();
      await Future<void>.delayed(Duration.zero);
      await container.pump();
      final startingState = container.read(sessionHistoryRepositoryProvider);
      expect(startingState.items, isEmpty);
      expect(startingState.loading, isTrue);

      // 3. 启动报错：必须退出 loading 并展示错误
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          localServerMode: true,
          localServerReady: false,
          lastError: '本地启动失败',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await container.pump();
      final errorState = container.read(sessionHistoryRepositoryProvider);
      expect(errorState.loading, isFalse);
      expect(errorState.error, '本地启动失败');

      // 4. 本地就绪：自动补刷本地数据，不再永久卡空
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          running: true,
          localServerMode: true,
          localServerReady: true,
          localBaseUrl: 'http://127.0.0.1:29135',
          localApiKey: 'local-secret',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await container.pump();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final readyState = container.read(sessionHistoryRepositoryProvider);
      expect(fetchedUrls, ['https://online.example.com', 'http://127.0.0.1:29135']);
      expect(readyState.loading, isFalse);
      expect(readyState.error, isNull);
      expect(readyState.items.single.machineId, 'local-pc');
    });

    test('in-flight online SproutGardenNotifier and UsageRepository responses cannot bleed into local mode', () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://online.example.com',
        'api_key': 'online-key',
      });
      final prefs = await SharedPreferences.getInstance();
      final monitorStream = StreamController<DesktopMonitorState>.broadcast();
      addTearDown(monitorStream.close);

      final onlineSproutCompleter = Completer<SproutGardenSnapshot>();
      final onlineUsageCompleter = Completer<UsageSummary>();

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            (ref) => SettingsStore(
              prefs,
              localModeSupported: true,
              applyDesktopMonitor: (_) async {},
              applyMobileMonitor: (_) async {},
            ),
          ),
          desktopMonitorStateProvider.overrideWith(
            (ref) => DesktopMonitorStateNotifier(
              initial: const DesktopMonitorState(supported: true),
              stream: monitorStream.stream,
            ),
          ),
          statusRepositoryProvider.overrideWith(
            (ref) => _NoopStatusRepository(ref),
          ),
          sproutGardenProvider.overrideWith((ref) {
            final notifier = SproutGardenNotifier(
              ref,
              clientFactory: (baseUrl, apiKey) => _ControlledSproutClient(
                baseUrl: baseUrl,
                apiKey: apiKey,
                onFetch: (url) {
                  if (url.contains('online.example.com')) {
                    return onlineSproutCompleter.future;
                  }
                  return Future.value(_sampleSproutGarden('2026-12-09', 3));
                },
              ),
            );
            ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
              if (prev?.endpointKey != next.endpointKey) {
                notifier.onConnectionChanged();
                unawaited(notifier.refresh(silent: false));
              }
            });
            return notifier;
          }),
          usageRepositoryProvider.overrideWith(
            (ref) => UsageRepository(
              ref,
              clientFactory: (baseUrl, apiKey) => _ControlledUsageClient(
                baseUrl: baseUrl,
                apiKey: apiKey,
                onFetchSummary: (url) {
                  if (url.contains('online.example.com')) {
                    return onlineUsageCompleter.future;
                  }
                  return Future.value(
                    const UsageSummary(
                      from: null,
                      to: null,
                      metrics: UsageMetrics(realUsage: 999),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      // 发起在线请求（挂起在 Completer 上）
      container.read(sproutGardenProvider);
      final usageRepo = container.read(usageRepositoryProvider.notifier);
      usageRepo.setPageVisible(true);
      await Future<void>.delayed(Duration.zero);

      // 在线请求尚未返回时切换到本地模式（启动中）
      await container.read(settingsProvider.notifier).enableLocalMode();
      await Future<void>.delayed(Duration.zero);
      await container.pump();

      // 此时旧在线请求迟到返回，绝不能污染本地模式的 loading/空态
      onlineUsageCompleter.complete(
        const UsageSummary(
          from: null,
          to: null,
          metrics: UsageMetrics(realUsage: 888888),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(usageRepositoryProvider).summary, isNull);

      // 本地服务就绪：温室与用量都必须正常发起本地拉取且不被旧在线请求阻塞或覆盖
      monitorStream.add(
        const DesktopMonitorState(
          supported: true,
          running: true,
          localServerMode: true,
          localServerReady: true,
          localBaseUrl: 'http://127.0.0.1:29135',
          localApiKey: 'local-secret',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await container.pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(
        container.read(sproutGardenProvider).valueOrNull?.summary.totalBlooms,
        3,
      );
      expect(
        container.read(usageRepositoryProvider).summary?.metrics.realUsage,
        999,
      );

      // 旧在线温室响应此刻才返回，绝不能把本地 3 朵花覆盖成在线 99 朵花
      onlineSproutCompleter.complete(_sampleSproutGarden('2026-12-09', 99));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        container.read(sproutGardenProvider).valueOrNull?.summary.totalBlooms,
        3,
      );
    });
  });
}
