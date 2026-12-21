import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/mcp_models.dart';
import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../api/ws_client.dart';
import '../desktop/desktop_monitor.dart';
import '../models/skill_models.dart';
import '../prefs/active_connection.dart';
import '../prefs/settings_store.dart';
import 'live_refresh_coordinator.dart';
import 'mcp_repository.dart';
import 'quota_repository.dart';
import 'session_history_repository.dart';
import 'skill_repository.dart';
import 'upgrade_repository.dart';
import 'usage_cache.dart';
import 'usage_events_repository.dart';

/// 生成会话集合的状态指纹（按会话键与状态排序），用于检测状态流转变化。
String sessionStateSignature(List<Session> sessions) {
  if (sessions.isEmpty) return '';
  final entries = [
    for (final s in sessions)
      '${s.machineId}|${s.agent}|${s.sessionId}|${s.state.name}',
  ]..sort();
  return entries.join('\n');
}

/// 服务端推送的轻量用量变更信号，供总览、用量与灵动岛按需防抖刷新。
class UsageUpdateSignal {
  const UsageUpdateSignal({
    this.seq = 0,
    this.machineId = '',
    this.agents = const [],
    this.accepted = 0,
  });

  final int seq;
  final String machineId;
  final List<String> agents;
  final int accepted;
}

/// 独立的用量变更信号流，与设备/会话主状态解耦，避免用量广播引发全站页面误重建。
final usageUpdateSignalProvider =
    StateProvider<UsageUpdateSignal>((ref) => const UsageUpdateSignal());

class StatusSnapshot {
  const StatusSnapshot({
    this.machines = const [],
    this.sessions = const [],
    this.loading = false,
    this.error,
    this.connected = false,
    this.historyTriggerSeq = 0,
    this.machineDeletedSeq = 0,
    this.lastDeletedMachineId = '',
  });

  final List<Machine> machines;
  final List<Session> sessions;
  final bool loading;
  final String? error;
  final bool connected;
  /// 每次收到实时状态流转或检测到会话状态变化时递增，驱动近期动态自动同步。
  final int historyTriggerSeq;
  /// 每次有设备被永久删除时递增，通知下游统计与历史缓存同步刷新。
  final int machineDeletedSeq;
  final String lastDeletedMachineId;

  /// 稳定的设备标识签名，避免轮询生成新列表实例时误触发下游重载。
  String get machineIdsSignature {
    if (machines.isEmpty) return '';
    final ids = [for (final m in machines) m.machineId]..sort();
    return ids.join('|');
  }

  /// 稳定的设备标识+名称签名，供历史、用量、额度页按需监听设备列表，避免被实时会话轮询误重建。
  String get machineNamesSignature {
    if (machines.isEmpty) return '';
    final items = [for (final m in machines) '${m.machineId}=${m.machineName}']
      ..sort();
    return items.join('\n');
  }

  /// 监控中心已同步到权威设备列表（存在设备、已连接或已发生过删机操作）时返回当前存活设备 ID 集合；未初始化时返回 null。
  Set<String>? get authoritativeMachineIds =>
      (machines.isNotEmpty || connected || machineDeletedSeq > 0)
          ? {for (final m in machines) m.machineId}
          : null;

  /// 工作区页面（代理、项目、技能、网关）专用设备签名：仅关注设备增删、改名、平台、在线态与连接初始化态，避免会话推送触发无关重建。
  String get machinesWorkspaceSignature {
    final prefix = '${connected ? 1 : 0}|$machineDeletedSeq|';
    if (machines.isEmpty) return prefix;
    final items = [
      for (final m in machines)
        '${m.machineId}|${m.machineName}|${m.platform}|${m.online ? 1 : 0}',
    ]..sort();
    return '$prefix${items.join('\n')}';
  }

  /// 单台设备详情页专用签名：隔离其他设备的会话与状态心跳，仅在目标设备或其会话变更时重建。
  String machineDetailSignature(String machineId) {
    Machine? target;
    for (final m in machines) {
      if (m.machineId == machineId) {
        target = m;
        break;
      }
    }
    final machinePart = target == null
        ? 'missing'
        : '${target.machineName}|${target.platform}|${target.arch}|${target.version}|${target.binarySha256}|${target.online ? 1 : 0}|${target.lastSeenAt?.millisecondsSinceEpoch ?? 0}|${target.mcpGateway?.state ?? ''}|${target.mcpGateway?.activeSessions ?? 0}|${target.mcpGateway?.pendingSyncSessions ?? 0}';
    final sessionParts = [
      for (final s in sessions)
        if (s.machineId == machineId && s.isRoot)
          '${s.agent}|${s.sessionId}|${s.state.name}|${s.displayName}|${s.message}|${s.realUsage ?? -1}|${s.updatedAt?.millisecondsSinceEpoch ?? 0}',
    ]..sort();
    return '${connected ? 1 : 0}|${loading ? 1 : 0}|${error ?? ''}#$machinePart#${sessionParts.join(';')}';
  }

  List<Session> get activeSessions => sortActiveSessions(
        sessions.where((s) => s.isRoot).map((s) {
          final m = machines.where((e) => e.machineId == s.machineId);
          return s.copyWith(
            machineName: m.isEmpty ? s.machineName : m.first.machineName,
          );
        }),
      );

  List<Session> sessionsFor(String machineId) {
    final list = sessions.where((s) => s.machineId == machineId && s.isRoot).toList();
    list.sort((a, b) {
      final c = a.state.sortRank.compareTo(b.state.sortRank);
      if (c != 0) return c;
      return (b.updatedAt ?? DateTime(0)).compareTo(a.updatedAt ?? DateTime(0));
    });
    return list;
  }

  StatusSnapshot copyWith({
    List<Machine>? machines,
    List<Session>? sessions,
    bool? loading,
    String? error,
    bool clearError = false,
    bool? connected,
    int? historyTriggerSeq,
    int? machineDeletedSeq,
    String? lastDeletedMachineId,
  }) {
    return StatusSnapshot(
      machines: machines ?? this.machines,
      sessions: sessions ?? this.sessions,
      loading: loading ?? this.loading,
      error: clearError ? null : (error ?? this.error),
      connected: connected ?? this.connected,
      historyTriggerSeq: historyTriggerSeq ?? this.historyTriggerSeq,
      machineDeletedSeq: machineDeletedSeq ?? this.machineDeletedSeq,
      lastDeletedMachineId: lastDeletedMachineId ?? this.lastDeletedMachineId,
    );
  }
}

class StatusRepository extends StateNotifier<StatusSnapshot> {
  StatusRepository(this._ref) : super(const StatusSnapshot()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        unawaited(_refreshInternal(resetSnapshot: true));
      }
    });
    unawaited(refresh());
  }

  final Ref _ref;
  WsClient? _ws;
  Timer? _poll;
  bool _backgrounded = false;
  bool _wsConnected = false;
  bool _wsEverConnected = false;
  bool _softRefreshing = false;
  int _stateMutationSeq = 0;
  int _refreshSeq = 0;

  static const _wsHealthyPollInterval = Duration(seconds: 30);
  static const _wsFallbackPollInterval = Duration(seconds: 8);

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);

  void _startPollingIfNeeded() {
    _poll?.cancel();
    _poll = null;
    if (_backgrounded) return;
    final c = _conn;
    if (!c.canRequestApi) return;
    // WS 在线时由长连接实时推送，兜底轮询降至 30 秒；WS 断连期间自动加密至 8 秒兜底。
    final interval =
        _wsConnected ? _wsHealthyPollInterval : _wsFallbackPollInterval;
    _poll = Timer.periodic(interval, (_) => softRefresh());
  }

  /// 移动端切到后台时暂停前台 5 秒兜底轮询，回前台时自动恢复（桌面端常驻灵动岛不受影响）。
  void setAppBackgrounded(bool backgrounded) {
    if (_backgrounded == backgrounded) return;
    _backgrounded = backgrounded;
    if (backgrounded) {
      _poll?.cancel();
      _poll = null;
    } else {
      _startPollingIfNeeded();
    }
  }

  Future<void> refresh() => _refreshInternal(resetSnapshot: false);

  Future<void> _refreshInternal({required bool resetSnapshot}) async {
    final c = _conn;
    final reqSeq = ++_refreshSeq;
    await _ws?.dispose();
    if (!mounted || reqSeq != _refreshSeq) return;
    _ws = null;
    _wsConnected = false;
    _wsEverConnected = false;
    _poll?.cancel();
    UiInteractionGate.instance.cancelPending('status_soft_refresh');

    if (c.demoMode) {
      _stateMutationSeq++;
      state = StatusSnapshot(
        machines: _buildDemoMachines(),
        sessions: _demoSessions,
        connected: true,
      );
      return;
    }

    if (!c.canRequestApi) {
      _stateMutationSeq++;
      if (c.isLocalMode && c.isStarting) {
        state = StatusSnapshot(
          loading: true,
          machineDeletedSeq: state.machineDeletedSeq,
          lastDeletedMachineId: state.lastDeletedMachineId,
        );
      } else if (c.isLocalMode && (c.error ?? '').trim().isNotEmpty) {
        state = StatusSnapshot(
          loading: false,
          connected: false,
          error: c.error,
          machineDeletedSeq: state.machineDeletedSeq,
          lastDeletedMachineId: state.lastDeletedMachineId,
        );
      } else {
        state = const StatusSnapshot();
      }
      return;
    }

    if (resetSnapshot) {
      _stateMutationSeq++;
      state = StatusSnapshot(
        loading: true,
        machineDeletedSeq: state.machineDeletedSeq,
        lastDeletedMachineId: state.lastDeletedMachineId,
      );
    } else {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      final machines = await client.fetchMachines();
      if (!mounted || reqSeq != _refreshSeq) return;
      // 并行拉会话，降低多设备时的刷新延迟
      final sessionLists = await Future.wait(
        machines.map((m) async {
          final list = await client.fetchSessions(m.machineId);
          return list
              .map((e) => e.copyWith(machineName: m.machineName))
              .toList();
        }),
      );
      if (!mounted || reqSeq != _refreshSeq) return;
      final sessions = <Session>[
        for (final list in sessionLists) ...list,
      ];
      _stateMutationSeq++;
      state = StatusSnapshot(
        machines: machines,
        sessions: sessions,
        connected: true,
        historyTriggerSeq: state.historyTriggerSeq + 1,
        machineDeletedSeq: state.machineDeletedSeq,
        lastDeletedMachineId: state.lastDeletedMachineId,
      );
      _syncDownstreamMachines(machines);
      _bindWs(c);
      if (!c.isLocalMode) {
        unawaited(_ref.read(upgradeRepositoryProvider.notifier).syncFromServer());
      }
      _startPollingIfNeeded();
    } catch (e) {
      if (!mounted || reqSeq != _refreshSeq) return;
      final msg = e.toString();
      final friendly = c.isLocalMode
          ? (msg.contains('SocketException') ||
                  msg.contains('Connection refused')
              ? '无法连接本机内置服务，请稍候重试或在设置中重启本地服务'
              : msg.contains('TimeoutException')
                  ? '连接本地服务超时，请稍候重试'
                  : msg)
          : (msg.contains('SocketException') ||
                  msg.contains('Failed host lookup') ||
                  msg.contains('Network is unreachable')
              ? '无法访问服务器（网络/权限/域名）。请确认服务端在线且地址填写正确（形如 https://status.example.com）'
              : msg.contains('TimeoutException')
                  ? '连接超时，请检查网络连接与服务端是否在线'
                  : msg);
      state = state.copyWith(
        loading: false,
        connected: false,
        error: friendly,
      );
    }
  }

  Future<void> renameMachine(String machineId, String name) async {
    final c = _conn;
    name = name.trim();
    if (name.isEmpty) {
      throw Exception('名称不能为空');
    }
    if (c.demoMode) {
      final machines = [
        for (final m in state.machines)
          if (m.machineId == machineId) m.copyWith(machineName: name) else m,
      ];
      final sessions = [
        for (final sess in state.sessions)
          if (sess.machineId == machineId)
            sess.copyWith(machineName: name)
          else
            sess,
      ];
      _stateMutationSeq++;
      state = state.copyWith(machines: machines, sessions: sessions);
      return;
    }
    if (!c.canRequestApi) {
      throw Exception(c.isLocalMode ? '本地服务尚未就绪' : '未配置服务器');
    }
    final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
    final updated = await client.renameMachine(machineId, name);
    final machines = [
      for (final m in state.machines)
        if (m.machineId == machineId) updated else m,
    ];
    final sessions = [
      for (final sess in state.sessions)
        if (sess.machineId == machineId)
          sess.copyWith(machineName: updated.machineName)
        else
          sess,
    ];
    _stateMutationSeq++;
    state = state.copyWith(machines: machines, sessions: sessions);
    _syncDownstreamMachine(updated);
  }

  /// 永久删除设备及其关联的全部服务端数据。
  /// 若在线模式下删除的是当前桌面端正在托管的本机内置监测设备，先关闭本机内置监测避免删除后立刻重新上报。
  Future<void> deleteMachine(String machineId) async {
    final c = _conn;
    final s = _ref.read(settingsProvider);
    final mid = machineId.trim();
    if (mid.isEmpty) {
      throw Exception('设备标识不能为空');
    }
    if (c.demoMode) {
      _applyMachineDeleted(mid);
      return;
    }
    if (!c.canRequestApi) {
      throw Exception(c.isLocalMode ? '本地服务尚未就绪' : '未配置服务器');
    }

    final stopLocalMonitor = s.isOnlineMode &&
        s.desktopMonitorEnabled &&
        DesktopMonitorController.instance.isLocalMachine(mid);
    if (stopLocalMonitor) {
      await _ref
          .read(settingsProvider.notifier)
          .save(s.copyWith(desktopMonitorEnabled: false));
    }

    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      await client.deleteMachine(mid);
    } catch (_) {
      if (stopLocalMonitor) {
        final cur = _ref.read(settingsProvider);
        if (!cur.desktopMonitorEnabled) {
          await _ref
              .read(settingsProvider.notifier)
              .save(cur.copyWith(desktopMonitorEnabled: true));
        }
      }
      rethrow;
    }

    _applyMachineDeleted(mid);
  }

  void _applyMachineDeleted(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    final existed = state.machines.any((m) => m.machineId == mid) ||
        state.sessions.any((s) => s.machineId == mid);
    if (!existed && state.lastDeletedMachineId == mid) {
      return;
    }
    final machines = state.machines.where((m) => m.machineId != mid).toList();
    final sessions = state.sessions.where((s) => s.machineId != mid).toList();
    _stateMutationSeq++;
    state = state.copyWith(
      machines: machines,
      sessions: sessions,
      historyTriggerSeq: state.historyTriggerSeq + 1,
      machineDeletedSeq: state.machineDeletedSeq + 1,
      lastDeletedMachineId: mid,
    );
    final curSettings = _ref.read(settingsProvider);
    if (curSettings.notifyMutedMachines.contains(mid)) {
      final nextMuted =
          curSettings.notifyMutedMachines.where((e) => e != mid).toList();
      unawaited(
        _ref
            .read(settingsProvider.notifier)
            .save(curSettings.copyWith(notifyMutedMachines: nextMuted)),
      );
    }
    unawaited(UsageDiskCache(_ref.read(sharedPrefsProvider)).clearAll());
    _ref.read(usageEventsRepositoryProvider.notifier).onMachineDeleted(mid);
    _ref.read(sessionHistoryRepositoryProvider.notifier).onMachineDeleted(mid);
    _ref.read(quotaRepositoryProvider.notifier).onMachineDeleted(mid);
    _ref.read(upgradeRepositoryProvider.notifier).onMachineDeleted(mid);
    _ref.read(mcpGatewayRepositoryProvider.notifier).onMachineDeleted(mid);
    _ref.read(skillRepositoryProvider.notifier).onMachineDeleted(mid);
  }

  /// 轻量全量刷新（不打断 WS）。供轮询与回前台调用。
  Future<void> softRefresh() async {
    final c = _conn;
    if (!c.canRequestApi || _softRefreshing) return;
    _softRefreshing = true;
    final startMutationSeq = _stateMutationSeq;
    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      final machines = await client.fetchMachines();
      final sessionLists = await Future.wait(
        machines.map((m) async {
          final list = await client.fetchSessions(m.machineId);
          return list
              .map((e) => e.copyWith(machineName: m.machineName))
              .toList();
        }),
      );
      final sessions = <Session>[
        for (final list in sessionLists) ...list,
      ];
      if (!mounted) return;
      // 若在途期间已有更新鲜的 WS 或主动刷新写入，放弃覆盖，避免旧快照回退实时状态。
      if (_stateMutationSeq != startMutationSeq) return;
      // 轮询数据未变且连接状态正常时跳过写入，避免无意义重建。
      if (state.connected &&
          state.error == null &&
          !state.loading &&
          _sameStatusSnapshotData(
            state.machines,
            state.sessions,
            machines,
            sessions,
          )) {
        return;
      }
      final changed =
          sessionStateSignature(state.sessions) != sessionStateSignature(sessions);
      UiInteractionGate.instance.runWhenIdle('status_soft_refresh', () {
        if (!mounted || _stateMutationSeq != startMutationSeq) return;
        if (state.connected &&
            state.error == null &&
            !state.loading &&
            _sameStatusSnapshotData(
              state.machines,
              state.sessions,
              machines,
              sessions,
            )) {
          return;
        }
        _stateMutationSeq++;
        state = state.copyWith(
          machines: machines,
          sessions: sessions,
          connected: true,
          clearError: true,
          loading: false,
          historyTriggerSeq:
              changed ? state.historyTriggerSeq + 1 : state.historyTriggerSeq,
        );
        _syncDownstreamMachines(machines);
      });
    } catch (_) {
    } finally {
      _softRefreshing = false;
    }
  }

  void _upsertSession(Session session, {bool bumpHistory = false}) {
    String? name = session.machineName;
    for (final m in state.machines) {
      if (m.machineId == session.machineId) {
        name = m.machineName;
        break;
      }
    }
    final next = session.copyWith(machineName: name);
    Session? existing;
    for (final e in state.sessions) {
      if (e.machineId == next.machineId &&
          e.sessionId == next.sessionId &&
          e.agent == next.agent) {
        existing = e;
        break;
      }
    }
    // 服务端会连续广播 session_upsert 与 notification；若字段完全一致则跳过二次写入。
    if (existing != null &&
        _sameSessionData(existing, next, allowSmallTimeDrift: true)) {
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
      return;
    }
    final stateTransitioned = existing == null || existing.state != next.state;
    final list = [
      ...state.sessions.where(
        (e) => !(e.machineId == next.machineId &&
            e.sessionId == next.sessionId &&
            e.agent == next.agent),
      ),
      next,
    ];
    _stateMutationSeq++;
    state = state.copyWith(
      sessions: list,
      connected: true,
      historyTriggerSeq: (bumpHistory && stateTransitioned)
          ? state.historyTriggerSeq + 1
          : state.historyTriggerSeq,
    );
  }

  /// 处理单条 WebSocket 事件（公开给单元测试验证去重与解耦行为）。
  @visibleForTesting
  void handleWsEvent(String type, Map<String, dynamic> payload) {
    if (type == 'session_upsert') {
      _upsertSession(Session.fromJson(payload), bumpHistory: true);
    } else if (type == 'session_remove') {
      final machineId = '${payload['machine_id'] ?? ''}';
      final sessionId = '${payload['session_id'] ?? ''}';
      final agent = '${payload['agent'] ?? ''}';
      final list = state.sessions
          .where(
            (e) => !(e.machineId == machineId &&
                e.sessionId == sessionId &&
                (agent.isEmpty || e.agent == agent)),
          )
          .toList();
      if (list.length == state.sessions.length) {
        if (!state.connected) {
          _stateMutationSeq++;
          state = state.copyWith(connected: true);
        }
        return;
      }
      _stateMutationSeq++;
      state = state.copyWith(
        sessions: list,
        connected: true,
        historyTriggerSeq: state.historyTriggerSeq + 1,
      );
    } else if (type == 'machine_online' || type == 'machine_offline') {
      final m = Machine.fromJson(payload);
      Machine? existing;
      for (final e in state.machines) {
        if (e.machineId == m.machineId) {
          existing = e;
          break;
        }
      }
      if (existing != null && _sameMachineData(existing, m)) {
        if (!state.connected) {
          _stateMutationSeq++;
          state = state.copyWith(connected: true);
        }
        _syncDownstreamMachine(m);
        return;
      }
      final machines = [
        ...state.machines.where((e) => e.machineId != m.machineId),
        m,
      ];
      _stateMutationSeq++;
      state = state.copyWith(machines: machines, connected: true);
      _syncDownstreamMachine(m);
    } else if (type == 'machine_deleted') {
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      _applyMachineDeleted(machineId);
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == 'usage_updated') {
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      final rawAccepted = payload['accepted'];
      final accepted = rawAccepted is num ? rawAccepted.toInt() : 1;
      final rawAgents = payload['agents'];
      final agents = rawAgents is List
          ? rawAgents
              .map((e) => '$e'.trim().toLowerCase())
              .where((e) => e.isNotEmpty)
              .toList()
          : const <String>[];
      _ref.read(usageEventsRepositoryProvider.notifier).onUsageUpdated(
            machineId: machineId,
            agents: agents,
            accepted: accepted,
          );
      final prevSignal = _ref.read(usageUpdateSignalProvider);
      _ref.read(usageUpdateSignalProvider.notifier).state = UsageUpdateSignal(
        seq: prevSignal.seq + 1,
        machineId: machineId,
        agents: agents,
        accepted: accepted,
      );
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == 'quota_updated' || type == kWsEventQuotaAlert) {
      _ref.read(quotaRepositoryProvider.notifier).onQuotaUpdated();
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == 'command_updated') {
      final cmd = MachineCommand.fromJson(payload);
      RestClient.notifyCommandUpdated(cmd);
      if (cmd.isSelfUpdate) {
        _ref.read(upgradeRepositoryProvider.notifier).onCommandUpdated(cmd);
      }
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == kWsEventMcpConfigUpdated) {
      final rawVer = payload['version'];
      final ver = rawVer is num ? rawVer.toInt() : 0;
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      _ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .onConfigUpdated(version: ver, machineId: machineId);
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == kWsEventMcpStatusUpdated) {
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      final rawSum = payload['summary'];
      if (machineId.isNotEmpty && rawSum is Map) {
        final summary =
            MCPMachineSummary.fromJson(rawSum.cast<String, dynamic>());
        Machine? flippedOnline;
        final nextMachines = [
          for (final m in state.machines)
            if (m.machineId == machineId)
              () {
                final updated = m.copyWith(online: true, mcpGateway: summary);
                if (!m.online) flippedOnline = updated;
                return updated;
              }()
            else
              m,
        ];
        _stateMutationSeq++;
        state = state.copyWith(machines: nextMachines, connected: true);
        _ref
            .read(mcpGatewayRepositoryProvider.notifier)
            .onStatusUpdated(machineId, summary, online: true);
        if (flippedOnline != null) {
          _ref
              .read(skillRepositoryProvider.notifier)
              .onMachineUpdated(flippedOnline!);
        }
      } else if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == kWsEventMcpCallsUpdated) {
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      final rawAcc = payload['accepted'];
      final accepted = rawAcc is num ? rawAcc.toInt() : 0;
      _ref
          .read(mcpGatewayRepositoryProvider.notifier)
          .onCallsUpdated(machineId: machineId, accepted: accepted);
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == kWsEventSkillConfigUpdated) {
      final rawVer = payload['version'];
      final ver = rawVer is num ? rawVer.toInt() : 0;
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      _ref
          .read(skillRepositoryProvider.notifier)
          .onConfigUpdated(version: ver, machineId: machineId);
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == kWsEventSkillStatusUpdated) {
      final machineId = '${payload['machine_id'] ?? ''}'.trim();
      final rawStatus = payload['status'];
      if (machineId.isNotEmpty && rawStatus is Map) {
        final skillStatus =
            SkillMachineStatus.fromJson(rawStatus.cast<String, dynamic>());
        _ref
            .read(skillRepositoryProvider.notifier)
            .onStatusUpdated(machineId, skillStatus);
      }
      if (!state.connected) {
        _stateMutationSeq++;
        state = state.copyWith(connected: true);
      }
    } else if (type == 'notification') {
      // 状态推送也写进列表，避免只靠兜底轮询才看到变化。
      // 必须保留 parent / cwd 等字段，否则会把 subagent 冲成“假主会话”。
      final machineId = '${payload['machine_id'] ?? ''}';
      final sessionId = '${payload['session_id'] ?? ''}';
      final agent = '${payload['agent'] ?? 'unknown'}';
      if (machineId.isNotEmpty && sessionId.isNotEmpty) {
        DateTime? at;
        final rawAt = payload['at_ms'] ?? payload['ts_ms'] ?? payload['at'];
        if (rawAt is num) {
          final v = rawAt.toInt();
          if (v > 0) {
            at = DateTime.fromMillisecondsSinceEpoch(
              v > 1000000000000 ? v : v * 1000,
              isUtc: true,
            ).toLocal();
          }
        } else if (rawAt is String && rawAt.isNotEmpty) {
          final asInt = int.tryParse(rawAt.trim());
          if (asInt != null && asInt > 0) {
            at = DateTime.fromMillisecondsSinceEpoch(
              asInt > 1000000000000 ? asInt : asInt * 1000,
              isUtc: true,
            ).toLocal();
          } else {
            at = DateTime.tryParse(rawAt)?.toLocal();
          }
        }
        Session? existing;
        for (final e in state.sessions) {
          if (e.machineId == machineId &&
              e.sessionId == sessionId &&
              e.agent == agent) {
            existing = e;
            break;
          }
        }
        final parentFromPayload =
            '${payload['parent_session_id'] ?? ''}'.trim();
        final displayFromPayload = '${payload['display_name'] ?? ''}'.trim();
        final nextState = sessionStateFrom('${payload['state'] ?? ''}');
        final confFromPayload = '${payload['confidence'] ?? ''}'.trim();
        final reasonFromPayload =
            '${payload['attention_reason'] ?? ''}'.trim();
        _upsertSession(
          Session(
            machineId: machineId,
            agent: agent,
            sessionId: sessionId,
            displayName: displayFromPayload.isNotEmpty
                ? displayFromPayload
                : (existing?.displayName.isNotEmpty == true
                    ? existing!.displayName
                    : sessionId),
            state: nextState,
            confidence: confFromPayload.isNotEmpty
                ? confFromPayload
                : (existing?.confidence ?? ''),
            attentionReason: nextState == SessionState.confirm
                ? (reasonFromPayload.isNotEmpty
                    ? reasonFromPayload
                    : (existing?.attentionReason ?? ''))
                : '',
            // 状态通知可能不带 message（如 pi 的 done）；保留已有提示词，
            // 避免播报/卡片把 working 的提示词冲成空。
            message: '${payload['message'] ?? ''}'.isNotEmpty
                ? '${payload['message'] ?? ''}'
                : (existing?.message ?? ''),
            updatedAt: at ?? existing?.updatedAt ?? DateTime.now(),
            startedAt: existing?.startedAt,
            realUsage: existing?.realUsage,
            machineName: payload['machine_name'] == null
                ? existing?.machineName
                : '${payload['machine_name']}',
            cwd: existing?.cwd ?? '',
            lastAssistantMessage: existing?.lastAssistantMessage ?? '',
            parentSessionId: parentFromPayload.isNotEmpty
                ? parentFromPayload
                : (existing?.parentSessionId ?? ''),
            source: existing?.source ?? '',
          ),
          bumpHistory: true,
        );
      } else {
        _stateMutationSeq++;
        state = state.copyWith(
          connected: true,
          historyTriggerSeq: state.historyTriggerSeq + 1,
        );
      }
    }
  }

  void _syncDownstreamMachine(Machine machine) {
    _ref.read(mcpGatewayRepositoryProvider.notifier).onMachineUpdated(machine);
    _ref.read(skillRepositoryProvider.notifier).onMachineUpdated(machine);
  }

  void _syncDownstreamMachines(List<Machine> machines) {
    _ref
        .read(mcpGatewayRepositoryProvider.notifier)
        .syncMachinesFromStatus(machines);
    _ref
        .read(skillRepositoryProvider.notifier)
        .syncMachinesFromStatus(machines);
  }

  void _bindWs(ActiveConnection c) {
    final ws = WsClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
    _ws = ws;
    ws.onConnectionChanged = (connected) {
      if (!mounted || _ws != ws) return;
      final wasConnected = _wsConnected;
      _wsConnected = connected;
      if (connected) {
        final isReconnect = _wsEverConnected && !wasConnected;
        _wsEverConnected = true;
        _startPollingIfNeeded();
        if (isReconnect && !_backgrounded) {
          unawaited(softRefresh());
        }
      } else {
        _startPollingIfNeeded();
      }
    };
    ws.onEvent = handleWsEvent;
    ws.connect();
  }

  @override
  void dispose() {
    _poll?.cancel();
    UiInteractionGate.instance.cancelPending('status_soft_refresh');
    unawaited(_ws?.dispose() ?? Future.value());
    super.dispose();
  }
}

bool _sameMachineData(Machine p, Machine n) {
  if (p.machineName != n.machineName ||
      p.platform != n.platform ||
      p.online != n.online ||
      p.version != n.version ||
      p.arch != n.arch ||
      p.binarySha256 != n.binarySha256 ||
      p.mcpGateway != n.mcpGateway) {
    return false;
  }
  // 在线设备的常规心跳仅刷新 lastSeenAt（相对时间 45 秒内均展示为「刚刚」），
  // 忽略 45 秒内的细微心跳时间漂移，避免单纯心跳引发整棵页面树重建。
  if (p.lastSeenAt == n.lastSeenAt) return true;
  if (p.online &&
      n.online &&
      p.lastSeenAt != null &&
      n.lastSeenAt != null &&
      p.lastSeenAt!.difference(n.lastSeenAt!).abs() <
          const Duration(seconds: 45)) {
    return true;
  }
  return false;
}

bool _sameSessionData(
  Session p,
  Session n, {
  bool allowSmallTimeDrift = false,
}) {
  if (p.displayName != n.displayName ||
      p.state != n.state ||
      p.message != n.message ||
      p.confidence != n.confidence ||
      p.attentionReason != n.attentionReason ||
      p.startedAt != n.startedAt ||
      p.realUsage != n.realUsage ||
      p.machineName != n.machineName ||
      p.cwd != n.cwd ||
      p.lastAssistantMessage != n.lastAssistantMessage ||
      p.parentSessionId != n.parentSessionId ||
      p.source != n.source) {
    return false;
  }
  if (p.updatedAt == n.updatedAt) return true;
  if (allowSmallTimeDrift &&
      p.updatedAt != null &&
      n.updatedAt != null &&
      p.updatedAt!.difference(n.updatedAt!).abs() <=
          const Duration(seconds: 2)) {
    return true;
  }
  return false;
}

bool _sameStatusSnapshotData(
  List<Machine> prevMachines,
  List<Session> prevSessions,
  List<Machine> nextMachines,
  List<Session> nextSessions,
) {
  if (prevMachines.length != nextMachines.length ||
      prevSessions.length != nextSessions.length) {
    return false;
  }
  final mMap = <String, Machine>{
    for (final m in prevMachines) m.machineId: m,
  };
  if (mMap.length != nextMachines.length) return false;
  for (final n in nextMachines) {
    final p = mMap[n.machineId];
    if (p == null || !_sameMachineData(p, n)) {
      return false;
    }
  }

  final sMap = <String, Session>{
    for (final s in prevSessions) '${s.machineId}|${s.agent}|${s.sessionId}': s,
  };
  if (sMap.length != nextSessions.length) return false;
  for (final n in nextSessions) {
    final p = sMap['${n.machineId}|${n.agent}|${n.sessionId}'];
    if (p == null || !_sameSessionData(p, n, allowSmallTimeDrift: true)) {
      return false;
    }
  }
  return true;
}

final statusRepositoryProvider =
    StateNotifierProvider<StatusRepository, StatusSnapshot>((ref) {
  return StatusRepository(ref);
});

// —— 演示数据：对齐原型文案气质 ——
List<Machine> _buildDemoMachines() => [
      for (final m in _demoMachines)
        m.copyWith(mcpGateway: demoMcpSummaryFor(m.machineId)),
    ];

const _demoMachines = [
  Machine(
    machineId: 'm-thinkbook',
    machineName: 'ThinkPad-X1',
    platform: 'linux',
    online: true,
    version: 'v0.1.4',
  ),
  Machine(
    machineId: 'm-macbook',
    machineName: 'MacBook-Pro',
    platform: 'darwin',
    online: true,
    version: 'v0.1.4',
  ),
  Machine(
    machineId: 'm-macmini',
    machineName: 'Mac mini',
    platform: 'darwin',
    online: true,
    version: 'v0.1.3',
  ),
  Machine(
    machineId: 'm-ubuntu',
    machineName: 'Ubuntu-Server',
    platform: 'linux',
    online: false,
    version: 'v0.1.2',
  ),
  Machine(
    machineId: 'm-windows',
    machineName: 'Windows-PC',
    platform: 'windows',
    online: false,
    version: 'v0.1.4',
  ),
];

final _demoSessions = [
  Session(
    machineId: 'm-thinkbook',
    agent: 'claude',
    sessionId: 's1',
    displayName: 'auth-service',
    state: SessionState.confirm,
    message: '优化登录逻辑，修复偶现问题',
    machineName: 'ThinkPad-X1',
    cwd: '/home/demo/projects/auth-service',
    lastAssistantMessage:
        '登录态偶现丢失的原因在刷新 token 竞态：并发请求同时发现过期后各自刷新，后写入覆盖了先写入的值。\n\n建议在刷新路径加单飞锁，并在 401 重试队列里复用同一次 refresh 结果。需要我直接改 `AuthInterceptor` 吗？',
    source: 'claude-hook',
    updatedAt: DateTime.now().subtract(const Duration(minutes: 2)),
    startedAt: DateTime.now().subtract(const Duration(minutes: 23)),
    realUsage: 86000,
  ),
  Session(
    machineId: 'm-macbook',
    agent: 'codex',
    sessionId: 's2',
    displayName: 'file-center',
    state: SessionState.working,
    message: '实现文件上传接口',
    machineName: 'MacBook-Pro',
    cwd: '/Users/demo/projects/file-center',
    lastAssistantMessage:
        '已按原型重新设计上传接口：\n\n- 支持分片与秒传\n- 校验 MIME 与大小上限\n- 补了集成测试\n\n接下来可以接前端进度条。',
    source: 'codex-file',
    updatedAt: DateTime.now().subtract(const Duration(minutes: 5)),
    startedAt: DateTime.now().subtract(const Duration(hours: 1, minutes: 12)),
    realUsage: 1200000,
  ),
  Session(
    machineId: 'm-macbook',
    agent: 'codex',
    sessionId: 's2-child-a',
    displayName: 'Maxwell',
    state: SessionState.working,
    message: '补充分片测试',
    machineName: 'MacBook-Pro',
    cwd: '/Users/demo/projects/file-center',
    lastAssistantMessage: '正在写 multipart 用例。',
    parentSessionId: 's2',
    source: 'codex-file',
    updatedAt: DateTime.now().subtract(const Duration(minutes: 3)),
    startedAt: DateTime.now().subtract(const Duration(minutes: 20)),
    realUsage: 12000,
  ),
  Session(
    machineId: 'm-macmini',
    agent: 'claude',
    sessionId: 's3',
    displayName: 'guide',
    state: SessionState.done,
    message: '更新文档说明',
    machineName: 'Mac mini',
    cwd: '/Users/demo/docs/guide',
    lastAssistantMessage: '文档已更新到 v3，并修正了安装步骤里的两处路径错误。',
    source: 'claude-hook',
    updatedAt: DateTime.now().subtract(const Duration(minutes: 8)),
    startedAt: DateTime.now().subtract(const Duration(minutes: 45)),
    realUsage: 42000,
  ),
  Session(
    machineId: 'm-ubuntu',
    agent: 'codex',
    sessionId: 's4',
    displayName: 'analytics',
    state: SessionState.working,
    message: '重构数据统计模块',
    machineName: 'Ubuntu-Server',
    cwd: '/opt/apps/analytics',
    lastAssistantMessage: '正在把聚合查询拆成按日物化视图，下一步会补回填脚本。',
    source: 'codex-file',
    updatedAt: DateTime.now().subtract(const Duration(minutes: 12)),
    startedAt: DateTime.now().subtract(const Duration(hours: 2)),
    realUsage: 256000,
  ),
  Session(
    machineId: 'm-thinkbook',
    agent: 'claude',
    sessionId: 's5',
    displayName: 'api',
    state: SessionState.idle,
    message: '整理接口文档',
    machineName: 'ThinkPad-X1',
    cwd: '/home/demo/docs/api',
    lastAssistantMessage: '',
    source: 'claude-hook',
    updatedAt: DateTime.now().subtract(const Duration(minutes: 30)),
    startedAt: DateTime.now().subtract(const Duration(hours: 3)),
    realUsage: 0,
  ),
  Session(
    machineId: 'm-macbook',
    agent: 'opencode',
    sessionId: 's6',
    displayName: 'dashboard',
    state: SessionState.idle,
    message: '修复样式兼容问题',
    machineName: 'MacBook-Pro',
    cwd: '/Users/demo/web/dashboard',
    lastAssistantMessage: 'Safari 下 flex gap 已改为 margin 方案，视觉对齐了。',
    source: 'codex-file',
    updatedAt: DateTime.now().subtract(const Duration(hours: 1)),
    startedAt: DateTime.now().subtract(const Duration(hours: 1, minutes: 20)),
    realUsage: 3500,
  ),
  Session(
    machineId: 'm-macmini',
    agent: 'codex',
    sessionId: 's7',
    displayName: 'core',
    state: SessionState.idle,
    message: '更新依赖包版本',
    machineName: 'Mac mini',
    cwd: '/Users/demo/project/core',
    lastAssistantMessage: '依赖已升到兼容版本，CI 全绿。',
    source: 'codex-file',
    updatedAt: DateTime.now().subtract(const Duration(hours: 2)),
    startedAt: DateTime.now().subtract(const Duration(hours: 4)),
    realUsage: 18000,
  ),
];
