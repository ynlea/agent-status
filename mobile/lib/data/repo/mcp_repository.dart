import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/mcp_models.dart';
import '../../domain/models.dart';
import '../../ui/widgets/common/global_notice.dart';
import '../../ui/widgets/common/remote_dir_picker.dart';
import '../api/mcp_api.dart';
import '../api/rest_client.dart';
import '../desktop/desktop_monitor.dart';
import '../prefs/active_connection.dart';
import 'optimistic_queue.dart';

/// 网关子页索引常量（桌面端分组放在侧边栏「MCP 网关」下，手机端在网关页顶栏切换）。
const int kMcpTabRouting = 0;
const int kMcpTabServices = 1;
const int kMcpTabClients = 2;
const int kMcpTabProjects = 3;
const int kMcpTabCalls = 4;

/// 解析路由查询参数 `?tab=` 为合法的网关子页索引。
int? parseMcpTabParam(String? raw) {
  final s = (raw ?? '').trim().toLowerCase();
  if (s.isEmpty) return null;
  switch (s) {
    case 'routing':
    case 'live':
    case '0':
      return kMcpTabRouting;
    case 'services':
    case 'service':
    case '1':
      return kMcpTabServices;
    case 'clients':
    case 'client':
    case '2':
      return kMcpTabClients;
    case 'projects':
    case 'project':
    case '3':
      return kMcpTabProjects;
    case 'calls':
    case 'logs':
    case '4':
      return kMcpTabCalls;
    default:
      return null;
  }
}

/// 当前网关页选中的标签页索引（0 实时路由 / 1 工具服务 / 2 客户端 / 3 项目 / 4 调用日志）。
final mcpGatewayTabProvider = StateProvider<int>((ref) => kMcpTabRouting);

/// 当前网关页聚焦的设备 ID（支持通过 `/gateway?machine=<id>` 深链切换）。
final mcpSelectedMachineIdProvider = StateProvider<String?>((ref) => null);

/// 工具服务页设备筛选：null 或空串表示「全部设备」聚合视图，非空表示单台设备视图。
final mcpServicesDeviceFilterProvider = StateProvider<String?>((ref) => null);

/// 桌面端主壳层当前是否正停留在「MCP 网关」分支（用于确保离开侧栏分支时立即断开实时路由连接）。
final mcpGatewayShellVisibleProvider = StateProvider<bool>((ref) => false);

/// 调用日志时间范围（与分析「调用记录」页完全对齐）。
enum McpCallsRange { today, day1, day7, day30, all, custom }

class McpCallsFilter {
  const McpCallsFilter({
    this.range = McpCallsRange.day7,
    this.customFrom,
    this.customTo,
    this.customDateLabel,
    this.machineId = '',
    this.status = '',
    this.upstreamId = '',
    this.projectId = '',
    this.client = '',
    this.keyword = '',
  });

  final McpCallsRange range;
  final DateTime? customFrom;
  final DateTime? customTo;
  final String? customDateLabel;
  final String machineId;
  final String status;
  final String upstreamId;
  final String projectId;
  final String client;
  final String keyword;

  bool get hasCustomDate =>
      range == McpCallsRange.custom && (customFrom != null || customTo != null);

  int get extraFilterCount => [
        status.isNotEmpty,
        upstreamId.isNotEmpty,
        projectId.isNotEmpty,
        client.isNotEmpty,
        hasCustomDate,
      ].where((e) => e).length;

  bool get hasAny =>
      status.isNotEmpty ||
      upstreamId.isNotEmpty ||
      projectId.isNotEmpty ||
      client.isNotEmpty ||
      keyword.trim().isNotEmpty ||
      hasCustomDate;

  (DateTime?, DateTime?) resolveTimeBounds() {
    final now = DateTime.now();
    switch (range) {
      case McpCallsRange.today:
        return (DateTime(now.year, now.month, now.day), now);
      case McpCallsRange.day1:
        return (now.subtract(const Duration(hours: 24)), now);
      case McpCallsRange.day7:
        return (now.subtract(const Duration(days: 7)), now);
      case McpCallsRange.day30:
        return (now.subtract(const Duration(days: 30)), now);
      case McpCallsRange.all:
        return (null, null);
      case McpCallsRange.custom:
        return (customFrom, customTo);
    }
  }

  McpCallsFilter copyWith({
    McpCallsRange? range,
    DateTime? customFrom,
    DateTime? customTo,
    String? customDateLabel,
    bool clearCustomDate = false,
    String? machineId,
    String? status,
    String? upstreamId,
    String? projectId,
    String? client,
    String? keyword,
  }) {
    return McpCallsFilter(
      range: range ?? this.range,
      customFrom: clearCustomDate ? null : (customFrom ?? this.customFrom),
      customTo: clearCustomDate ? null : (customTo ?? this.customTo),
      customDateLabel:
          clearCustomDate ? null : (customDateLabel ?? this.customDateLabel),
      machineId: machineId ?? this.machineId,
      status: status ?? this.status,
      upstreamId: upstreamId ?? this.upstreamId,
      projectId: projectId ?? this.projectId,
      client: client ?? this.client,
      keyword: keyword ?? this.keyword,
    );
  }
}

class McpGatewayState {
  const McpGatewayState({
    this.config,
    this.overview,
    this.machineDetails = const {},
    this.scanResults = const {},
    this.snapshots = const {},
    this.callsPage,
    this.callsFilter = const McpCallsFilter(),
    this.analytics,
    this.loading = false,
    this.callsLoading = false,
    this.busyHint,
    this.error,
    this.initialized = false,
  });

  final MCPConfigSnapshot? config;
  final MCPMachinesOverviewResponse? overview;
  final Map<String, MCPMachineDetailResponse> machineDetails;
  final Map<String, MCPClientScanResult> scanResults;
  final Map<String, List<MCPClientSnapshot>> snapshots;
  final MCPCallsListResponse? callsPage;
  final McpCallsFilter callsFilter;
  final MCPAnalyticsResponse? analytics;
  final bool loading;
  final bool callsLoading;
  final String? busyHint;
  final String? error;
  final bool initialized;

  MCPGatewaySettings get settings =>
      config?.settings ?? const MCPGatewaySettings();
  List<MCPMachineOverviewItem> get machines =>
      overview?.machines ?? const [];

  MCPMachineDetailResponse? detailFor(String machineId) =>
      machineDetails[machineId];

  /// 获取指定设备的客户端接入状态（优先返回最新扫描结果，其次取设备详情快照）。
  List<MCPClientSetupStatus> gatewayClientsForMachine(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return const [];
    final scan = scanResults[mid];
    if (scan != null && scan.clients.isNotEmpty) {
      return scan.clients;
    }
    return machineDetails[mid]?.clientStatuses ?? const [];
  }

  /// 返回已写入网关配置的客户端列表（`configured == true` 或任一候选路径已配置）。
  /// 传入 `machineId` 时仅检查该设备；不传时聚合全部已加载设备并按客户端标识去重。
  List<MCPClientSetupStatus> connectedGatewayClientsFor({String? machineId}) {
    final target = (machineId ?? '').trim();
    final result = <MCPClientSetupStatus>[];
    final seen = <String>{};

    void collect(List<MCPClientSetupStatus> items) {
      for (final item in items) {
        final configured =
            item.configured || item.pathStates.any((p) => p.configured);
        if (!configured) continue;
        final key = item.client.trim().toLowerCase();
        if (key.isNotEmpty && !seen.add(key)) continue;
        result.add(item);
      }
    }

    if (target.isNotEmpty) {
      collect(gatewayClientsForMachine(target));
      return result;
    }

    final machineIds = <String>{
      ...scanResults.keys,
      ...machineDetails.keys,
    };
    for (final mid in machineIds) {
      collect(gatewayClientsForMachine(mid));
    }
    return result;
  }

  /// 当前已加载快照中所有已写入网关配置的客户端列表。
  List<MCPClientSetupStatus> get connectedGatewayClients =>
      connectedGatewayClientsFor();

  /// 是否检测到已有客户端写入了网关配置（供模式切换前后提示重新写入）。
  bool get hasConnectedGatewayClients => connectedGatewayClients.isNotEmpty;

  McpGatewayState copyWith({
    MCPConfigSnapshot? config,
    MCPMachinesOverviewResponse? overview,
    Map<String, MCPMachineDetailResponse>? machineDetails,
    Map<String, MCPClientScanResult>? scanResults,
    Map<String, List<MCPClientSnapshot>>? snapshots,
    MCPCallsListResponse? callsPage,
    McpCallsFilter? callsFilter,
    MCPAnalyticsResponse? analytics,
    bool? loading,
    bool? callsLoading,
    String? busyHint,
    bool clearBusyHint = false,
    String? error,
    bool clearError = false,
    bool? initialized,
  }) {
    return McpGatewayState(
      config: config ?? this.config,
      overview: overview ?? this.overview,
      machineDetails: machineDetails ?? this.machineDetails,
      scanResults: scanResults ?? this.scanResults,
      snapshots: snapshots ?? this.snapshots,
      callsPage: callsPage ?? this.callsPage,
      callsFilter: callsFilter ?? this.callsFilter,
      analytics: analytics ?? this.analytics,
      loading: loading ?? this.loading,
      callsLoading: callsLoading ?? this.callsLoading,
      busyHint: clearBusyHint ? null : (busyHint ?? this.busyHint),
      error: clearError ? null : (error ?? this.error),
      initialized: initialized ?? this.initialized,
    );
  }
}

class McpGatewayRepository extends StateNotifier<McpGatewayState> {
  McpGatewayRepository(this._ref) : super(const McpGatewayState()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _resetForConnectionChange();
        unawaited(refreshAll());
      }
    });
  }

  final Ref _ref;
  Timer? _wsConfigDebounce;
  Timer? _wsCallsDebounce;
  Timer? _wsDetailDebounce;
  final Set<String> _wsPendingDetailMachineIds = <String>{};
  final Set<String> _inFlightDetailLoads = <String>{};
  int _refreshSeq = 0;
  int _connectionEpoch = 0;
  OptimisticIntentCoalescer<Object?> _optimisticQueue =
      OptimisticIntentCoalescer<Object?>();

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);

  void _resetForConnectionChange() {
    _connectionEpoch++;
    _refreshSeq++;
    _wsConfigDebounce?.cancel();
    _wsCallsDebounce?.cancel();
    _wsDetailDebounce?.cancel();
    _wsPendingDetailMachineIds.clear();
    _inFlightDetailLoads.clear();
    _optimisticQueue.dispose();
    _optimisticQueue = OptimisticIntentCoalescer<Object?>();
    // 切换本地/在线模式或服务端地址时清空全部旧网关缓存，防止跨环境串数据。
    try {
      _ref.read(mcpSelectedMachineIdProvider.notifier).state = null;
      _ref.read(mcpServicesDeviceFilterProvider.notifier).state = null;
    } catch (_) {}
    state = const McpGatewayState();
  }

  RestClient? _client() {
    final c = _conn;
    if (!c.canRequestApi) return null;
    return createRestClient(c.baseUrl, c.apiKey);
  }

  /// 供测试注入自定义 RestClient 校验线协议载荷。
  @visibleForTesting
  RestClient createRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  /// 检测本机（或当前连接环境下）已写入 MCP 网关配置的客户端列表。
  /// 供桌面端切换本地/在线模式前后判断是否需要提醒用户前往 MCP 网关页重新写入配置。
  Future<List<MCPClientSetupStatus>> detectConnectedLocalGatewayClients({
    String? machineId,
  }) async {
    final monitorState = _ref.read(desktopMonitorStateProvider);
    final localMid = (machineId ?? '').trim().isNotEmpty
        ? machineId!.trim()
        : monitorState.machineId.trim();

    if (localMid.isNotEmpty) {
      final hasLocalSnapshot = state.scanResults.containsKey(localMid) ||
          state.machineDetails.containsKey(localMid);
      if (hasLocalSnapshot) {
        return state.connectedGatewayClientsFor(machineId: localMid);
      }
    } else if (state.connectedGatewayClients.isNotEmpty) {
      return state.connectedGatewayClients;
    }

    final client = _client();
    if (client == null) {
      return state.connectedGatewayClients;
    }

    final epoch = _connectionEpoch;
    try {
      var targetId = localMid;
      if (targetId.isEmpty) {
        final overview = state.overview ?? await client.fetchMcpMachines();
        for (final m in overview.machines) {
          if (DesktopMonitorController.instance.isLocalMachine(m.machineId)) {
            targetId = m.machineId;
            break;
          }
        }
        if (targetId.isEmpty && overview.machines.length == 1) {
          targetId = overview.machines.first.machineId;
        }
      }
      if (targetId.isEmpty) return state.connectedGatewayClients;
      final detail = await client.fetchMcpMachineDetail(targetId);
      if (mounted && epoch == _connectionEpoch) {
        final nextDetails =
            Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
              ..[targetId] = detail;
        state = state.copyWith(machineDetails: nextDetails);
      }
      return detail.clientStatuses
          .where((c) => c.configured || c.pathStates.any((p) => p.configured))
          .toList();
    } catch (_) {
      return state.connectedGatewayClients;
    }
  }

  @override
  void dispose() {
    _wsConfigDebounce?.cancel();
    _wsCallsDebounce?.cancel();
    _wsDetailDebounce?.cancel();
    _optimisticQueue.dispose();
    super.dispose();
  }

  // ---- WebSocket 增量联动 ----

  void onConfigUpdated({int version = 0, String machineId = ''}) {
    final c = _conn;
    if (!c.canRequestApi || !state.initialized) return;
    final currentVer = state.config?.version ?? 0;
    // 本地已通过写接口响应或前次同步追平至该版本，跳过自身触发的推送回声。
    if (version > 0 && currentVer >= version) return;
    _wsConfigDebounce?.cancel();
    _wsConfigDebounce = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      final latestVer = state.config?.version ?? 0;
      if (version > 0 && latestVer >= version) return;
      unawaited(refreshConfig(silent: true, machineId: machineId));
    });
  }

  void onStatusUpdated(
    String machineId,
    MCPMachineSummary summary, {
    bool? online,
  }) {
    if (!mounted || machineId.isEmpty) return;
    final overview = state.overview;
    if (overview != null) {
      final updatedList = [
        for (final item in overview.machines)
          if (item.machineId == machineId)
            item.copyWith(
              online: online ?? item.online,
              summary: summary,
            )
          else
            item,
      ];
      state = state.copyWith(
        overview: MCPMachinesOverviewResponse(
          configVersion: overview.configVersion,
          machines: updatedList,
        ),
      );
    }
    final detail = state.machineDetails[machineId];
    if (detail != null) {
      final prevSum = detail.summary;
      final nextOnline = online ?? detail.online;
      final runtimeChanged = nextOnline != detail.online ||
          prevSum.activeSessions != summary.activeSessions ||
          prevSum.runningUpstreams != summary.runningUpstreams ||
          prevSum.sleepingUpstreams != summary.sleepingUpstreams ||
          prevSum.failedUpstreams != summary.failedUpstreams ||
          prevSum.upstreamCount != summary.upstreamCount ||
          prevSum.totalTools != summary.totalTools ||
          prevSum.exposedTools != summary.exposedTools ||
          prevSum.configVersion != summary.configVersion ||
          prevSum.pendingSyncSessions != summary.pendingSyncSessions ||
          prevSum.inFlightCalls != summary.inFlightCalls ||
          prevSum.state != summary.state;
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
            ..[machineId] = detail.copyWith(
              online: nextOnline,
              summary: summary,
            );
      state = state.copyWith(machineDetails: nextDetails);
      final c = _conn;
      if (runtimeChanged && c.canRequestApi && state.initialized) {
        _scheduleDetailRefresh(machineId);
      }
    }
  }

  /// 同步主状态通道收到的单机在线态、名称与平台变更，避免网关页设备状态滞后。
  void onMachineUpdated(Machine machine) {
    if (!mounted || _conn.demoMode) return;
    final mid = machine.machineId.trim();
    if (mid.isEmpty) return;
    if (!state.initialized &&
        state.overview == null &&
        state.machineDetails.isEmpty) {
      return;
    }

    var becameOnline = false;
    var overviewChanged = false;
    MCPMachinesOverviewResponse? nextOverview = state.overview;
    final overview = state.overview;
    if (overview != null) {
      var found = false;
      final updatedList = <MCPMachineOverviewItem>[];
      for (final item in overview.machines) {
        if (item.machineId != mid) {
          updatedList.add(item);
          continue;
        }
        found = true;
        final nextName = machine.machineName.trim().isNotEmpty
            ? machine.machineName.trim()
            : item.machineName;
        final nextPlatform = machine.platform.trim().isNotEmpty
            ? machine.platform.trim()
            : item.platform;
        if (!item.online && machine.online) {
          becameOnline = true;
        }
        if (item.online != machine.online ||
            item.machineName != nextName ||
            item.platform != nextPlatform) {
          overviewChanged = true;
          updatedList.add(
            item.copyWith(
              machineName: nextName,
              platform: nextPlatform,
              online: machine.online,
            ),
          );
        } else {
          updatedList.add(item);
        }
      }
      if (!found) {
        overviewChanged = true;
        becameOnline = machine.online;
        updatedList.add(
          MCPMachineOverviewItem(
            machineId: mid,
            machineName: machine.machineName.trim().isNotEmpty
                ? machine.machineName.trim()
                : mid,
            platform: machine.platform.trim(),
            online: machine.online,
            summary: machine.mcpGateway ?? const MCPMachineSummary(),
          ),
        );
      }
      if (overviewChanged) {
        nextOverview = MCPMachinesOverviewResponse(
          configVersion: overview.configVersion,
          machines: updatedList,
        );
      }
    }

    var detailChanged = false;
    Map<String, MCPMachineDetailResponse>? nextDetails;
    final detail = state.machineDetails[mid];
    if (detail != null) {
      final nextName = machine.machineName.trim().isNotEmpty
          ? machine.machineName.trim()
          : detail.machineName;
      final nextPlatform = machine.platform.trim().isNotEmpty
          ? machine.platform.trim()
          : detail.platform;
      if (!detail.online && machine.online) {
        becameOnline = true;
      }
      if (detail.online != machine.online ||
          detail.machineName != nextName ||
          detail.platform != nextPlatform) {
        detailChanged = true;
        nextDetails =
            Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
              ..[mid] = detail.copyWith(
                machineName: nextName,
                platform: nextPlatform,
                online: machine.online,
              );
      }
    }

    if (overviewChanged || detailChanged) {
      state = state.copyWith(
        overview: nextOverview,
        machineDetails: nextDetails,
      );
    }
    if (becameOnline &&
        state.machineDetails.containsKey(mid) &&
        _conn.canRequestApi &&
        state.initialized) {
      _scheduleDetailRefresh(mid);
    }
  }

  /// 将主状态拉取到的权威设备列表同步至网关概览与详情缓存（仅在字段实际变化时写入）。
  void syncMachinesFromStatus(List<Machine> statusMachines) {
    if (!mounted || _conn.demoMode) return;
    if (!state.initialized &&
        state.overview == null &&
        state.machineDetails.isEmpty) {
      return;
    }

    final statusById = <String, Machine>{
      for (final m in statusMachines)
        if (m.machineId.trim().isNotEmpty) m.machineId.trim(): m,
    };

    final reconnectedIds = <String>{};
    var overviewChanged = false;
    MCPMachinesOverviewResponse? nextOverview = state.overview;
    final overview = state.overview;
    if (overview != null) {
      final seen = <String>{};
      final updatedList = <MCPMachineOverviewItem>[];
      for (final item in overview.machines) {
        final sm = statusById[item.machineId];
        if (sm == null) {
          overviewChanged = true;
          continue;
        }
        seen.add(item.machineId);
        final nextName = sm.machineName.trim().isNotEmpty
            ? sm.machineName.trim()
            : item.machineName;
        final nextPlatform = sm.platform.trim().isNotEmpty
            ? sm.platform.trim()
            : item.platform;
        if (!item.online && sm.online) {
          reconnectedIds.add(item.machineId);
        }
        if (item.online != sm.online ||
            item.machineName != nextName ||
            item.platform != nextPlatform) {
          overviewChanged = true;
          updatedList.add(
            item.copyWith(
              machineName: nextName,
              platform: nextPlatform,
              online: sm.online,
            ),
          );
        } else {
          updatedList.add(item);
        }
      }
      for (final sm in statusMachines) {
        final mid = sm.machineId.trim();
        if (mid.isEmpty || seen.contains(mid)) continue;
        overviewChanged = true;
        if (sm.online) {
          reconnectedIds.add(mid);
        }
        updatedList.add(
          MCPMachineOverviewItem(
            machineId: mid,
            machineName:
                sm.machineName.trim().isNotEmpty ? sm.machineName.trim() : mid,
            platform: sm.platform.trim(),
            online: sm.online,
            summary: sm.mcpGateway ?? const MCPMachineSummary(),
          ),
        );
      }
      if (overviewChanged) {
        nextOverview = MCPMachinesOverviewResponse(
          configVersion: overview.configVersion,
          machines: updatedList,
        );
      }
    }

    var detailChanged = false;
    Map<String, MCPMachineDetailResponse>? nextDetails;
    if (state.machineDetails.isNotEmpty) {
      final cloned =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails);
      for (final entry in state.machineDetails.entries) {
        final sm = statusById[entry.key];
        if (sm == null) {
          cloned.remove(entry.key);
          detailChanged = true;
          continue;
        }
        final d = entry.value;
        final nextName = sm.machineName.trim().isNotEmpty
            ? sm.machineName.trim()
            : d.machineName;
        final nextPlatform = sm.platform.trim().isNotEmpty
            ? sm.platform.trim()
            : d.platform;
        if (!d.online && sm.online) {
          reconnectedIds.add(entry.key);
        }
        if (d.online != sm.online ||
            d.machineName != nextName ||
            d.platform != nextPlatform) {
          cloned[entry.key] = d.copyWith(
            machineName: nextName,
            platform: nextPlatform,
            online: sm.online,
          );
          detailChanged = true;
        }
      }
      if (detailChanged) {
        nextDetails = cloned;
      }
    }

    if (overviewChanged || detailChanged) {
      state = state.copyWith(
        overview: nextOverview,
        machineDetails: nextDetails,
      );
    }

    if (reconnectedIds.isNotEmpty && _conn.canRequestApi && state.initialized) {
      final activeDetails = nextDetails ?? state.machineDetails;
      for (final mid in reconnectedIds) {
        if (activeDetails.containsKey(mid)) {
          _scheduleDetailRefresh(mid);
        }
      }
    }
  }

  MCPMachinesOverviewResponse? _mergeDetailsIntoOverview(
    Iterable<MCPMachineDetailResponse> details,
  ) {
    final overview = state.overview;
    if (overview == null) return null;
    final detailById = <String, MCPMachineDetailResponse>{
      for (final d in details)
        if (d.machineId.trim().isNotEmpty) d.machineId.trim(): d,
    };
    if (detailById.isEmpty) return overview;
    var changed = false;
    final seen = <String>{};
    final updatedList = <MCPMachineOverviewItem>[];
    for (final item in overview.machines) {
      final d = detailById[item.machineId];
      if (d == null) {
        updatedList.add(item);
        continue;
      }
      seen.add(item.machineId);
      final nextName =
          d.machineName.trim().isNotEmpty ? d.machineName.trim() : item.machineName;
      final nextPlatform =
          d.platform.trim().isNotEmpty ? d.platform.trim() : item.platform;
      changed = true;
      updatedList.add(
        item.copyWith(
          machineName: nextName,
          platform: nextPlatform,
          online: d.online,
          summary: d.summary,
        ),
      );
    }
    for (final entry in detailById.entries) {
      if (seen.contains(entry.key)) continue;
      final d = entry.value;
      changed = true;
      updatedList.add(
        MCPMachineOverviewItem(
          machineId: entry.key,
          machineName:
              d.machineName.trim().isNotEmpty ? d.machineName.trim() : entry.key,
          platform: d.platform.trim(),
          online: d.online,
          summary: d.summary,
        ),
      );
    }
    if (!changed) return overview;
    return MCPMachinesOverviewResponse(
      configVersion: overview.configVersion,
      machines: updatedList,
    );
  }

  void _scheduleDetailRefresh(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    _wsPendingDetailMachineIds.add(mid);
    _wsDetailDebounce?.cancel();
    _wsDetailDebounce = Timer(const Duration(milliseconds: 650), () {
      if (!mounted) return;
      final pending = _wsPendingDetailMachineIds.toList();
      _wsPendingDetailMachineIds.clear();
      for (final id in pending) {
        unawaited(loadMachineDetail(id, silent: true));
      }
    });
  }

  void onCallsUpdated({String machineId = '', int accepted = 0}) {
    final c = _conn;
    if (!c.canRequestApi || !state.initialized) return;
    _wsCallsDebounce?.cancel();
    _wsCallsDebounce = Timer(const Duration(milliseconds: 900), () {
      if (!mounted) return;
      unawaited(loadCalls(silent: true));
      if (machineId.isNotEmpty && state.machineDetails.containsKey(machineId)) {
        unawaited(loadMachineDetail(machineId, silent: true));
      }
    });
  }

  void onMachineDeleted(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    final nextDetails =
        Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
          ..remove(mid);
    final nextScans = Map<String, MCPClientScanResult>.from(state.scanResults)
      ..remove(mid);
    final nextSnaps =
        Map<String, List<MCPClientSnapshot>>.from(state.snapshots)..remove(mid);
    final nextOverview = state.overview == null
        ? null
        : MCPMachinesOverviewResponse(
            configVersion: state.overview!.configVersion,
            machines: state.overview!.machines
                .where((m) => m.machineId != mid)
                .toList(),
          );
    final nextConfig = state.config?.copyWith(
      deviceOverrides: state.config!.deviceOverrides
          .where((o) => o.machineId != mid)
          .toList(),
      entryTokens: state.config!.entryTokens
          .where((t) => t.machineId != mid)
          .toList(),
    );
    if (_ref.read(mcpSelectedMachineIdProvider) == mid) {
      _ref.read(mcpSelectedMachineIdProvider.notifier).state = null;
    }
    if (_ref.read(mcpServicesDeviceFilterProvider) == mid) {
      _ref.read(mcpServicesDeviceFilterProvider.notifier).state = null;
    }
    state = state.copyWith(
      config: nextConfig,
      overview: nextOverview,
      machineDetails: nextDetails,
      scanResults: nextScans,
      snapshots: nextSnaps,
    );
  }

  // ---- 全量加载与设备详情 ----

  Future<void> ensureInitialized() async {
    if (state.initialized) return;
    await refreshAll();
  }

  Future<void> refreshAll({
    bool silent = false,
    bool includeObservability = true,
  }) async {
    final c = _conn;
    final seq = ++_refreshSeq;
    if (c.demoMode) {
      if (!state.initialized || state.config == null) {
        state = _buildDemoMcpState();
      }
      return;
    }
    if (!c.canRequestApi) {
      if (c.isLocalMode && c.isStarting) {
        state = const McpGatewayState(loading: true, initialized: false);
      } else {
        state = McpGatewayState(
          initialized: true,
          error: c.isLocalMode ? c.error : null,
        );
      }
      return;
    }
    if (!silent) {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final client = createRestClient(c.baseUrl, c.apiKey);
      // 仅等待配置与设备总览两个轻量接口即可结束首屏加载；日志与 7 天统计按需后台补齐。
      final results = await Future.wait<dynamic>([
        client.fetchMcpConfig(),
        client.fetchMcpMachines(),
      ]);
      if (!mounted || seq != _refreshSeq) return;
      final config = results[0] as MCPConfigSnapshot;
      final overview = results[1] as MCPMachinesOverviewResponse;
      state = state.copyWith(
        config: config,
        overview: overview,
        loading: false,
        initialized: true,
        clearError: true,
      );
      _optimisticQueue.reapplyAll();
      final selectedId = _ref.read(mcpSelectedMachineIdProvider);
      final targetId = (selectedId != null &&
              overview.machines.any((m) => m.machineId == selectedId))
          ? selectedId
          : (overview.machines.isNotEmpty
              ? overview.machines.first.machineId
              : null);
      if (targetId != null) {
        if (selectedId != targetId) {
          _ref.read(mcpSelectedMachineIdProvider.notifier).state = targetId;
        }
        unawaited(loadMachineDetail(targetId, silent: true));
      }
      if (includeObservability) {
        unawaited(loadCalls(silent: true));
        if (_ref.read(mcpGatewayTabProvider) == kMcpTabCalls ||
            state.analytics != null) {
          unawaited(loadAnalytics(silent: true));
        }
      }
    } catch (e) {
      if (!mounted || seq != _refreshSeq) return;
      state = state.copyWith(
        loading: false,
        initialized: true,
        error: silent ? state.error : _friendlyError(e),
      );
    }
  }

  /// 仅刷新配置快照（及可选目标设备详情），不触碰调用日志与 7 天统计重查询。
  Future<void> refreshConfig({
    bool silent = true,
    String machineId = '',
  }) async {
    final c = _conn;
    if (!c.canRequestApi) return;
    final client = _client();
    if (client == null) return;
    final epoch = _connectionEpoch;
    try {
      final config = await client.fetchMcpConfig();
      if (!mounted || epoch != _connectionEpoch) return;
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails);
      for (final ov in config.deviceOverrides) {
        final existing = nextDetails[ov.machineId];
        if (existing != null) {
          nextDetails[ov.machineId] = existing.copyWith(
            configVersion: config.version,
            override: ov,
          );
        }
      }
      final nextOverview = state.overview == null
          ? null
          : MCPMachinesOverviewResponse(
              configVersion: config.version,
              machines: state.overview!.machines,
            );
      state = state.copyWith(
        config: config,
        overview: nextOverview,
        machineDetails: nextDetails,
        initialized: true,
      );
      _optimisticQueue.reapplyAll();
      final mid = machineId.trim();
      if (mid.isNotEmpty && state.machineDetails.containsKey(mid)) {
        unawaited(loadMachineDetail(mid, silent: true));
      }
    } catch (e) {
      if (!silent && mounted && epoch == _connectionEpoch) {
        state = state.copyWith(error: _friendlyError(e));
      }
    }
  }

  Future<void> loadAnalytics({
    bool silent = false,
    McpCallsFilter? filter,
  }) async {
    final activeFilter = filter ?? state.callsFilter;
    if (_conn.demoMode) {
      if (!state.initialized) state = _buildDemoMcpState();
      state = state.copyWith(
        analytics: _demoAnalytics(machineId: activeFilter.machineId),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    final epoch = _connectionEpoch;
    final (from, to) = activeFilter.resolveTimeBounds();
    try {
      final analytics = await client.fetchMcpAnalytics(
        from: from,
        to: to,
        machineId: activeFilter.machineId,
        client: activeFilter.client,
        projectId: activeFilter.projectId,
        upstreamId: activeFilter.upstreamId,
        groupBy: 'tool',
        limit: 12,
      );
      if (!mounted || epoch != _connectionEpoch) return;
      state = state.copyWith(analytics: analytics);
    } catch (e) {
      if (!silent && mounted && epoch == _connectionEpoch) {
        state = state.copyWith(error: _friendlyError(e));
      }
    }
  }

  Future<MCPMachineDetailResponse?> loadMachineDetail(
    String machineId, {
    bool silent = false,
  }) async {
    final mid = machineId.trim();
    if (mid.isEmpty) return null;
    if (_conn.demoMode) {
      if (!state.initialized) state = _buildDemoMcpState();
      return state.machineDetails[mid];
    }
    final client = _client();
    if (client == null) return null;
    final epoch = _connectionEpoch;
    try {
      final detail = await client.fetchMcpMachineDetail(mid);
      if (!mounted || epoch != _connectionEpoch) return detail;
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
            ..[mid] = detail;
      state = state.copyWith(
        overview: _mergeDetailsIntoOverview([detail]),
        machineDetails: nextDetails,
      );
      _optimisticQueue.reapplyAll();
      return detail;
    } catch (e) {
      if (!silent && mounted && epoch == _connectionEpoch) {
        state = state.copyWith(error: _friendlyError(e));
      }
      return null;
    }
  }

  /// 并发拉取多台设备的运行态详情，供工具服务页「全部设备」聚合展示使用。
  Future<void> loadAllMachineDetails({
    bool silent = true,
    bool onlyMissing = false,
  }) async {
    if (_conn.demoMode) {
      if (!state.initialized) state = _buildDemoMcpState();
      return;
    }
    final client = _client();
    if (client == null) return;
    final epoch = _connectionEpoch;
    final targetIds = <String>[
      for (final m in state.machines)
        if (m.machineId.trim().isNotEmpty &&
            (!onlyMissing || !state.machineDetails.containsKey(m.machineId)) &&
            !_inFlightDetailLoads.contains(m.machineId))
          m.machineId.trim(),
    ];
    if (targetIds.isEmpty) return;

    _inFlightDetailLoads.addAll(targetIds);
    try {
      final fetched = await Future.wait<MCPMachineDetailResponse?>(
        targetIds.map((mid) async {
          try {
            return await client.fetchMcpMachineDetail(mid);
          } catch (e) {
            if (!silent && mounted && epoch == _connectionEpoch) {
              state = state.copyWith(error: _friendlyError(e));
            }
            return null;
          }
        }),
      );
      if (!mounted || epoch != _connectionEpoch) return;
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails);
      var changed = false;
      final loadedDetails = <MCPMachineDetailResponse>[];
      for (var i = 0; i < targetIds.length; i++) {
        final detail = fetched[i];
        if (detail != null) {
          nextDetails[targetIds[i]] = detail;
          loadedDetails.add(detail);
          changed = true;
        }
      }
      if (changed) {
        state = state.copyWith(
          overview: _mergeDetailsIntoOverview(loadedDetails),
          machineDetails: nextDetails,
        );
        _optimisticQueue.reapplyAll();
      }
    } finally {
      if (epoch == _connectionEpoch) {
        _inFlightDetailLoads.removeAll(targetIds);
      }
    }
  }

  Future<void> loadCalls({
    McpCallsFilter? filter,
    bool silent = false,
    bool refreshAnalytics = false,
  }) async {
    final nextFilter = filter ?? state.callsFilter;
    final filterChanged = filter != null;
    if (filterChanged) {
      state = state.copyWith(callsFilter: nextFilter);
    }
    if (_conn.demoMode) {
      if (!state.initialized) state = _buildDemoMcpState();
      state = state.copyWith(
        callsPage: _filterDemoCalls(nextFilter),
        analytics: _demoAnalytics(machineId: nextFilter.machineId),
        callsLoading: false,
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    final epoch = _connectionEpoch;
    if (!silent) {
      state = state.copyWith(callsLoading: true);
    }
    if (filterChanged || refreshAnalytics) {
      unawaited(loadAnalytics(silent: true, filter: nextFilter));
    }
    final (from, to) = nextFilter.resolveTimeBounds();
    try {
      final page = await client.fetchMcpCalls(
        machineId: nextFilter.machineId,
        status: nextFilter.status,
        upstreamId: nextFilter.upstreamId,
        projectId: nextFilter.projectId,
        client: nextFilter.client,
        keyword: nextFilter.keyword,
        from: from,
        to: to,
        limit: 50,
      );
      if (!mounted || epoch != _connectionEpoch) return;
      state = state.copyWith(callsPage: page, callsLoading: false);
    } catch (e) {
      if (!mounted || epoch != _connectionEpoch) return;
      state = state.copyWith(
        callsLoading: false,
        error: silent ? state.error : _friendlyError(e),
      );
    }
  }

  Future<void> loadMoreCalls() async {
    final cur = state.callsPage;
    if (cur == null || !cur.hasMore || state.callsLoading) return;
    if (_conn.demoMode) return;
    final client = _client();
    if (client == null) return;
    final epoch = _connectionEpoch;
    final f = state.callsFilter;
    final (from, to) = f.resolveTimeBounds();
    state = state.copyWith(callsLoading: true);
    try {
      final next = await client.fetchMcpCalls(
        machineId: f.machineId,
        status: f.status,
        upstreamId: f.upstreamId,
        projectId: f.projectId,
        client: f.client,
        keyword: f.keyword,
        from: from,
        to: to,
        limit: 50,
        offset: cur.items.length,
      );
      if (!mounted || epoch != _connectionEpoch) return;
      final seen = <String>{for (final it in cur.items) it.callId};
      final merged = <MCPCallSummary>[
        ...cur.items,
        for (final it in next.items)
          if (seen.add(it.callId)) it,
      ];
      state = state.copyWith(
        callsPage: MCPCallsListResponse(
          items: merged,
          total: next.total,
          limit: next.limit,
          offset: next.offset,
          hasMore: next.hasMore,
          counts: next.counts,
        ),
        callsLoading: false,
      );
    } catch (e) {
      if (!mounted || epoch != _connectionEpoch) return;
      state = state.copyWith(
        callsLoading: false,
        error: _friendlyError(e),
      );
    }
  }

  Future<int> clearCalls({String? machineId}) async {
    if (_conn.demoMode) {
      final mid = (machineId ?? '').trim();
      final cur = state.callsPage?.items ?? const <MCPCallSummary>[];
      final remaining = mid.isEmpty
          ? const <MCPCallSummary>[]
          : cur.where((c) => c.machineId != mid).toList();
      final removed = cur.length - remaining.length;
      state = state.copyWith(
        callsPage: MCPCallsListResponse(
          items: remaining,
          total: remaining.length,
          limit: 50,
          offset: 0,
          hasMore: false,
          counts: MCPCallStatusCounts(
            all: remaining.length,
            ok: remaining.where((c) => c.status == kMCPCallStatusOK).length,
            toolError: remaining
                .where((c) => c.status == kMCPCallStatusToolError)
                .length,
            failed:
                remaining.where((c) => c.status == kMCPCallStatusFailed).length,
            blocked: remaining
                .where((c) => c.status == kMCPCallStatusBlocked)
                .length,
            cancelled: remaining
                .where((c) => c.status == kMCPCallStatusCancelled)
                .length,
          ),
        ),
      );
      return removed;
    }
    final client = _client();
    if (client == null) return 0;
    var deleted = 0;
    await _runBusy('正在清理调用日志…', () async {
      deleted = await client.deleteMcpCalls(machineId: machineId);
      await loadCalls(silent: true);
    });
    return deleted;
  }

  // ---- 配置变更操作（直用写接口返回值做局部增量更新，不再阻塞全量刷新） ----

  List<T> _upsertList<T>(
    List<T> source,
    T item,
    bool Function(T existing) matches,
  ) {
    final idx = source.indexWhere(matches);
    if (idx < 0) return [...source, item];
    final next = List<T>.from(source);
    next[idx] = item;
    return next;
  }

  void _applyConfigPatch(
    MCPConfigSnapshot Function(MCPConfigSnapshot cur) transform, {
    int version = 0,
    Map<String, MCPMachineDetailResponse>? machineDetails,
  }) {
    final cur = state.config;
    if (cur == null) {
      if (machineDetails != null) {
        state = state.copyWith(machineDetails: machineDetails);
      }
      unawaited(refreshConfig(silent: true));
      return;
    }
    final nextVer = version > cur.version
        ? version
        : (version > 0 ? version : cur.version + 1);
    final nextConfig = transform(cur).copyWith(
      version: nextVer,
      updatedAt: DateTime.now(),
    );
    final nextOverview = state.overview == null
        ? null
        : MCPMachinesOverviewResponse(
            configVersion: nextVer > state.overview!.configVersion
                ? nextVer
                : state.overview!.configVersion,
            machines: state.overview!.machines,
          );
    state = state.copyWith(
      config: nextConfig,
      overview: nextOverview,
      machineDetails: machineDetails,
      clearError: true,
    );
  }

  Map<String, MCPMachineDetailResponse> _pruneServiceRuntimes(
    bool Function(MCPUpstreamRuntime rt) shouldRemove,
  ) {
    if (state.machineDetails.isEmpty) return state.machineDetails;
    var changed = false;
    final nextDetails =
        Map<String, MCPMachineDetailResponse>.from(state.machineDetails);
    for (final entry in state.machineDetails.entries) {
      final filtered =
          entry.value.upstreams.where((r) => !shouldRemove(r)).toList();
      if (filtered.length != entry.value.upstreams.length) {
        changed = true;
        nextDetails[entry.key] = entry.value.copyWith(upstreams: filtered);
      }
    }
    return changed ? nextDetails : state.machineDetails;
  }

  Map<String, MCPMachineDetailResponse> _mergeDeviceOverrideIntoDetails(
    MCPDeviceOverride saved, {
    int version = 0,
    Map<String, MCPMachineDetailResponse>? baseDetails,
  }) {
    final source = baseDetails ?? state.machineDetails;
    final detail = source[saved.machineId];
    if (detail == null) return source;
    final localIds = {for (final u in saved.localUpstreams) u.id};
    final nextRuntimes = detail.upstreams
        .where((r) => !r.localOnly || localIds.contains(r.upstreamId))
        .toList();
    final nextDetails = Map<String, MCPMachineDetailResponse>.from(source);
    nextDetails[saved.machineId] = detail.copyWith(
      configVersion: version > 0 ? version : detail.configVersion,
      override: saved,
      upstreams: nextRuntimes,
    );
    return nextDetails;
  }

  MCPEntryToken _maskEntryTokenMeta(MCPEntryToken tok) => MCPEntryToken(
        id: tok.id,
        name: tok.name,
        tokenSuffix: tok.tokenSuffix,
        agent: tok.agent,
        clientKind: tok.clientKind,
        color: tok.color,
        machineId: tok.machineId,
        isDefault: tok.isDefault,
        createdAt: tok.createdAt,
        updatedAt: tok.updatedAt,
      );

  void _reportOptimisticError(String actionLabel, Object error) {
    final msg = _friendlyError(error);
    if (mounted) {
      state = state.copyWith(error: msg);
    }
    showGlobalNotice('$actionLabel失败：$msg', isError: true);
  }

  bool _sameUpstreamToggleState(
    MCPUpstreamTemplate a,
    MCPUpstreamTemplate b,
  ) {
    return a.enabled == b.enabled &&
        listEquals(a.agents.only, b.agents.only) &&
        listEquals(a.agents.deny, b.agents.deny);
  }

  MCPUpstreamTemplate _resolveLatestGlobalUpstream(
    MCPUpstreamTemplate fallback,
  ) {
    final list = state.config?.upstreams;
    if (list != null) {
      for (final u in list) {
        if (u.id == fallback.id) return u;
      }
    }
    return fallback;
  }

  MCPUpstreamTemplate _resolveLatestProjectUpstream(
    String projectId,
    MCPUpstreamTemplate fallback,
  ) {
    final projects = state.config?.projects;
    if (projects != null) {
      for (final p in projects) {
        if (p.id == projectId) {
          for (final u in p.upstreams) {
            if (u.id == fallback.id) return u;
          }
        }
      }
    }
    return fallback;
  }

  Future<void> updateSettings(
    MCPGatewaySettings settings, {
    bool optimistic = false,
  }) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          settings: settings.copyWith(updatedAt: DateTime.now()),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    if (optimistic && state.config != null) {
      final confirmed = state.config!.settings;
      await _optimisticQueue.submit(
        key: 'settings',
        currentConfirmed: confirmed,
        desired: settings,
        equals: (a, b) =>
            jsonEncode((a as MCPGatewaySettings).toJson()) ==
            jsonEncode((b as MCPGatewaySettings).toJson()),
        applyLocal: (raw) {
          if (!mounted || state.config == null) return;
          final val = raw as MCPGatewaySettings;
          state = state.copyWith(
            config: state.config!.copyWith(settings: val),
            clearError: true,
          );
        },
        execute: (raw) async {
          final target = raw as MCPGatewaySettings;
          final resp = await client.updateMcpSettings(target);
          if (!mounted) return;
          final saved = resp.settings ?? target;
          _applyConfigPatch(
            (cur) => cur.copyWith(settings: saved),
            version: resp.version,
          );
        },
        onError: (e, _) => _reportOptimisticError('保存网关策略', e),
      );
      return;
    }
    await _runBusy('正在保存全局网关策略…', () async {
      final resp = await client.updateMcpSettings(settings);
      if (!mounted) return;
      final saved = resp.settings ?? settings;
      _applyConfigPatch(
        (cur) => cur.copyWith(settings: saved),
        version: resp.version,
      );
    });
  }

  Future<void> upsertGlobalUpstream(MCPUpstreamTemplate upstream) async {
    final normalized = upstream.copyWith(
      scope: kMCPScopeGlobal,
      updatedAt: DateTime.now(),
    );
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          upstreams: _upsertList(
            cur.upstreams,
            normalized,
            (u) => u.id == normalized.id,
          ),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在保存全局服务 ${upstream.displayTitle}…', () async {
      final resp = await client.upsertMcpUpstream(upstream);
      if (!mounted) return;
      final saved = resp.upstream ?? normalized;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          upstreams: _upsertList(
            cur.upstreams,
            saved,
            (u) => u.id == saved.id,
          ),
        ),
        version: resp.version,
      );
    });
  }

  Future<void> toggleGlobalUpstream(
    MCPUpstreamTemplate upstream,
    bool enabled,
  ) async {
    final base = _resolveLatestGlobalUpstream(upstream);
    final toggled = base.copyWith(
      scope: kMCPScopeGlobal,
      enabled: enabled,
      updatedAt: DateTime.now(),
    );
    if (_conn.demoMode) {
      await upsertGlobalUpstream(toggled);
      return;
    }
    final client = _client();
    if (client == null) return;
    await _optimisticQueue.submit(
      key: 'global_upstream:${base.id}',
      currentConfirmed: base,
      desired: toggled,
      equals: (a, b) => _sameUpstreamToggleState(
        a as MCPUpstreamTemplate,
        b as MCPUpstreamTemplate,
      ),
      applyLocal: (raw) {
        if (!mounted || state.config == null) return;
        final val = raw as MCPUpstreamTemplate;
        state = state.copyWith(
          config: state.config!.copyWith(
            upstreams: _upsertList(
              state.config!.upstreams,
              val,
              (u) => u.id == val.id,
            ),
          ),
          clearError: true,
        );
      },
      execute: (raw) async {
        final target = raw as MCPUpstreamTemplate;
        final resp = await client.upsertMcpUpstream(target);
        if (!mounted) return;
        final saved = resp.upstream ?? target;
        _applyConfigPatch(
          (cur) => cur.copyWith(
            upstreams: _upsertList(
              cur.upstreams,
              saved,
              (u) => u.id == saved.id,
            ),
          ),
          version: resp.version,
        );
      },
      onError: (e, _) =>
          _reportOptimisticError('切换 ${base.displayTitle} 状态', e),
    );
  }

  /// 快捷更新某个全局 MCP 服务对指定代理的可见性（走专用局部更新接口原子合并，避免全量 PUT 覆盖并发修改）。
  Future<void> setGlobalUpstreamAgentVisibility(
    MCPUpstreamTemplate upstream,
    String clientId,
    bool enabled, {
    bool clearDeviceOverrides = false,
  }) async {
    final base = _resolveLatestGlobalUpstream(upstream);
    final item = MCPAgentVisibilityBatchItem(
      scope: kMCPScopeGlobal,
      upstreamId: base.id,
      enabled: enabled,
      clearDeviceOverride: clearDeviceOverrides,
    );
    final normClient = normalizeMcpVisibilityAgentId(clientId);
    await _submitAgentVisibilityMutation(
      clientId: clientId,
      items: [item],
      queueKey: 'agent_vis:$normClient:${item.targetKey}',
      actionLabel: '更新 ${base.displayTitle} 可见性',
    );
  }

  /// 快捷更新或清除单台设备对某个全局 MCP 服务的代理可见性覆写（不影响全局基线）。
  Future<void> setDeviceUpstreamAgentVisibilityOverride(
    String machineId,
    MCPUpstreamTemplate upstream,
    String clientId,
    bool enabled, {
    bool clear = false,
  }) async {
    final mid = machineId.trim();
    if (mid.isEmpty || mid == '*') {
      await setGlobalUpstreamAgentVisibility(upstream, clientId, enabled);
      return;
    }
    final base = _resolveLatestGlobalUpstream(upstream);
    final item = MCPAgentVisibilityBatchItem(
      scope: base.scope.trim().isEmpty ? kMCPScopeGlobal : base.scope.trim(),
      machineId: mid,
      upstreamId: base.id,
      enabled: enabled,
      clearDeviceOverride: clear,
    );
    final normClient = normalizeMcpVisibilityAgentId(clientId);
    await _submitAgentVisibilityMutation(
      clientId: clientId,
      items: [item],
      queueKey: 'agent_vis:$normClient:${item.targetKey}',
      actionLabel: clear
          ? '恢复 ${base.displayTitle} 全局可见性'
          : '覆写 ${base.displayTitle} 本机可见性',
    );
  }

  /// 快捷更新某台设备的本机 MCP 服务对指定代理的可见性（走专用局部更新接口原子合并，不覆盖同机其他配置）。
  Future<void> setDeviceLocalUpstreamAgentVisibility(
    String machineId,
    MCPUpstreamTemplate localUpstream,
    String clientId,
    bool enabled,
  ) async {
    final existing = state.detailFor(machineId)?.override ??
        state.config?.overrideFor(machineId) ??
        MCPDeviceOverride(machineId: machineId);
    final currentLocal = existing.localUpstreams.firstWhere(
      (u) => u.id == localUpstream.id && u.scope == localUpstream.scope,
      orElse: () => localUpstream,
    );
    final item = MCPAgentVisibilityBatchItem(
      scope: 'device_local',
      machineId: machineId.trim(),
      upstreamId: currentLocal.id,
      enabled: enabled,
    );
    final normClient = normalizeMcpVisibilityAgentId(clientId);
    await _submitAgentVisibilityMutation(
      clientId: clientId,
      items: [item],
      queueKey: 'agent_vis:$normClient:${item.targetKey}',
      actionLabel: '更新 ${currentLocal.displayTitle} 可见性',
    );
  }

  /// 快捷开关某台设备的本机 MCP 服务（从最新状态派生，避免快速连点相互覆盖）。
  Future<void> toggleLocalUpstreamOnMachine(
    String machineId,
    String upstreamId,
    bool enabled,
  ) async {
    final existing = state.detailFor(machineId)?.override ??
        state.config?.overrideFor(machineId) ??
        MCPDeviceOverride(machineId: machineId);
    final nextList = [
      for (final u in existing.localUpstreams)
        u.id == upstreamId
            ? u.copyWith(enabled: enabled, updatedAt: DateTime.now())
            : u,
    ];
    await upsertDeviceOverride(
      existing.copyWith(localUpstreams: nextList),
      optimistic: true,
      actionLabel: '切换本机服务 $upstreamId',
    );
  }

  /// 快捷开关某台设备对单个服务的字段级覆写（乐观更新 + 单机串行合并）。
  Future<void> toggleFieldOverrideOnMachine(
    String machineId,
    String serviceId,
    MCPUpstreamOverride existingOverride,
    bool enabled,
  ) async {
    final ov = state.detailFor(machineId)?.override ??
        state.config?.overrideFor(machineId) ??
        MCPDeviceOverride(machineId: machineId);
    final current = ov.upstreamOverrides[serviceId] ?? existingOverride;
    final nextMap = Map<String, MCPUpstreamOverride>.from(ov.upstreamOverrides);
    nextMap[serviceId] = current.copyWith(enabled: enabled);
    await upsertDeviceOverride(
      ov.copyWith(upstreamOverrides: nextMap),
      optimistic: true,
      actionLabel: '切换设备覆写状态',
    );
  }

  /// 批量设置多个全局或本机 MCP 服务对单个代理的可见性（单次乐观切换 + 单次批量接口提交）。
  Future<void> batchSetAgentVisibility({
    required String clientId,
    required List<MCPAgentVisibilityBatchItem> items,
  }) async {
    if (items.isEmpty) return;
    final normClient = normalizeMcpVisibilityAgentId(clientId);
    await _submitAgentVisibilityMutation(
      clientId: clientId,
      items: items,
      queueKey: 'batch_agent_vis:$normClient',
      actionLabel: '批量更新服务可见性',
    );
  }

  /// 单项与批量代理可见性统一走原子局部更新接口，支持连点终态合并与精确单条/单批回滚。
  Future<void> _submitAgentVisibilityMutation({
    required String clientId,
    required List<MCPAgentVisibilityBatchItem> items,
    required String queueKey,
    required String actionLabel,
  }) async {
    if (items.isEmpty) return;
    final cfg = state.config;
    final normClient = normalizeMcpVisibilityAgentId(clientId);
    final touchedMachineIds = <String>{
      for (final item in items)
        if ((item.scope == 'device_local' || item.isDeviceScopedOverride) &&
            item.machineId.trim().isNotEmpty)
          item.machineId.trim(),
    };

    void applyTargets(
      Map<String, bool> targets, {
      Map<String, bool?> deviceOverrideOps = const {},
      Map<String, MCPAgentVisibilityRules>? restoreGlobalRules,
      Map<String, MCPAgentVisibilityRules>? restoreLocalRules,
      Map<String, Map<String, bool>>? restoreDeviceAgentOverrides,
    }) {
      if (!mounted || state.config == null) return;
      final cur = state.config!;
      final nextGlobals = [
        for (final u in cur.upstreams)
          () {
            final gk = 'global:${u.id.trim().toLowerCase()}';
            if (restoreGlobalRules != null &&
                restoreGlobalRules.containsKey(gk)) {
              return u.copyWith(agents: restoreGlobalRules[gk]!);
            }
            if (targets.containsKey(gk)) {
              return u.copyWith(
                agents: u.agents.withAgentEnabled(clientId, targets[gk]!),
                updatedAt: DateTime.now(),
              );
            }
            return u;
          }(),
      ];

      var nextDetails = state.machineDetails;
      final nextOverrides = List<MCPDeviceOverride>.from(cur.deviceOverrides);

      for (final mid in touchedMachineIds) {
        final baseOv = nextDetails[mid]?.override ??
            cur.overrideFor(mid) ??
            MCPDeviceOverride(machineId: mid);
        var changed = false;
        final nextLocals = [
          for (final u in baseOv.localUpstreams)
            () {
              final lk = 'device_local:$mid:${u.id.trim().toLowerCase()}';
              if (restoreLocalRules != null &&
                  restoreLocalRules.containsKey(lk)) {
                changed = true;
                return u.copyWith(agents: restoreLocalRules[lk]!);
              }
              if (targets.containsKey(lk)) {
                changed = true;
                return u.copyWith(
                  agents: u.agents.withAgentEnabled(clientId, targets[lk]!),
                  updatedAt: DateTime.now(),
                );
              }
              return u;
            }(),
        ];

        final nextUpstreamOvs =
            Map<String, MCPUpstreamOverride>.from(baseOv.upstreamOverrides);
        if (restoreDeviceAgentOverrides != null) {
          for (final entry in restoreDeviceAgentOverrides.entries) {
            if (!entry.key.startsWith('$mid|')) continue;
            final sid = entry.key.substring(mid.length + 1);
            final existingUpOv = nextUpstreamOvs[sid];
            if (entry.value.isEmpty) {
              if (existingUpOv != null) {
                final updated = existingUpOv.copyWith(agentOverrides: const {});
                if (updated.isEmpty) {
                  nextUpstreamOvs.remove(sid);
                } else {
                  nextUpstreamOvs[sid] = updated;
                }
                changed = true;
              }
            } else {
              nextUpstreamOvs[sid] = (existingUpOv ?? const MCPUpstreamOverride())
                  .copyWith(agentOverrides: Map<String, bool>.from(entry.value));
              changed = true;
            }
          }
        } else {
          for (final item in items) {
            if (!item.isDeviceScopedOverride || item.machineId.trim() != mid) {
              continue;
            }
            final sid = item.serviceId;
            final opVal = deviceOverrideOps[item.targetKey];
            final existingUpOv =
                nextUpstreamOvs[sid] ?? const MCPUpstreamOverride();
            final nextAgentMap =
                Map<String, bool>.from(existingUpOv.agentOverrides);
            if (opVal == null) {
              nextAgentMap.remove(normClient);
            } else {
              nextAgentMap[normClient] = opVal;
            }
            final updatedUpOv =
                existingUpOv.copyWith(agentOverrides: nextAgentMap);
            if (updatedUpOv.isEmpty) {
              nextUpstreamOvs.remove(sid);
            } else {
              nextUpstreamOvs[sid] = updatedUpOv;
            }
            changed = true;
          }
        }

        if (!changed) continue;
        final updatedOv = baseOv.copyWith(
          localUpstreams: nextLocals,
          upstreamOverrides: nextUpstreamOvs,
          updatedAt: DateTime.now(),
        );
        final idx = nextOverrides.indexWhere((o) => o.machineId == mid);
        if (idx >= 0) {
          nextOverrides[idx] = updatedOv;
        } else {
          nextOverrides.add(updatedOv);
        }
        nextDetails = _mergeDeviceOverrideIntoDetails(
          updatedOv,
          baseDetails: nextDetails,
        );
      }

      state = state.copyWith(
        config: cur.copyWith(
          upstreams: nextGlobals,
          deviceOverrides: nextOverrides,
        ),
        machineDetails: nextDetails,
        clearError: true,
      );
    }

    final targetMap = <String, bool>{
      for (final item in items)
        if (!item.isDeviceScopedOverride) item.targetKey: item.enabled,
    };
    final deviceOverrideOps = <String, bool?>{
      for (final item in items)
        if (item.isDeviceScopedOverride)
          item.targetKey: item.clearDeviceOverride ? null : item.enabled,
    };

    if (_conn.demoMode) {
      applyTargets(targetMap, deviceOverrideOps: deviceOverrideOps);
      return;
    }
    final client = _client();
    if (client == null || cfg == null) return;

    // 捕获本次涉及条目的原始可见性规则与单机覆写映射，用于失败时精确回滚。
    final baselineGlobalRules = <String, MCPAgentVisibilityRules>{};
    final baselineLocalRules = <String, MCPAgentVisibilityRules>{};
    final baselineDeviceAgentOverrides = <String, Map<String, bool>>{};
    final currentMap = <String, bool>{};
    final currentOverrideOps = <String, bool?>{};
    for (final item in items) {
      final k = item.targetKey;
      if (item.scope == 'device_local') {
        final ov = state.detailFor(item.machineId)?.override ??
            cfg.overrideFor(item.machineId);
        for (final u in ov?.localUpstreams ?? const <MCPUpstreamTemplate>[]) {
          if (u.id.trim().toLowerCase() ==
              item.upstreamId.trim().toLowerCase()) {
            baselineLocalRules[k] = u.agents;
            currentMap[k] = u.agents.isVisibleTo(clientId);
            break;
          }
        }
      } else if (item.isDeviceScopedOverride) {
        final mid = item.machineId.trim();
        final ov = state.detailFor(mid)?.override ?? cfg.overrideFor(mid);
        final existingMap =
            ov?.upstreamOverrides[item.serviceId]?.agentOverrides ?? const {};
        baselineDeviceAgentOverrides['$mid|${item.serviceId}'] =
            Map<String, bool>.from(existingMap);
        currentOverrideOps[k] = existingMap[normClient];
      } else {
        for (final u in cfg.upstreams) {
          if (u.id.trim().toLowerCase() ==
              item.upstreamId.trim().toLowerCase()) {
            baselineGlobalRules[k] = u.agents;
            currentMap[k] = u.agents.isVisibleTo(clientId);
            break;
          }
        }
      }
    }

    final confirmedIntent = _BatchAgentVisibilityIntent(
      items: [
        for (final item in items)
          MCPAgentVisibilityBatchItem(
            scope: item.scope,
            machineId: item.machineId,
            upstreamId: item.upstreamId,
            enabled: currentMap[item.targetKey] ??
                currentOverrideOps[item.targetKey] ??
                !item.enabled,
            clearDeviceOverride: item.isDeviceScopedOverride &&
                currentOverrideOps[item.targetKey] == null,
          ),
      ],
      targets: currentMap,
      deviceOverrideOps: currentOverrideOps,
      isRollbackBaseline: true,
      baselineGlobalRules: baselineGlobalRules,
      baselineLocalRules: baselineLocalRules,
      baselineDeviceAgentOverrides: baselineDeviceAgentOverrides,
    );
    final desiredIntent = _BatchAgentVisibilityIntent(
      items: items,
      targets: targetMap,
      deviceOverrideOps: deviceOverrideOps,
      isRollbackBaseline: false,
      baselineGlobalRules: baselineGlobalRules,
      baselineLocalRules: baselineLocalRules,
      baselineDeviceAgentOverrides: baselineDeviceAgentOverrides,
    );

    await _optimisticQueue.submit(
      key: queueKey,
      currentConfirmed: confirmedIntent,
      desired: desiredIntent,
      equals: (a, b) {
        final ia = a as _BatchAgentVisibilityIntent;
        final ib = b as _BatchAgentVisibilityIntent;
        return mapEquals(ia.targets, ib.targets) &&
            mapEquals(ia.deviceOverrideOps, ib.deviceOverrideOps);
      },
      applyLocal: (raw) {
        final intent = raw as _BatchAgentVisibilityIntent;
        if (intent.isRollbackBaseline) {
          applyTargets(
            intent.targets,
            deviceOverrideOps: intent.deviceOverrideOps,
            restoreGlobalRules: intent.baselineGlobalRules,
            restoreLocalRules: intent.baselineLocalRules,
            restoreDeviceAgentOverrides: intent.baselineDeviceAgentOverrides,
          );
        } else {
          applyTargets(
            intent.targets,
            deviceOverrideOps: intent.deviceOverrideOps,
          );
        }
      },
      execute: (raw) async {
        final intent = raw as _BatchAgentVisibilityIntent;
        final resp = await client.batchUpdateMcpAgentVisibility(
          clientId: clientId,
          items: intent.items,
        );
        if (!mounted) return;
        var nextDetails = state.machineDetails;
        for (final ov in resp.updatedOverrides) {
          nextDetails = _mergeDeviceOverrideIntoDetails(
            ov,
            version: resp.version,
            baseDetails: nextDetails,
          );
        }
        _applyConfigPatch(
          (cur) {
            var nextGlobals = cur.upstreams;
            for (final u in resp.updatedUpstreams) {
              nextGlobals = _upsertList(nextGlobals, u, (x) => x.id == u.id);
            }
            var nextOverrides = cur.deviceOverrides;
            for (final ov in resp.updatedOverrides) {
              nextOverrides = _upsertList(
                nextOverrides,
                ov,
                (x) => x.machineId == ov.machineId,
              );
            }
            return cur.copyWith(
              upstreams: nextGlobals,
              deviceOverrides: nextOverrides,
            );
          },
          version: resp.version,
          machineDetails: nextDetails,
        );
      },
      onError: (e, _) => _reportOptimisticError(actionLabel, e),
    );
  }

  Future<void> deleteGlobalUpstream(String id) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          upstreams: cur.upstreams.where((u) => u.id != id).toList(),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在删除全局服务…', () async {
      final resp = await client.deleteMcpUpstream(id);
      if (!mounted) return;
      final sid = mcpServiceId(kMCPScopeGlobal, id);
      _applyConfigPatch(
        (cur) => cur.copyWith(
          upstreams: cur.upstreams.where((u) => u.id != id).toList(),
          toolOverrides:
              cur.toolOverrides.where((o) => o.serviceId != sid).toList(),
        ),
        version: resp.version,
        machineDetails: _pruneServiceRuntimes(
          (r) => !r.localOnly && r.serviceId == sid,
        ),
      );
    });
  }

  Future<void> upsertProject(MCPProject project) async {
    final next = project.copyWith(updatedAt: DateTime.now());
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          projects: _upsertList(cur.projects, next, (p) => p.id == next.id),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在保存项目 ${project.name}…', () async {
      final resp = await client.upsertMcpProject(project);
      if (!mounted) return;
      final saved = resp.project ?? next;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          projects: _upsertList(cur.projects, saved, (p) => p.id == saved.id),
        ),
        version: resp.version,
      );
    });
  }

  Future<void> deleteProject(String projectId) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          projects: cur.projects.where((p) => p.id != projectId).toList(),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在删除项目…', () async {
      final resp = await client.deleteMcpProject(projectId);
      if (!mounted) return;
      final prefix = '$projectId/';
      _applyConfigPatch(
        (cur) => cur.copyWith(
          projects: cur.projects.where((p) => p.id != projectId).toList(),
          toolOverrides: cur.toolOverrides
              .where((o) => !o.serviceId.startsWith(prefix))
              .toList(),
        ),
        version: resp.version,
        machineDetails: _pruneServiceRuntimes(
          (r) => r.serviceId.startsWith(prefix),
        ),
      );
    });
  }

  Future<void> upsertProjectUpstream(
    String projectId,
    MCPUpstreamTemplate upstream,
  ) async {
    final normalized =
        upstream.copyWith(scope: projectId, updatedAt: DateTime.now());
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final nextProjects = [
        for (final p in cur.projects)
          if (p.id == projectId)
            p.copyWith(
              upstreams: _upsertList(
                p.upstreams,
                normalized,
                (u) => u.id == normalized.id,
              ),
            )
          else
            p,
      ];
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, projects: nextProjects),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在保存项目服务…', () async {
      final resp = await client.upsertMcpProjectUpstream(projectId, upstream);
      if (!mounted) return;
      final saved = resp.upstream ?? normalized;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          projects: [
            for (final p in cur.projects)
              if (p.id == projectId)
                p.copyWith(
                  upstreams: _upsertList(
                    p.upstreams,
                    saved,
                    (u) => u.id == saved.id,
                  ),
                )
              else
                p,
          ],
        ),
        version: resp.version,
      );
    });
  }

  Future<void> toggleProjectUpstream(
    String projectId,
    MCPUpstreamTemplate upstream,
    bool enabled,
  ) async {
    final base = _resolveLatestProjectUpstream(projectId, upstream);
    final toggled = base.copyWith(
      scope: projectId,
      enabled: enabled,
      updatedAt: DateTime.now(),
    );
    if (_conn.demoMode) {
      await upsertProjectUpstream(projectId, toggled);
      return;
    }
    final client = _client();
    if (client == null) return;
    await _optimisticQueue.submit(
      key: 'project_upstream:$projectId/${base.id}',
      currentConfirmed: base,
      desired: toggled,
      equals: (a, b) => _sameUpstreamToggleState(
        a as MCPUpstreamTemplate,
        b as MCPUpstreamTemplate,
      ),
      applyLocal: (raw) {
        if (!mounted || state.config == null) return;
        final val = raw as MCPUpstreamTemplate;
        state = state.copyWith(
          config: state.config!.copyWith(
            projects: [
              for (final p in state.config!.projects)
                if (p.id == projectId)
                  p.copyWith(
                    upstreams: _upsertList(
                      p.upstreams,
                      val,
                      (u) => u.id == val.id,
                    ),
                  )
                else
                  p,
            ],
          ),
          clearError: true,
        );
      },
      execute: (raw) async {
        final target = raw as MCPUpstreamTemplate;
        final resp = await client.upsertMcpProjectUpstream(projectId, target);
        if (!mounted) return;
        final saved = resp.upstream ?? target;
        _applyConfigPatch(
          (cur) => cur.copyWith(
            projects: [
              for (final p in cur.projects)
                if (p.id == projectId)
                  p.copyWith(
                    upstreams: _upsertList(
                      p.upstreams,
                      saved,
                      (u) => u.id == saved.id,
                    ),
                  )
                else
                  p,
            ],
          ),
          version: resp.version,
        );
      },
      onError: (e, _) =>
          _reportOptimisticError('切换项目服务 ${base.displayTitle}', e),
    );
  }

  /// 一次提交向项目批量添加多个专属服务（单次 PUT 原子入库，避免逐条串行保存与反复刷新）。
  Future<void> addProjectUpstreams(
    MCPProject project,
    List<MCPUpstreamTemplate> templates,
  ) async {
    if (templates.isEmpty) return;
    if (templates.length == 1) {
      await upsertProjectUpstream(
        project.id,
        templates.first.copyWith(scope: project.id),
      );
      return;
    }
    final now = DateTime.now();
    MCPProject baseProject = project;
    for (final p in state.config?.projects ?? const <MCPProject>[]) {
      if (p.id == project.id) {
        baseProject = p;
        break;
      }
    }
    var mergedUpstreams = List<MCPUpstreamTemplate>.from(baseProject.upstreams);
    for (final tpl in templates) {
      final normalized = tpl.copyWith(scope: baseProject.id, updatedAt: now);
      mergedUpstreams = _upsertList(
        mergedUpstreams,
        normalized,
        (u) => u.id == normalized.id,
      );
    }
    final nextProject = baseProject.copyWith(
      upstreams: mergedUpstreams,
      updatedAt: now,
    );
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          projects: _upsertList(
            cur.projects,
            nextProject,
            (p) => p.id == nextProject.id,
          ),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在添加 ${templates.length} 个项目服务…', () async {
      final resp = await client.upsertMcpProject(nextProject);
      if (!mounted) return;
      final saved = resp.project ?? nextProject;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          projects: _upsertList(cur.projects, saved, (p) => p.id == saved.id),
        ),
        version: resp.version,
      );
    });
  }

  Future<void> deleteProjectUpstream(
    String projectId,
    String upstreamId,
  ) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final nextProjects = [
        for (final p in cur.projects)
          if (p.id == projectId)
            p.copyWith(
              upstreams:
                  p.upstreams.where((u) => u.id != upstreamId).toList(),
            )
          else
            p,
      ];
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, projects: nextProjects),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在删除项目服务…', () async {
      final resp = await client.deleteMcpProjectUpstream(projectId, upstreamId);
      if (!mounted) return;
      final sid = mcpServiceId(projectId, upstreamId);
      _applyConfigPatch(
        (cur) => cur.copyWith(
          projects: [
            for (final p in cur.projects)
              if (p.id == projectId)
                p.copyWith(
                  upstreams:
                      p.upstreams.where((u) => u.id != upstreamId).toList(),
                )
              else
                p,
          ],
          toolOverrides:
              cur.toolOverrides.where((o) => o.serviceId != sid).toList(),
        ),
        version: resp.version,
        machineDetails: _pruneServiceRuntimes((r) => r.serviceId == sid),
      );
    });
  }

  Future<void> upsertDeviceOverride(
    MCPDeviceOverride override, {
    bool optimistic = false,
    String actionLabel = '保存设备配置',
  }) async {
    final nextOv = override.copyWith(updatedAt: DateTime.now());
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final list = _upsertList(
        cur.deviceOverrides,
        nextOv,
        (o) => o.machineId == nextOv.machineId,
      );
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails);
      final existingDetail = nextDetails[override.machineId];
      if (existingDetail != null) {
        final effectiveEnabled = override.enabled ?? cur.settings.defaultEnabled;
        final nextSummary = existingDetail.summary.copyWith(
          enabled: effectiveEnabled,
          state: effectiveEnabled
              ? kMCPGatewayStateRunning
              : kMCPGatewayStateDisabled,
          listenAddr:
              '${override.listenHost.isNotEmpty ? override.listenHost : kMCPDefaultListenHost}:${override.listenPort ?? cur.settings.defaultListenPort}',
          serverKey: override.serverKey.isNotEmpty
              ? override.serverKey
              : cur.settings.defaultServerKey,
        );
        nextDetails[override.machineId] = existingDetail.copyWith(
          override: nextOv,
          summary: nextSummary,
        );
        onStatusUpdated(override.machineId, nextSummary);
      }
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, deviceOverrides: list),
        machineDetails: nextDetails,
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    if (optimistic) {
      final confirmedOv = state.detailFor(nextOv.machineId)?.override ??
          state.config?.overrideFor(nextOv.machineId) ??
          MCPDeviceOverride(machineId: nextOv.machineId);
      await _optimisticQueue.submit(
        key: 'device_override:${nextOv.machineId}',
        currentConfirmed: confirmedOv,
        desired: nextOv,
        equals: (a, b) =>
            jsonEncode((a as MCPDeviceOverride).toJson()) ==
            jsonEncode((b as MCPDeviceOverride).toJson()),
        applyLocal: (raw) {
          if (!mounted) return;
          final val = raw as MCPDeviceOverride;
          if (state.config != null) {
            state = state.copyWith(
              config: state.config!.copyWith(
                deviceOverrides: _upsertList(
                  state.config!.deviceOverrides,
                  val,
                  (o) => o.machineId == val.machineId,
                ),
              ),
              machineDetails: _mergeDeviceOverrideIntoDetails(val),
              clearError: true,
            );
          } else {
            state = state.copyWith(
              machineDetails: _mergeDeviceOverrideIntoDetails(val),
              clearError: true,
            );
          }
        },
        execute: (raw) async {
          final target = raw as MCPDeviceOverride;
          final resp = await client.upsertMcpDeviceOverride(target);
          if (!mounted) return;
          final saved = resp.override ?? target;
          _applyConfigPatch(
            (cur) => cur.copyWith(
              deviceOverrides: _upsertList(
                cur.deviceOverrides,
                saved,
                (o) => o.machineId == saved.machineId,
              ),
            ),
            version: resp.version,
            machineDetails: _mergeDeviceOverrideIntoDetails(
              saved,
              version: resp.version,
            ),
          );
        },
        onError: (e, _) => _reportOptimisticError(actionLabel, e),
      );
      return;
    }
    await _runBusy('正在保存设备覆写配置…', () async {
      final resp = await client.upsertMcpDeviceOverride(override);
      if (!mounted) return;
      final saved = resp.override ?? nextOv;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          deviceOverrides: _upsertList(
            cur.deviceOverrides,
            saved,
            (o) => o.machineId == saved.machineId,
          ),
        ),
        version: resp.version,
        machineDetails: _mergeDeviceOverrideIntoDetails(
          saved,
          version: resp.version,
        ),
      );
    });
  }

  Future<void> toggleMachineGateway(String machineId, bool enabled) async {
    final existing = state.detailFor(machineId)?.override ??
        state.config?.overrideFor(machineId) ??
        MCPDeviceOverride(machineId: machineId);
    await upsertDeviceOverride(
      existing.copyWith(enabled: enabled),
      optimistic: true,
    );
  }

  Future<void> upsertSecret(
    String name,
    MCPSecretUpsertRequest req,
  ) async {
    final fallbackMeta = MCPSecretMeta(
      name: name,
      scope: req.scope.isEmpty ? kMCPScopeGlobal : req.scope,
      description: req.description,
      maskedHint: _maskPreview(req.value),
      hasValue: true,
      updatedAt: DateTime.now(),
    );
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          secrets: _upsertList(
            cur.secrets,
            fallbackMeta,
            (s) => s.name == fallbackMeta.name && s.scope == fallbackMeta.scope,
          ),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在加密保存密钥 $name…', () async {
      final resp = await client.upsertMcpSecret(name, req);
      if (!mounted) return;
      final saved = resp.secret ?? fallbackMeta;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          secrets: _upsertList(
            cur.secrets,
            saved,
            (s) => s.name == saved.name && s.scope == saved.scope,
          ),
        ),
        version: resp.version,
      );
    });
  }

  Future<void> deleteSecret(String name, {String scope = kMCPScopeGlobal}) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          secrets: cur.secrets
              .where((s) => !(s.name == name && s.scope == scope))
              .toList(),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在删除密钥…', () async {
      final resp = await client.deleteMcpSecret(name, scope: scope);
      if (!mounted) return;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          secrets: cur.secrets
              .where((s) => !(s.name == name && s.scope == scope))
              .toList(),
        ),
        version: resp.version,
      );
    });
  }

  Future<MCPEntryToken?> createEntryToken(MCPEntryTokenUpsertRequest req) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final ts = DateTime.now().millisecondsSinceEpoch;
      final suffix = '${ts % 10000}'.padLeft(4, '0');
      final created = MCPEntryToken(
        id: 'tok-$ts',
        name: req.name,
        tokenSuffix: '···$suffix',
        token: 'qy_ent_demo7a8b9c0d1e2f3a4b5c6d7e8f$suffix',
        agent: req.agent,
        clientKind: req.clientKind,
        color: req.color,
        machineId: req.machineId,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          entryTokens: [...cur.entryTokens, _maskEntryTokenMeta(created)],
        ),
      );
      return created;
    }
    final client = _client();
    if (client == null) return null;
    MCPEntryToken? created;
    await _runBusy('正在生成入口令牌…', () async {
      final resp = await client.createMcpEntryToken(req);
      created = resp.token;
      if (!mounted) return;
      if (created != null) {
        final masked = _maskEntryTokenMeta(created!);
        _applyConfigPatch(
          (cur) => cur.copyWith(
            entryTokens: _upsertList(
              cur.entryTokens,
              masked,
              (t) => t.id == masked.id,
            ),
          ),
          version: resp.version,
        );
      } else {
        unawaited(refreshConfig(silent: true));
      }
    });
    return created;
  }

  Future<MCPEntryToken?> rotateEntryToken(String id) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final ts = DateTime.now().millisecondsSinceEpoch;
      final suffix = '${ts % 10000}'.padLeft(4, '0');
      MCPEntryToken? rotated;
      final nextList = <MCPEntryToken>[];
      for (final t in cur.entryTokens) {
        if (t.id == id) {
          rotated = MCPEntryToken(
            id: t.id,
            name: t.name,
            tokenSuffix: '···$suffix',
            token: 'qy_ent_rot9f8e7d6c5b4a3210fedcba98$suffix',
            agent: t.agent,
            clientKind: t.clientKind,
            color: t.color,
            machineId: t.machineId,
            isDefault: t.isDefault,
            createdAt: t.createdAt,
            updatedAt: DateTime.now(),
          );
          nextList.add(_maskEntryTokenMeta(rotated));
        } else {
          nextList.add(t);
        }
      }
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, entryTokens: nextList),
      );
      return rotated;
    }
    final client = _client();
    if (client == null) return null;
    MCPEntryToken? rotated;
    await _runBusy('正在轮换入口令牌…', () async {
      final resp = await client.rotateMcpEntryToken(id);
      rotated = resp.token;
      if (!mounted) return;
      if (rotated != null) {
        final masked = _maskEntryTokenMeta(rotated!);
        _applyConfigPatch(
          (cur) => cur.copyWith(
            entryTokens: _upsertList(
              cur.entryTokens,
              masked,
              (t) => t.id == masked.id,
            ),
          ),
          version: resp.version,
        );
      } else {
        unawaited(refreshConfig(silent: true));
      }
    });
    return rotated;
  }

  Future<MCPEntryToken?> revealEntryToken(String id) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      for (final t in cur.entryTokens) {
        if (t.id == id) {
          return MCPEntryToken(
            id: t.id,
            name: t.name,
            tokenSuffix: t.tokenSuffix,
            token: 'qy_ent_demo000011112222333344445555${t.tokenSuffix.replaceAll('···', '')}',
            agent: t.agent,
            clientKind: t.clientKind,
            color: t.color,
            machineId: t.machineId,
            isDefault: t.isDefault,
          );
        }
      }
      return null;
    }
    final client = _client();
    if (client == null) return null;
    MCPEntryToken? token;
    await _runBusy('正在获取入口令牌…', () async {
      final resp = await client.revealMcpEntryToken(id);
      token = resp.token;
    });
    return token;
  }

  Future<void> deleteEntryToken(String id) async {
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          entryTokens: cur.entryTokens.where((t) => t.id != id).toList(),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在删除入口令牌…', () async {
      final resp = await client.deleteMcpEntryToken(id);
      if (!mounted) return;
      _applyConfigPatch(
        (cur) => cur.copyWith(
          entryTokens: cur.entryTokens.where((t) => t.id != id).toList(),
        ),
        version: resp.version,
      );
    });
  }

  Future<void> upsertToolOverride(MCPToolOverride override) async {
    final fallback = MCPToolOverride(
      serviceId: override.serviceId,
      originalToolName: override.originalToolName,
      scopeType: override.scopeType,
      scopeId: override.scopeId,
      aliasSuffix: override.aliasSuffix,
      description: override.description,
      updatedAt: DateTime.now(),
    );
    bool matchOverride(MCPToolOverride o, MCPToolOverride target) =>
        o.serviceId == target.serviceId &&
        o.originalToolName == target.originalToolName &&
        o.scopeType == target.scopeType &&
        o.scopeId == target.scopeId;
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          toolOverrides: _upsertList(
            cur.toolOverrides,
            fallback,
            (o) => matchOverride(o, fallback),
          ),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy(
      '正在保存工具覆写…',
      () async {
        final resp = await client.upsertMcpToolOverride(override);
        if (!mounted) return;
        final saved = resp.toolOverride ?? fallback;
        _applyConfigPatch(
          (cur) => cur.copyWith(
            toolOverrides: _upsertList(
              cur.toolOverrides,
              saved,
              (o) => matchOverride(o, saved),
            ),
          ),
          version: resp.version,
        );
      },
      rethrowError: true,
    );
  }

  Future<void> deleteToolOverride(MCPToolOverride override) async {
    bool isTarget(MCPToolOverride o) =>
        o.serviceId == override.serviceId &&
        o.originalToolName == override.originalToolName &&
        o.scopeType == override.scopeType &&
        o.scopeId == override.scopeId;
    if (_conn.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          toolOverrides: cur.toolOverrides.where((o) => !isTarget(o)).toList(),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy(
      '正在重置工具覆写…',
      () async {
        final resp = await client.deleteMcpToolOverride(
          serviceId: override.serviceId,
          originalToolName: override.originalToolName,
          scopeType: override.scopeType,
          scopeId: override.scopeId,
        );
        if (!mounted) return;
        _applyConfigPatch(
          (cur) => cur.copyWith(
            toolOverrides:
                cur.toolOverrides.where((o) => !isTarget(o)).toList(),
          ),
          version: resp.version,
        );
      },
      rethrowError: true,
    );
  }

  // ---- 远程命令操作 ----

  Future<MCPMachineSummary?> syncMachineConfig(String machineId) async {
    if (_conn.demoMode) {
      final detail = state.detailFor(machineId);
      final latestVer = state.config?.version ?? 1;
      if (detail != null) {
        final nextSum = detail.summary.copyWith(
          configVersion: latestVer,
          updatedAt: DateTime.now(),
        );
        onStatusUpdated(machineId, nextSum);
        return nextSum;
      }
      return null;
    }
    final client = _client();
    if (client == null) return null;
    MCPMachineSummary? summary;
    await _runBusy('正在触发设备配置同步…', () async {
      summary = await client.mcpSyncConfig(machineId);
      if (summary != null) onStatusUpdated(machineId, summary!);
      await loadMachineDetail(machineId, silent: true);
    });
    return summary;
  }

  Future<MCPFlushPrefixCacheResult?> flushPrefixCache(
    String machineId, {
    List<String> sessionIds = const [],
  }) async {
    if (_conn.demoMode) {
      final detail = state.detailFor(machineId);
      if (detail != null) {
        final synced = detail.activeSessions.where((s) => s.pendingSync).length;
        final nextSessions = [
          for (final s in detail.activeSessions)
            MCPActiveSession(
              sessionId: s.sessionId,
              clientName: s.clientName,
              clientKind: s.clientKind,
              tokenName: s.tokenName,
              tokenSuffix: s.tokenSuffix,
              color: s.color,
              projectId: s.projectId,
              autoMode: s.autoMode,
              pendingSync: false,
              configVersion: state.config?.version ?? s.configVersion,
              inFlightCalls: s.inFlightCalls,
              toolCount: s.toolCount,
              connectedAt: s.connectedAt,
              lastActiveAt: DateTime.now(),
              agentSessionId: s.agentSessionId,
              agentSessionName: s.agentSessionName,
              agentSessionState: s.agentSessionState,
              agentSlug: s.agentSlug,
              agentSessionCwd: s.agentSessionCwd,
              linkConfidence: s.linkConfidence,
            ),
        ];
        final nextSummary = detail.summary.copyWith(pendingSyncSessions: 0);
        final nextDetails =
            Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
              ..[machineId] = detail.copyWith(
                summary: nextSummary,
                activeSessions: nextSessions,
              );
        state = state.copyWith(machineDetails: nextDetails);
        onStatusUpdated(machineId, nextSummary);
        return MCPFlushPrefixCacheResult(
          ok: true,
          syncedSessions: synced,
          activeSessions: nextSessions.length,
          configVersion: state.config?.version ?? 1,
        );
      }
      return null;
    }
    final client = _client();
    if (client == null) return null;
    MCPFlushPrefixCacheResult? res;
    await _runBusy('正在向活跃会话推送最新工具列表…', () async {
      res = await client.mcpFlushPrefixCache(
        machineId,
        sessionIds: sessionIds,
      );
      await loadMachineDetail(machineId, silent: true);
    });
    return res;
  }

  Future<MCPLifecycleActionResult?> wakeService(
    String machineId,
    String serviceId,
  ) async {
    if (_conn.demoMode) {
      _updateDemoServiceLifecycle(machineId, serviceId, kMCPLifecycleRunning);
      return MCPLifecycleActionResult(
        ok: true,
        action: 'wake',
        serviceId: serviceId,
        status: kMCPLifecycleRunning,
        health: kMCPUpstreamHealthRunning,
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPLifecycleActionResult? res;
    await _runBusy('正在唤醒服务 $serviceId…', () async {
      res = await client.mcpWakeService(machineId, serviceId: serviceId);
      await loadMachineDetail(machineId, silent: true);
    });
    return res;
  }

  Future<MCPLifecycleActionResult?> sleepService(
    String machineId,
    String serviceId,
  ) async {
    if (_conn.demoMode) {
      _updateDemoServiceLifecycle(machineId, serviceId, kMCPLifecycleSleeping);
      return MCPLifecycleActionResult(
        ok: true,
        action: 'sleep',
        serviceId: serviceId,
        status: kMCPLifecycleSleeping,
        health: kMCPUpstreamHealthReady,
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPLifecycleActionResult? res;
    await _runBusy('正在休眠服务 $serviceId…', () async {
      res = await client.mcpSleepService(machineId, serviceId: serviceId);
      await loadMachineDetail(machineId, silent: true);
    });
    return res;
  }

  Future<MCPLifecycleActionResult?> sleepAllServices(
    String machineId, {
    bool includeAlwaysOn = false,
  }) async {
    if (_conn.demoMode) {
      final detail = state.detailFor(machineId);
      var slept = 0;
      if (detail != null) {
        final nextUps = <MCPUpstreamRuntime>[];
        for (final u in detail.upstreams) {
          if (u.supportsLifecycle &&
              u.lifecycle.state == kMCPLifecycleRunning &&
              (includeAlwaysOn ||
                  u.lifecycle.sleepPolicy != kMCPSleepPolicyAlwaysOn)) {
            slept++;
            nextUps.add(_cloneRuntimeLifecycle(u, kMCPLifecycleSleeping));
          } else {
            nextUps.add(u);
          }
        }
        final totalMem =
            nextUps.fold<int>(0, (sum, u) => sum + u.memoryBytes);
        final runningCount = nextUps
            .where((u) => u.health == kMCPUpstreamHealthRunning)
            .length;
        final sleepingCount = nextUps
            .where((u) => u.lifecycle.state == kMCPLifecycleSleeping)
            .length;
        final nextSum = detail.summary.copyWith(
          runningUpstreams: runningCount,
          sleepingUpstreams: sleepingCount,
          totalMemoryBytes: totalMem,
        );
        final nextDetails =
            Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
              ..[machineId] = detail.copyWith(
                summary: nextSum,
                upstreams: nextUps,
              );
        state = state.copyWith(machineDetails: nextDetails);
        onStatusUpdated(machineId, nextSum);
      }
      return MCPLifecycleActionResult(
        ok: true,
        action: 'sleep_all',
        sleptCount: slept,
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPLifecycleActionResult? res;
    await _runBusy('正在休眠本机托管服务…', () async {
      res = await client.mcpSleepAllServices(
        machineId,
        includeAlwaysOn: includeAlwaysOn,
      );
      await loadMachineDetail(machineId, silent: true);
    });
    return res;
  }

  Future<MCPUpstreamTestResult?> testUpstream(
    String machineId,
    String serviceId,
  ) async {
    if (_conn.demoMode) {
      final detail = state.detailFor(machineId);
      final target = detail?.upstreams.where((u) => u.serviceId == serviceId);
      final u = target != null && target.isNotEmpty ? target.first : null;
      return MCPUpstreamTestResult(
        ok: true,
        serviceId: serviceId,
        transport: u?.transport ?? kMCPTransportStreamableHTTP,
        durationMs: 142,
        serverName: u?.displayTitle ?? serviceId,
        serverVersion: '1.4.2',
        toolCount: u?.totalTools ?? 3,
        estimatedTokens: u?.estimatedTokens ?? 420,
        tools: u?.tools ?? const [],
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPUpstreamTestResult? res;
    await _runBusy('正在探测 $serviceId 连通性…', () async {
      res = await client.mcpTestUpstream(machineId, serviceId: serviceId);
      await loadMachineDetail(machineId, silent: true);
    });
    return res;
  }

  Future<MCPDetectedProxyInfo?> detectMachineProxy(String machineId) async {
    if (_conn.demoMode) {
      return const MCPDetectedProxyInfo(
        detected: true,
        source: 'windows_registry',
        url: 'http://127.0.0.1:7897',
        httpUrl: 'http://127.0.0.1:7897',
        httpsUrl: 'http://127.0.0.1:7897',
        noProxy: 'localhost,127.0.0.1,::1',
      );
    }
    final client = _client();
    if (client == null) return null;
    try {
      return await client.mcpDetectProxy(machineId);
    } catch (_) {
      return null;
    }
  }

  Future<MCPProxyTestResult> testMachineProxy(
    String machineId, {
    MCPProxyConfig? proxy,
    String testUrl = '',
  }) async {
    final target = testUrl.trim().isEmpty ? kMCPDefaultProxyTestUrl : testUrl.trim();
    if (_conn.demoMode) {
      final mode = proxy?.normalizedMode ?? kMCPProxyModeSystem;
      final eff = mode == kMCPProxyModeDirect
          ? ''
          : (mode == kMCPProxyModeCustom
              ? redactMcpProxyUrl(proxy?.url ?? '')
              : 'http://127.0.0.1:7897');
      return MCPProxyTestResult(
        ok: true,
        mode: mode,
        targetUrl: target,
        effectiveProxy: eff,
        proxySource: mode == kMCPProxyModeCustom
            ? 'custom'
            : (mode == kMCPProxyModeDirect ? 'direct' : 'windows_registry'),
        statusCode: 200,
        latencyMs: 138,
        systemProxy: const MCPDetectedProxyInfo(
          detected: true,
          source: 'windows_registry',
          url: 'http://127.0.0.1:7897',
          noProxy: 'localhost,127.0.0.1,::1',
        ),
      );
    }
    final client = _client();
    if (client == null) {
      return MCPProxyTestResult(
        ok: false,
        mode: proxy?.normalizedMode ?? kMCPProxyModeSystem,
        targetUrl: target,
        error: '尚未配置中心服务端连接',
      );
    }
    try {
      return await client.mcpTestProxy(
        machineId,
        proxy: proxy,
        testUrl: target,
      );
    } catch (e) {
      return MCPProxyTestResult(
        ok: false,
        mode: proxy?.normalizedMode ?? kMCPProxyModeSystem,
        targetUrl: target,
        error: _friendlyError(e),
      );
    }
  }

  Future<MCPToolTestResult?> testTool({
    required String machineId,
    required String serviceId,
    required String toolName,
    dynamic arguments,
    String projectId = '',
    String clientKind = '',
    bool dryRun = false,
  }) async {
    if (_conn.demoMode) {
      final reqStr = const JsonEncoder.withIndent('  ')
          .convert(arguments ?? const <String, dynamic>{});
      return MCPToolTestResult(
        ok: true,
        dryRun: dryRun,
        durationMs: dryRun ? 8 : 186,
        serviceId: serviceId,
        resolvedUpstream: serviceId.split('/').last,
        resolvedTool: toolName,
        effectiveName: '${serviceId.split('/').last}__$toolName',
        content: [
          MCPToolContentBlock(
            type: 'text',
            text: dryRun
                ? '[Dry-Run] 路由与权限校验通过，未向真实上游发起调用。'
                : '{"status": "ok", "matched": 3, "source": "$serviceId"}',
          ),
        ],
        redactedRequest: reqStr,
        redactedResponse: dryRun
            ? '{"dry_run": true, "allowed": true}'
            : '{"status": "ok", "matched": 3}',
      );
    }
    final client = _client();
    if (client == null) return null;
    return client.mcpTestTool(
      machineId,
      serviceId: serviceId,
      toolName: toolName,
      arguments: arguments,
      projectId: projectId,
      clientKind: clientKind,
      dryRun: dryRun,
    );
  }

  Future<MCPCallDetail?> getCallDetail(
    String machineId,
    String callId,
  ) async {
    if (_conn.demoMode) {
      final found = _demoCalls.where((c) => c.callId == callId).toList();
      final summary = found.isNotEmpty ? found.first : _demoCalls.first;
      return MCPCallDetail(
        summary: summary,
        requestJson: const JsonEncoder.withIndent('  ').convert({
          'tool': summary.toolName,
          'arguments': {
            'library': 'flutter_riverpod',
            'topic': 'StateNotifierProvider',
            'api_key': '[REDACTED]',
          },
        }),
        responseJson: const JsonEncoder.withIndent('  ').convert({
          'ok': summary.status == kMCPCallStatusOK,
          'snippets': [
            {
              'title': 'StateNotifierProvider Guide',
              'tokens': 312,
            },
          ],
          if (summary.errorSummary.isNotEmpty) 'error': summary.errorSummary,
        }),
        redacted: true,
      );
    }
    final client = _client();
    if (client == null) return null;
    return client.mcpGetCallDetail(machineId, callId: callId);
  }

  Future<MCPToolTestResult?> replayCall(
    String machineId,
    String callId, {
    dynamic arguments,
  }) async {
    if (_conn.demoMode) {
      return MCPToolTestResult(
        ok: true,
        durationMs: 164,
        resolvedTool: 'replayed_call',
        content: const [
          MCPToolContentBlock(
            type: 'text',
            text: '演示重放成功：已在目标设备重新执行该工具调用并返回脱敏结果。',
          ),
        ],
        redactedRequest: arguments == null ? '{}' : jsonEncode(arguments),
        redactedResponse: '{"replayed": true, "ok": true}',
      );
    }
    final client = _client();
    if (client == null) return null;
    final res = await client.mcpReplayCall(
      machineId,
      callId: callId,
      arguments: arguments,
    );
    unawaited(loadCalls(silent: true));
    return res;
  }

  Future<MCPServiceLogsResult?> getServiceLogs(
    String machineId,
    String serviceId,
  ) async {
    if (_conn.demoMode) {
      final now = DateTime.now();
      return MCPServiceLogsResult(
        serviceId: serviceId,
        total: 4,
        capacity: 500,
        entries: [
          MCPServiceLogEntry(
            timestamp: now.subtract(const Duration(minutes: 6)),
            stream: 'lifecycle',
            line: '[gateway] waking managed service $serviceId (policy=on_demand)',
          ),
          MCPServiceLogEntry(
            timestamp: now.subtract(const Duration(minutes: 6, seconds: -1)),
            stream: 'stdout',
            line: 'MCP server listening on stdio (token=[REDACTED])',
          ),
          MCPServiceLogEntry(
            timestamp: now.subtract(const Duration(minutes: 2)),
            stream: 'stdout',
            line: 'tools/list served (6 tools, ~940 tokens)',
          ),
          MCPServiceLogEntry(
            timestamp: now.subtract(const Duration(seconds: 28)),
            stream: 'lifecycle',
            line: 'health probe ok, RSS=68.4 MB',
          ),
        ],
      );
    }
    final client = _client();
    if (client == null) return null;
    return client.mcpGetServiceLogs(machineId, serviceId: serviceId);
  }

  Future<bool> clearServiceLogs(String machineId, String serviceId) async {
    if (_conn.demoMode) return true;
    final client = _client();
    if (client == null) return false;
    return client.mcpClearServiceLogs(machineId, serviceId: serviceId);
  }

  // ---- 客户端扫描、导入、差异预览、一键接入与快照回滚 ----

  int _scanClientsSeq = 0;

  /// 关闭扫描弹窗时立即清除扫描中提示，并丢弃尚未返回的过期扫描结果。
  void cancelClientScan() {
    _scanClientsSeq++;
    final hint = state.busyHint ?? '';
    if (hint.startsWith('正在扫描本机')) {
      state = state.copyWith(clearBusyHint: true);
    }
  }

  /// 远程列举目标机器目录下的子文件夹（演示模式返回示例目录树）。
  Future<RemoteDirListing> listMachineDirectories({
    required String machineId,
    String path = '',
    bool showHidden = false,
  }) async {
    if (_conn.demoMode) {
      final root = path.trim().isEmpty ? '/home/demo/projects' : path.trim();
      return RemoteDirListing(
        currentPath: root,
        parentPath: root == '/' ? null : '/home/demo',
        shortcuts: const [
          RemoteDirShortcut(label: '主目录', path: '/home/demo'),
          RemoteDirShortcut(label: '/', path: '/'),
        ],
        entries: const [
          RemoteDirEntry(name: 'qingya', path: '/home/demo/projects/qingya'),
          RemoteDirEntry(name: 'demo-app', path: '/home/demo/projects/demo-app'),
          RemoteDirEntry(name: 'tools', path: '/home/demo/projects/tools'),
        ],
      );
    }
    final client = _client();
    if (client == null) {
      throw RestException(400, '尚未连接到服务端', message: '尚未连接到服务端');
    }
    final map = await client.listRemoteDirectories(
      machineId: machineId,
      path: path,
      showHidden: showHidden,
    );
    return RemoteDirListing.fromJson(map);
  }

  Future<MCPClientScanResult?> scanClients(
    String machineId, {
    bool force = false,
  }) async {
    if (_conn.demoMode) {
      final res = _demoScanResult(machineId);
      final nextScans = Map<String, MCPClientScanResult>.from(state.scanResults)
        ..[machineId] = res;
      state = state.copyWith(scanResults: nextScans);
      return res;
    }
    final client = _client();
    if (client == null) return null;
    final seq = ++_scanClientsSeq;
    MCPClientScanResult? result;
    await _runBusy('正在扫描本机 16 类客户端配置…', () async {
      final fetched = await client.mcpScanClients(machineId, force: force);
      if (seq != _scanClientsSeq || !mounted) return;
      result = fetched;
      final nextScans =
          Map<String, MCPClientScanResult>.from(state.scanResults)
            ..[machineId] = fetched;
      state = state.copyWith(scanResults: nextScans);
      await loadMachineDetail(machineId, silent: true);
    });
    if (seq != _scanClientsSeq) return null;
    return result;
  }

  Future<MCPClientPreviewResult?> previewClient({
    required String machineId,
    required String clientId,
    String targetPath = '',
    String serverKey = '',
    String tokenId = '',
    bool archiveOldMcps = false,
  }) async {
    if (_conn.demoMode) {
      final key = serverKey.trim().isEmpty ? kMCPDefaultServerKey : serverKey.trim();
      final isToml = clientId == 'codex';
      final path = targetPath.isNotEmpty
          ? targetPath
          : (isToml ? '~/.codex/config.toml' : '~/.config/$clientId/mcp.json');
      final current = isToml
          ? '[mcp_servers.old_fs]\ncommand = "npx"\nargs = ["-y", "@modelcontextprotocol/server-filesystem"]\n'
          : '{\n  "mcpServers": {\n    "old_fs": {\n      "command": "npx"\n    }\n  }\n}\n';
      final proposed = isToml
          ? '${archiveOldMcps ? '' : '[mcp_servers.old_fs]\ncommand = "npx"\n\n'}[mcp_servers.$key]\nurl = "http://127.0.0.1:18790/mcp"\nbearer_token_env_var = "QINGYA_MCP_TOKEN"\n'
          : '{\n  "mcpServers": {\n${archiveOldMcps ? '' : '    "old_fs": {\n      "command": "npx"\n    },\n'}    "$key": {\n      "type": "http",\n      "url": "http://127.0.0.1:18790/mcp",\n      "headers": {\n        "Authorization": "Bearer qy_ent_···42a9"\n      }\n    }\n  }\n}\n';
      final diff = [
        '--- $path (current)',
        '+++ $path (proposed)',
        if (archiveOldMcps) '-   "old_fs": { ... }',
        '+   "$key": { "url": "http://127.0.0.1:18790/mcp" }',
      ].join('\n');
      return MCPClientPreviewResult(
        ok: true,
        client: clientId,
        targetPath: path,
        serverKey: key,
        fileExists: true,
        configured: false,
        upToDate: false,
        reusableOldMcps: const ['old_fs'],
        currentContent: current,
        proposedContent: proposed,
        diffText: diff,
      );
    }
    final client = _client();
    if (client == null) return null;
    return client.mcpPreviewClient(
      machineId,
      client: clientId,
      targetPath: targetPath,
      serverKey: serverKey,
      tokenId: tokenId,
      archiveOldMcps: archiveOldMcps,
    );
  }

  void _syncClientConfiguredInCache(
    String machineId,
    String clientId, {
    required bool configured,
    String? serverKey,
  }) {
    final norm = clientId.trim().toLowerCase();
    if (machineId.trim().isEmpty || norm.isEmpty) return;

    Map<String, MCPMachineDetailResponse>? nextDetails;
    final detail = state.machineDetails[machineId];
    if (detail != null) {
      var found = false;
      final updatedStatuses = [
        for (final st in detail.clientStatuses)
          if (st.client.trim().toLowerCase() == norm)
            () {
              found = true;
              return st.copyWith(
                configured: configured,
                fileExists: configured ? true : st.fileExists,
                serverKey: serverKey ?? (configured ? st.serverKey : ''),
              );
            }()
          else
            st,
      ];
      if (!found && configured) {
        updatedStatuses.add(
          MCPClientSetupStatus(
            client: norm,
            displayName: mcpClientDisplayName(norm),
            installed: true,
            fileExists: true,
            configured: true,
            serverKey: serverKey ?? kMCPDefaultServerKey,
          ),
        );
      }
      nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
            ..[machineId] = detail.copyWith(clientStatuses: updatedStatuses);
    }

    Map<String, MCPClientScanResult>? nextScans;
    final scan = state.scanResults[machineId];
    if (scan != null) {
      final updatedClients = [
        for (final st in scan.clients)
          if (st.client.trim().toLowerCase() == norm)
            st.copyWith(
              configured: configured,
              fileExists: configured ? true : st.fileExists,
              serverKey: serverKey ?? (configured ? st.serverKey : ''),
            )
          else
            st,
      ];
      nextScans = Map<String, MCPClientScanResult>.from(state.scanResults)
        ..[machineId] = scan.copyWith(clients: updatedClients);
    }

    if (nextDetails != null || nextScans != null) {
      state = state.copyWith(
        machineDetails: nextDetails,
        scanResults: nextScans,
      );
    }
  }

  /// 将 apply/unapply 命令返回的备份快照直接插入本地缓存，免去二次下发 mcp_list_snapshots 远程命令。
  void _prependSnapshotInCache(
    String machineId,
    MCPClientSnapshot? snapshot,
  ) {
    if (!mounted || snapshot == null) return;
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    final current = state.snapshots[mid] ?? const <MCPClientSnapshot>[];
    final nextList = <MCPClientSnapshot>[
      snapshot,
      for (final item in current)
        if (item.id != snapshot.id) item,
    ];
    final nextSnaps =
        Map<String, List<MCPClientSnapshot>>.from(state.snapshots)
          ..[mid] = nextList;
    state = state.copyWith(snapshots: nextSnaps);
  }

  _ClientGatewayIntent _resolveCurrentClientGatewayIntent(
    String machineId,
    String clientId, {
    required String fallbackTargetPath,
    required String fallbackServerKey,
  }) {
    final norm = clientId.trim().toLowerCase();
    MCPClientSetupStatus? current;
    final detail = state.machineDetails[machineId];
    if (detail != null) {
      for (final st in detail.clientStatuses) {
        if (st.client.trim().toLowerCase() == norm) {
          current = st;
          break;
        }
      }
    }
    if (current == null) {
      final scan = state.scanResults[machineId];
      if (scan != null) {
        for (final st in scan.clients) {
          if (st.client.trim().toLowerCase() == norm) {
            current = st;
            break;
          }
        }
      }
    }
    return _ClientGatewayIntent(
      configured: current?.configured ?? false,
      targetPath: (current?.defaultPath ?? '').isNotEmpty
          ? current!.defaultPath
          : fallbackTargetPath,
      serverKey: (current?.serverKey ?? '').isNotEmpty
          ? current!.serverKey
          : fallbackServerKey,
    );
  }

  Future<MCPClientApplyResult?> _submitOptimisticClientGateway({
    required String machineId,
    required String clientId,
    required _ClientGatewayIntent desired,
  }) async {
    final client = _client();
    if (client == null) return null;
    final mid = machineId.trim();
    final norm = clientId.trim().toLowerCase();
    final confirmed = _resolveCurrentClientGatewayIntent(
      mid,
      norm,
      fallbackTargetPath: desired.targetPath,
      fallbackServerKey: desired.serverKey,
    );
    MCPClientApplyResult? lastResult;
    final ok = await _optimisticQueue.submit(
      key: 'client_gateway:$mid/$norm',
      currentConfirmed: confirmed,
      desired: desired,
      equals: (a, b) =>
          (a as _ClientGatewayIntent).configured ==
          (b as _ClientGatewayIntent).configured,
      applyLocal: (raw) {
        if (!mounted) return;
        final intent = raw as _ClientGatewayIntent;
        _syncClientConfiguredInCache(
          mid,
          norm,
          configured: intent.configured,
          serverKey: intent.configured ? intent.serverKey : '',
        );
      },
      execute: (raw) async {
        final intent = raw as _ClientGatewayIntent;
        final res = intent.configured
            ? await client.mcpApplyClient(
                mid,
                client: norm,
                targetPath: intent.targetPath,
                serverKey: intent.serverKey,
                tokenId: intent.tokenId,
                archiveOldMcps: intent.archiveOldMcps,
              )
            : await client.mcpUnapplyClient(
                mid,
                client: norm,
                targetPath: intent.targetPath,
                serverKey: intent.serverKey,
              );
        lastResult = res;
        if (!mounted) return;
        _prependSnapshotInCache(mid, res.snapshot);
        _syncClientConfiguredInCache(
          mid,
          norm,
          configured: res.configured,
          serverKey: res.configured ? res.serverKey : '',
        );
      },
      onError: (e, _) => _reportOptimisticError(
        '${mcpClientDisplayName(norm)} 网关接入同步',
        e,
      ),
    );
    if (!ok) return null;
    return lastResult ??
        MCPClientApplyResult(
          ok: true,
          client: norm,
          targetPath: desired.targetPath,
          serverKey: desired.configured ? desired.serverKey : '',
          configured: desired.configured,
        );
  }

  Future<MCPClientApplyResult?> applyClient({
    required String machineId,
    required String clientId,
    String targetPath = '',
    String serverKey = '',
    String tokenId = '',
    bool archiveOldMcps = false,
    bool optimistic = false,
  }) async {
    final key = serverKey.trim().isEmpty ? kMCPDefaultServerKey : serverKey.trim();
    if (_conn.demoMode) {
      final snap = MCPClientSnapshot(
        id: 'snap-${DateTime.now().millisecondsSinceEpoch}',
        client: clientId,
        targetPath: targetPath.isEmpty ? '~/.config/$clientId/mcp.json' : targetPath,
        existedBefore: true,
        sha256Before: 'e3b0c44298fc1c14',
        createdAt: DateTime.now(),
        archivedUpstreams: archiveOldMcps ? const ['old_fs'] : const [],
        serverKey: key,
        kind: kMCPSnapshotKindApply,
        matchesCurrent: false,
      );
      final nextSnaps = Map<String, List<MCPClientSnapshot>>.from(state.snapshots);
      nextSnaps[machineId] = [snap, ...(nextSnaps[machineId] ?? _demoSnapshots())];
      state = state.copyWith(snapshots: nextSnaps);
      _syncClientConfiguredInCache(
        machineId,
        clientId,
        configured: true,
        serverKey: key,
      );
      return MCPClientApplyResult(
        ok: true,
        client: clientId,
        targetPath: snap.targetPath,
        serverKey: key,
        configured: true,
        snapshot: snap,
      );
    }
    if (optimistic) {
      return _submitOptimisticClientGateway(
        machineId: machineId,
        clientId: clientId,
        desired: _ClientGatewayIntent(
          configured: true,
          targetPath: targetPath,
          serverKey: key,
          tokenId: tokenId,
          archiveOldMcps: archiveOldMcps,
        ),
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPClientApplyResult? result;
    await _runBusy(
      '正在更新 ${mcpClientDisplayName(clientId)} 网关配置…',
      () async {
        result = await client.mcpApplyClient(
          machineId,
          client: clientId,
          targetPath: targetPath,
          serverKey: serverKey,
          tokenId: tokenId,
          archiveOldMcps: archiveOldMcps,
        );
        _prependSnapshotInCache(machineId, result?.snapshot);
        _syncClientConfiguredInCache(
          machineId,
          clientId,
          configured: result?.configured ?? true,
          serverKey: result?.serverKey,
        );
      },
      rethrowError: true,
    );
    return result;
  }

  Future<MCPClientApplyResult?> unapplyClient({
    required String machineId,
    required String clientId,
    String targetPath = '',
    String serverKey = '',
    bool optimistic = false,
  }) async {
    if (_conn.demoMode) {
      final snap = MCPClientSnapshot(
        id: 'snap-${DateTime.now().millisecondsSinceEpoch}',
        client: clientId,
        targetPath:
            targetPath.isEmpty ? '~/.config/$clientId/mcp.json' : targetPath,
        existedBefore: true,
        sha256Before: 'f1c2d3e4a5b67890',
        createdAt: DateTime.now(),
        serverKey:
            serverKey.trim().isEmpty ? kMCPDefaultServerKey : serverKey.trim(),
        kind: kMCPSnapshotKindRemove,
        matchesCurrent: false,
      );
      final nextSnaps =
          Map<String, List<MCPClientSnapshot>>.from(state.snapshots);
      nextSnaps[machineId] = [
        snap,
        ...(nextSnaps[machineId] ?? _demoSnapshots()),
      ];
      state = state.copyWith(snapshots: nextSnaps);
      _syncClientConfiguredInCache(
        machineId,
        clientId,
        configured: false,
        serverKey: '',
      );
      return MCPClientApplyResult(
        ok: true,
        client: clientId,
        targetPath: snap.targetPath,
        serverKey: '',
        configured: false,
        snapshot: snap,
      );
    }
    if (optimistic) {
      return _submitOptimisticClientGateway(
        machineId: machineId,
        clientId: clientId,
        desired: _ClientGatewayIntent(
          configured: false,
          targetPath: targetPath,
          serverKey: serverKey,
        ),
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPClientApplyResult? result;
    await _runBusy(
      '正在移除 ${mcpClientDisplayName(clientId)} 中的网关配置…',
      () async {
        result = await client.mcpUnapplyClient(
          machineId,
          client: clientId,
          targetPath: targetPath,
          serverKey: serverKey,
        );
        _prependSnapshotInCache(machineId, result?.snapshot);
        _syncClientConfiguredInCache(
          machineId,
          clientId,
          configured: result?.configured ?? false,
          serverKey: '',
        );
      },
      rethrowError: true,
    );
    return result;
  }

  Future<MCPClientImportResult?> importCandidates(
    String machineId,
    List<MCPImportSelection> selections,
  ) async {
    if (_conn.demoMode) {
      final demoInit = _buildDemoMcpState();
      final cfg = state.config ?? demoInit.config!;
      final scan = state.scanResults[machineId] ?? _demoScanResult(machineId);
      final candById = <String, MCPImportCandidate>{
        for (final c in scan.candidates) c.id: c,
      };

      final nextGlobal = List<MCPUpstreamTemplate>.from(cfg.upstreams);
      final nextSecrets = List<MCPSecretMeta>.from(cfg.secrets);
      final currentDetail = state.machineDetails[machineId] ??
          demoInit.machineDetails[machineId] ??
          MCPMachineDetailResponse(
            machineId: machineId,
            machineName: machineId,
            online: true,
            override: MCPDeviceOverride(machineId: machineId),
          );
      final nextLocal =
          List<MCPUpstreamTemplate>.from(currentDetail.override.localUpstreams);
      final nextRuntimes =
          List<MCPUpstreamRuntime>.from(currentDetail.upstreams);

      var created = 0;
      var updated = 0;
      var secretsCreated = 0;
      final importedIds = <String>[];
      final importedCandIds = <String>{};

      for (final sel in selections) {
        final cand = candById[sel.candidateId];
        final id = (sel.upstreamId.trim().isNotEmpty
                ? sel.upstreamId.trim()
                : sel.rawName.trim())
            .toLowerCase();
        if (id.isEmpty) continue;
        importedCandIds.add(sel.candidateId);

        final baseDef = cand?.redactedDefinition ??
            MCPUpstreamTemplate(
              id: id,
              transport: kMCPTransportStdio,
              command: 'npx',
            );
        final isGlobal = sel.target == kMCPImportTargetGlobal;
        final tpl = MCPUpstreamTemplate(
          id: id,
          scope: isGlobal ? kMCPScopeGlobal : '',
          title: baseDef.title.isEmpty ? id : baseDef.title,
          description: baseDef.description,
          icon: baseDef.icon,
          transport: baseDef.transport,
          command: baseDef.command,
          args: baseDef.args,
          env: baseDef.env,
          cwd: baseDef.cwd,
          url: baseDef.url,
          headers: baseDef.headers,
          shareScope: baseDef.shareScope,
          tools: baseDef.tools,
          agents: baseDef.agents,
          startupTimeoutSec: baseDef.startupTimeoutSec,
          enabled: true,
          sleepPolicy: baseDef.sleepPolicy,
          idleSleepSec: baseDef.idleSleepSec,
          managed: baseDef.managed,
          updatedAt: DateTime.now(),
        );

        if (isGlobal) {
          final idx = nextGlobal.indexWhere((u) => u.id == id);
          if (idx >= 0) {
            if (sel.overwrite) {
              nextGlobal[idx] = tpl;
              updated++;
            } else {
              continue;
            }
          } else {
            nextGlobal.add(tpl);
            created++;
          }
        } else {
          final idx = nextLocal.indexWhere((u) => u.id == id);
          if (idx >= 0) {
            if (sel.overwrite) {
              nextLocal[idx] = tpl;
              updated++;
            } else {
              continue;
            }
          } else {
            nextLocal.add(tpl);
            created++;
          }
        }
        importedIds.add(id);

        if (sel.extractSecrets && (cand?.detectedSecrets.isNotEmpty ?? false)) {
          for (final rawKey in cand!.detectedSecrets) {
            final secName = '${id}_$rawKey'
                .toUpperCase()
                .replaceAll(RegExp(r'[^A-Z0-9_]'), '_');
            final secScope = isGlobal ? kMCPScopeGlobal : machineId;
            final exists = nextSecrets.any(
              (s) => s.scope == secScope && s.name == secName,
            );
            if (!exists) {
              nextSecrets.add(
                MCPSecretMeta(
                  scope: secScope,
                  name: secName,
                  description:
                      '从 ${mcpClientDisplayName(cand.sourceClient)} 导入抽离',
                  maskedHint: 'sk-···demo',
                  hasValue: true,
                  updatedAt: DateTime.now(),
                ),
              );
              secretsCreated++;
            }
          }
        }

        final serviceId = tpl.serviceId;
        if (!nextRuntimes.any((r) => r.serviceId == serviceId)) {
          final isStdio = tpl.transport == kMCPTransportStdio;
          nextRuntimes.add(
            MCPUpstreamRuntime(
              serviceId: serviceId,
              upstreamId: id,
              scope: tpl.scope,
              title: tpl.displayTitle,
              transport: tpl.transport,
              shareScope: kMCPShareScopeGlobal,
              enabled: true,
              localOnly: !isGlobal,
              status: isStdio ? kMCPLifecycleSleeping : kMCPLifecycleRunning,
              health: isStdio
                  ? kMCPUpstreamHealthReady
                  : kMCPUpstreamHealthRunning,
              lifecycle: MCPManagedServiceStatus(
                state: isStdio ? kMCPLifecycleSleeping : kMCPLifecycleRunning,
              ),
              exposedTools: 2,
              totalTools: 2,
              estimatedTokens: 240,
              originalEstimatedTokens: 240,
              tools: [
                MCPCatalogToolItem(
                  originalName: 'list_items',
                  effectiveName: '${id}__list_items',
                  exposedName: '${id}__list_items',
                  description: '查看 ${tpl.displayTitle} 提供的资源列表',
                  effectiveDescription: '查看 ${tpl.displayTitle} 提供的资源列表',
                  overrideSource: kMCPOverrideSourceUpstream,
                  estimatedTokens: 120,
                  originalEstimatedTokens: 120,
                ),
                MCPCatalogToolItem(
                  originalName: 'search',
                  effectiveName: '${id}__search',
                  exposedName: '${id}__search',
                  description: '按关键字检索 ${tpl.displayTitle} 内容',
                  effectiveDescription: '按关键字检索 ${tpl.displayTitle} 内容',
                  overrideSource: kMCPOverrideSourceUpstream,
                  estimatedTokens: 120,
                  originalEstimatedTokens: 120,
                ),
              ],
            ),
          );
        }
      }

      final nextVersion = cfg.version + 1;
      final nextOverride = currentDetail.override.copyWith(
        localUpstreams: nextLocal,
        updatedAt: DateTime.now(),
      );
      final nextDeviceOverrides = <MCPDeviceOverride>[
        for (final ov in cfg.deviceOverrides)
          if (ov.machineId == machineId) nextOverride else ov,
        if (!cfg.deviceOverrides.any((ov) => ov.machineId == machineId))
          nextOverride,
      ];
      final nextConfig = MCPConfigSnapshot(
        version: nextVersion,
        settings: cfg.settings,
        upstreams: nextGlobal,
        projects: cfg.projects,
        deviceOverrides: nextDeviceOverrides,
        entryTokens: cfg.entryTokens,
        toolOverrides: cfg.toolOverrides,
        secrets: nextSecrets,
        updatedAt: DateTime.now(),
      );

      final runningCnt = nextRuntimes
          .where((u) => u.status == kMCPLifecycleRunning)
          .length;
      final sleepingCnt = nextRuntimes
          .where((u) => u.status == kMCPLifecycleSleeping)
          .length;
      final totalTools =
          nextRuntimes.fold<int>(0, (s, u) => s + u.exposedTools);
      final totalTokens =
          nextRuntimes.fold<int>(0, (s, u) => s + u.estimatedTokens);
      final oldSum = currentDetail.summary;
      final nextSummary = MCPMachineSummary(
        enabled: oldSum.enabled,
        state: oldSum.state,
        listenAddr: oldSum.listenAddr,
        endpointUrl: oldSum.endpointUrl,
        serverKey: oldSum.serverKey,
        configVersion: nextVersion,
        configHash: oldSum.configHash,
        pendingSyncSessions: oldSum.pendingSyncSessions,
        activeSessions: oldSum.activeSessions,
        inFlightCalls: oldSum.inFlightCalls,
        upstreamCount: nextRuntimes.length,
        runningUpstreams: runningCnt,
        sleepingUpstreams: sleepingCnt,
        failedUpstreams: oldSum.failedUpstreams,
        totalTools: totalTools,
        exposedTools: totalTools,
        estimatedTokens: totalTokens,
        totalMemoryBytes: oldSum.totalMemoryBytes,
        lastError: oldSum.lastError,
        updatedAt: DateTime.now(),
      );
      final nextDetail = MCPMachineDetailResponse(
        machineId: currentDetail.machineId,
        machineName: currentDetail.machineName,
        platform: currentDetail.platform,
        online: currentDetail.online,
        configVersion: nextVersion,
        summary: nextSummary,
        override: nextOverride,
        upstreams: nextRuntimes,
        activeSessions: currentDetail.activeSessions,
        clientStatuses: currentDetail.clientStatuses,
        updatedAt: DateTime.now(),
      );
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
            ..[machineId] = nextDetail;
      final remainingCandidates = scan.candidates
          .where((c) => !importedCandIds.contains(c.id))
          .toList();
      final nextScans = Map<String, MCPClientScanResult>.from(state.scanResults)
        ..[machineId] = MCPClientScanResult(
          machineId: scan.machineId,
          mcpBaseUrl: scan.mcpBaseUrl,
          clients: scan.clients,
          candidates: remainingCandidates,
          scannedAt: scan.scannedAt,
        );
      final nextOverview = state.overview == null
          ? null
          : MCPMachinesOverviewResponse(
              configVersion: nextVersion,
              machines: [
                for (final m in state.overview!.machines)
                  if (m.machineId == machineId)
                    m.copyWith(summary: nextSummary)
                  else
                    m,
              ],
            );

      state = state.copyWith(
        config: nextConfig,
        overview: nextOverview,
        machineDetails: nextDetails,
        scanResults: nextScans,
      );
      return MCPClientImportResult(
        ok: true,
        imported: created + updated,
        created: created,
        updated: updated,
        secretsCreated: secretsCreated,
        configVersion: nextVersion,
        importedIds: importedIds,
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPClientImportResult? res;
    await _runBusy('正在导入所选 MCP 服务并抽离加密密钥…', () async {
      res = await client.mcpImportClients(machineId, imports: selections);
      if (mounted) {
        final importedCandIds = {for (final s in selections) s.candidateId};
        final scan = state.scanResults[machineId];
        if (scan != null) {
          final nextScans =
              Map<String, MCPClientScanResult>.from(state.scanResults)
                ..[machineId] = MCPClientScanResult(
                  machineId: scan.machineId,
                  mcpBaseUrl: scan.mcpBaseUrl,
                  clients: scan.clients,
                  candidates: scan.candidates
                      .where((c) => !importedCandIds.contains(c.id))
                      .toList(),
                  scannedAt: scan.scannedAt,
                );
          state = state.copyWith(scanResults: nextScans);
        }
      }
      // 导入后仅刷新配置与当前设备详情，不再顺带重拉日志与 7 天统计。
      await Future.wait([
        refreshConfig(silent: true),
        loadMachineDetail(machineId, silent: true),
      ]);
    });
    return res;
  }

  Future<List<MCPClientSnapshot>> listSnapshots(
    String machineId, {
    String clientId = '',
  }) async {
    if (_conn.demoMode) {
      final list = state.snapshots[machineId] ?? _demoSnapshots();
      final next = Map<String, List<MCPClientSnapshot>>.from(state.snapshots)
        ..[machineId] = list;
      state = state.copyWith(snapshots: next);
      return clientId.isEmpty
          ? list
          : list.where((s) => s.client == clientId).toList();
    }
    final client = _client();
    if (client == null) return const [];
    final res = await client.mcpListSnapshots(machineId, client: clientId);
    if (mounted) {
      final next = Map<String, List<MCPClientSnapshot>>.from(state.snapshots)
        ..[machineId] = res.items;
      state = state.copyWith(snapshots: next);
    }
    return res.items;
  }

  Future<MCPClientSnapshotContent?> getSnapshotContent(
    String machineId,
    String snapshotId,
  ) async {
    if (_conn.demoMode) {
      final all = state.snapshots[machineId] ?? _demoSnapshots();
      final snap = all.firstWhere(
        (s) => s.id == snapshotId,
        orElse: () => all.first,
      );
      return MCPClientSnapshotContent(
        snapshot: snap,
        snapshotContent: '{\n  "mcpServers": {\n    "old_fs": { "command": "npx" }\n  }\n}\n',
        currentContent: '{\n  "mcpServers": {\n    "qingya": { "url": "http://127.0.0.1:18790/mcp" }\n  }\n}\n',
        restoredPreviewContent: '{\n  "mcpServers": {\n    "old_fs": { "command": "npx" }\n  }\n}\n',
        snapshotBytes: 64,
        currentBytes: 86,
      );
    }
    final client = _client();
    if (client == null) return null;
    return client.mcpGetSnapshot(machineId, snapshotId: snapshotId);
  }

  Future<MCPClientRestoreResult?> restoreSnapshot(
    String machineId,
    MCPClientSnapshot snapshot, {
    String expectedSha256 = '',
  }) async {
    if (_conn.demoMode) {
      return MCPClientRestoreResult(
        ok: true,
        restoredId: snapshot.id,
        client: snapshot.client,
        targetPath: snapshot.targetPath,
        preRestoreSnapshotId: 'pre-${DateTime.now().millisecondsSinceEpoch}',
        backupCreated: true,
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPClientRestoreResult? res;
    await _runBusy(
      '正在创建回滚前备份并恢复快照…',
      () async {
        // expected_sha256 校验的是当前磁盘文件哈希，绝不能误传 backup 里的 sha256_before。
        res = await client.mcpRestoreSnapshot(
          machineId,
          snapshotId: snapshot.id,
          expectedSha256: expectedSha256,
        );
        await listSnapshots(machineId);
      },
      rethrowError: true,
    );
    return res;
  }

  Future<MCPClientDeleteSnapshotsResult?> deleteSnapshot(
    String machineId, {
    String snapshotId = '',
    String clientId = '',
    int keepLatest = 0,
  }) async {
    if (_conn.demoMode) {
      final list = List<MCPClientSnapshot>.from(
        state.snapshots[machineId] ?? _demoSnapshots(),
      );
      final before = list.length;
      if (snapshotId.isNotEmpty) {
        list.removeWhere((s) => s.id == snapshotId);
      }
      final next = Map<String, List<MCPClientSnapshot>>.from(state.snapshots)
        ..[machineId] = list;
      state = state.copyWith(snapshots: next);
      return MCPClientDeleteSnapshotsResult(
        ok: true,
        deletedCount: before - list.length,
        id: snapshotId,
      );
    }
    final client = _client();
    if (client == null) return null;
    final res = await client.mcpDeleteSnapshots(
      machineId,
      snapshotId: snapshotId,
      client: clientId,
      keepLatest: keepLatest,
    );
    await listSnapshots(machineId);
    return res;
  }

  // ---- 内部辅助 ----

  Future<void> _runBusy(
    String hint,
    Future<void> Function() action, {
    bool rethrowError = false,
  }) async {
    state = state.copyWith(busyHint: hint, clearError: true);
    try {
      await action();
    } catch (e) {
      if (mounted) {
        state = state.copyWith(error: _friendlyError(e));
      }
      if (rethrowError) rethrow;
    } finally {
      if (mounted) {
        state = state.copyWith(clearBusyHint: true);
      }
    }
  }

  void _updateDemoServiceLifecycle(
    String machineId,
    String serviceId,
    String nextState,
  ) {
    final detail = state.detailFor(machineId);
    if (detail == null) return;
    final nextUps = [
      for (final u in detail.upstreams)
        if (u.serviceId == serviceId)
          _cloneRuntimeLifecycle(u, nextState)
        else
          u,
    ];
    final totalMem = nextUps.fold<int>(0, (sum, u) => sum + u.memoryBytes);
    final running =
        nextUps.where((u) => u.health == kMCPUpstreamHealthRunning).length;
    final sleeping =
        nextUps.where((u) => u.lifecycle.state == kMCPLifecycleSleeping).length;
    final nextSum = detail.summary.copyWith(
      runningUpstreams: running,
      sleepingUpstreams: sleeping,
      totalMemoryBytes: totalMem,
    );
    final nextDetails =
        Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
          ..[machineId] = detail.copyWith(summary: nextSum, upstreams: nextUps);
    state = state.copyWith(machineDetails: nextDetails);
    onStatusUpdated(machineId, nextSum);
  }

  MCPUpstreamRuntime _cloneRuntimeLifecycle(
    MCPUpstreamRuntime u,
    String nextState,
  ) {
    final running = nextState == kMCPLifecycleRunning;
    final mem = running ? (u.managed ? 71 * 1024 * 1024 : 38 * 1024 * 1024) : 0;
    return MCPUpstreamRuntime(
      serviceId: u.serviceId,
      scope: u.scope,
      upstreamId: u.upstreamId,
      title: u.title,
      transport: u.transport,
      shareScope: u.shareScope,
      enabled: u.enabled,
      managed: u.managed,
      localOnly: u.localOnly,
      status: nextState,
      health: running ? kMCPUpstreamHealthRunning : kMCPUpstreamHealthReady,
      lifecycle: MCPManagedServiceStatus(
        state: nextState,
        managed: u.lifecycle.managed,
        runtime: u.lifecycle.runtime,
        sleepPolicy: u.lifecycle.sleepPolicy,
        idleSleepSec: u.lifecycle.idleSleepSec,
        pid: running ? (u.lifecycle.pid > 0 ? u.lifecycle.pid : 24812) : 0,
        memoryBytes: mem,
        lastActiveAt: DateTime.now(),
        startedAt: running ? DateTime.now() : u.lifecycle.startedAt,
      ),
      exposedTools: u.exposedTools,
      totalTools: u.totalTools,
      estimatedTokens: u.estimatedTokens,
      originalEstimatedTokens: u.originalEstimatedTokens,
      runningInstances: running ? 1 : 0,
      memoryBytes: mem,
      catalogFetchedAt: u.catalogFetchedAt,
      instructions: u.instructions,
      tools: u.tools,
    );
  }

  String _friendlyError(Object e) {
    if (e is RestException) return e.toString();
    final raw = '$e';
    if (raw.contains('SocketException') || raw.contains('Failed host lookup')) {
      return _conn.isLocalMode
          ? '无法连接本机内置服务，请稍候重试或在设置中重启本地服务'
          : '无法连接服务端，请检查网络与服务地址';
    }
    return raw;
  }

  String _maskPreview(String plain) {
    final s = plain.trim();
    if (s.length <= 4) return '····';
    if (s.length <= 10) return '···${s.substring(s.length - 2)}';
    return '${s.substring(0, 2)}···${s.substring(s.length - 4)}';
  }
}

final mcpGatewayRepositoryProvider =
    StateNotifierProvider<McpGatewayRepository, McpGatewayState>((ref) {
  return McpGatewayRepository(ref);
});

/// 本机已接入 MCP 网关的客户端列表（供本地/在线模式切换前后检测配置失配并提醒重新写入）。
final connectedGatewayClientsProvider =
    Provider<List<MCPClientSetupStatus>>((ref) {
  final mcpState = ref.watch(mcpGatewayRepositoryProvider);
  final monitorState = ref.watch(desktopMonitorStateProvider);
  final localMid = monitorState.machineId.trim();
  if (localMid.isNotEmpty &&
      (mcpState.scanResults.containsKey(localMid) ||
          mcpState.machineDetails.containsKey(localMid))) {
    return mcpState.connectedGatewayClientsFor(machineId: localMid);
  }
  final knownIds = <String>{
    ...mcpState.scanResults.keys,
    ...mcpState.machineDetails.keys,
  };
  for (final mid in knownIds) {
    if (DesktopMonitorController.instance.isLocalMachine(mid)) {
      return mcpState.connectedGatewayClientsFor(machineId: mid);
    }
  }
  return mcpState.connectedGatewayClients;
});

/// 是否检测到已有客户端写入过 MCP 网关配置（模式切换后需提醒前往 MCP 网关页重新写入）。
final hasConnectedGatewayClientsProvider = Provider<bool>((ref) {
  return ref.watch(connectedGatewayClientsProvider).isNotEmpty;
});

// ---- 会话详情与用量页联动 Provider ----

@immutable
class SessionMcpLinkageKey {
  const SessionMcpLinkageKey({
    required this.machineId,
    required this.sessionId,
  });

  final String machineId;
  final String sessionId;

  @override
  bool operator ==(Object other) =>
      other is SessionMcpLinkageKey &&
      other.machineId == machineId &&
      other.sessionId == sessionId;

  @override
  int get hashCode => Object.hash(machineId, sessionId);
}

class SessionMcpLinkageData {
  const SessionMcpLinkageData({
    required this.analytics,
    required this.calls,
    this.activeSessions = const [],
    this.gatewaySummary,
  });

  final MCPAnalyticsResponse analytics;
  final MCPCallsListResponse calls;
  final List<MCPActiveSession> activeSessions;
  final MCPMachineSummary? gatewaySummary;

  bool get hasCalls => analytics.counts.all > 0 || calls.items.isNotEmpty;
  bool get hasActiveConnections => activeSessions.isNotEmpty;
  bool get hasLinkage => hasCalls || hasActiveConnections;
}

final sessionMcpLinkageProvider = FutureProvider.autoDispose
    .family<SessionMcpLinkageData?, SessionMcpLinkageKey>((ref, key) async {
  final conn = ref.watch(activeConnectionProvider);
  if (conn.demoMode) {
    return _demoSessionLinkage(key.machineId, key.sessionId);
  }
  if (!conn.canRequestApi || key.sessionId.trim().isEmpty) return null;
  try {
    final client = RestClient(baseUrl: conn.baseUrl, apiKey: conn.apiKey);
    final futures = <Future<dynamic>>[
      client.fetchMcpAnalytics(
        machineId: key.machineId,
        sessionId: key.sessionId,
        groupBy: 'tool',
        limit: 12,
      ),
      client.fetchMcpCalls(
        machineId: key.machineId,
        sessionId: key.sessionId,
        limit: 20,
      ),
      if (key.machineId.trim().isNotEmpty)
        client
            .fetchMcpMachineDetail(key.machineId)
            .then<MCPMachineDetailResponse?>((v) => v)
            .catchError((_) => null),
    ];
    final res = await Future.wait<dynamic>(futures);
    final detail =
        res.length > 2 ? res[2] as MCPMachineDetailResponse? : null;
    final linked = <MCPActiveSession>[
      if (detail != null)
        for (final s in detail.activeSessions)
          if (s.agentSessionId == key.sessionId || s.sessionId == key.sessionId)
            s,
    ];
    return SessionMcpLinkageData(
      analytics: res[0] as MCPAnalyticsResponse,
      calls: res[1] as MCPCallsListResponse,
      activeSessions: linked,
      gatewaySummary: detail?.summary,
    );
  } catch (_) {
    return null;
  }
});

@immutable
class UsageMcpAnalyticsKey {
  const UsageMcpAnalyticsKey({
    required this.fromIso,
    required this.toIso,
    this.machineId = '',
  });

  final String fromIso;
  final String toIso;
  final String machineId;

  @override
  bool operator ==(Object other) =>
      other is UsageMcpAnalyticsKey &&
      other.fromIso == fromIso &&
      other.toIso == toIso &&
      other.machineId == machineId;

  @override
  int get hashCode => Object.hash(fromIso, toIso, machineId);
}

final usageMcpAnalyticsProvider = FutureProvider.autoDispose
    .family<MCPAnalyticsResponse?, UsageMcpAnalyticsKey>((ref, key) async {
  final conn = ref.watch(activeConnectionProvider);
  if (conn.demoMode) {
    return _demoAnalytics(machineId: key.machineId);
  }
  if (!conn.canRequestApi) return null;
  try {
    final client = RestClient(baseUrl: conn.baseUrl, apiKey: conn.apiKey);
    return await client.fetchMcpAnalytics(
      from: DateTime.tryParse(key.fromIso),
      to: DateTime.tryParse(key.toIso),
      machineId: key.machineId,
      groupBy: 'tool',
      limit: 8,
    );
  } catch (_) {
    return null;
  }
});

// ---- 演示模式完整数据集 ----

MCPMachineSummary demoMcpSummaryFor(String machineId) {
  switch (machineId) {
    case 'm-thinkbook':
      return MCPMachineSummary(
        enabled: true,
        state: kMCPGatewayStateRunning,
        listenAddr: '127.0.0.1:18790',
        endpointUrl: 'http://127.0.0.1:18790/mcp',
        serverKey: kMCPDefaultServerKey,
        configVersion: 12,
        pendingSyncSessions: 1,
        activeSessions: 2,
        inFlightCalls: 1,
        upstreamCount: 4,
        runningUpstreams: 3,
        sleepingUpstreams: 1,
        failedUpstreams: 0,
        totalTools: 18,
        exposedTools: 14,
        estimatedTokens: 2180,
        totalMemoryBytes: 112 * 1024 * 1024,
        updatedAt: DateTime.now().subtract(const Duration(seconds: 18)),
      );
    case 'm-macbook':
      return MCPMachineSummary(
        enabled: true,
        state: kMCPGatewayStateRunning,
        listenAddr: '127.0.0.1:18790',
        endpointUrl: 'http://127.0.0.1:18790/mcp',
        serverKey: kMCPDefaultServerKey,
        configVersion: 12,
        pendingSyncSessions: 0,
        activeSessions: 1,
        inFlightCalls: 0,
        upstreamCount: 3,
        runningUpstreams: 2,
        sleepingUpstreams: 1,
        failedUpstreams: 0,
        totalTools: 12,
        exposedTools: 10,
        estimatedTokens: 1540,
        totalMemoryBytes: 42 * 1024 * 1024,
        updatedAt: DateTime.now().subtract(const Duration(seconds: 32)),
      );
    case 'm-macmini':
      return MCPMachineSummary(
        enabled: true,
        state: kMCPGatewayStateRunning,
        listenAddr: '127.0.0.1:18790',
        endpointUrl: 'http://127.0.0.1:18790/mcp',
        serverKey: kMCPDefaultServerKey,
        configVersion: 11,
        activeSessions: 0,
        upstreamCount: 3,
        runningUpstreams: 1,
        sleepingUpstreams: 2,
        totalTools: 12,
        exposedTools: 10,
        estimatedTokens: 1540,
        totalMemoryBytes: 0,
        updatedAt: DateTime.now().subtract(const Duration(minutes: 2)),
      );
    case 'm-ubuntu':
      return const MCPMachineSummary(
        enabled: true,
        state: kMCPGatewayStateDisabled,
        listenAddr: '127.0.0.1:18790',
        configVersion: 10,
      );
    default:
      return const MCPMachineSummary(
        enabled: false,
        state: kMCPGatewayStateDisabled,
      );
  }
}

McpGatewayState _buildDemoMcpState() {
  final now = DateTime.now();
  final upstreams = [
    MCPUpstreamTemplate(
      id: 'context7',
      scope: kMCPScopeGlobal,
      title: 'Context7 文档库',
      description: '跨设备共享的实时框架文档查询服务',
      transport: kMCPTransportStreamableHTTP,
      url: 'https://mcp.context7.com/mcp',
      headers: const {'Authorization': 'Bearer \${secret:CONTEXT7_API_KEY}'},
      shareScope: kMCPShareScopeGlobal,
      enabled: true,
      updatedAt: now.subtract(const Duration(hours: 3)),
    ),
    MCPUpstreamTemplate(
      id: 'github',
      scope: kMCPScopeGlobal,
      title: 'GitHub 仓库',
      description: 'Issue、PR 与代码搜索统一入口',
      transport: kMCPTransportStreamableHTTP,
      url: 'https://api.githubcopilot.com/mcp/',
      headers: const {'Authorization': 'Bearer \${secret:GITHUB_PAT}'},
      shareScope: kMCPShareScopeGlobal,
      tools: const MCPToolFilterRules(deny: ['delete_repository']),
      enabled: true,
      updatedAt: now.subtract(const Duration(hours: 6)),
    ),
    MCPUpstreamTemplate(
      id: 'local-rag',
      scope: kMCPScopeGlobal,
      title: '本地知识库检索',
      description: 'Python 本地托管进程，按需唤醒与空闲自动休眠',
      transport: kMCPTransportStreamableHTTP,
      url: 'http://127.0.0.1:19801/mcp',
      shareScope: kMCPShareScopeGlobal,
      sleepPolicy: kMCPSleepPolicyOnDemand,
      idleSleepSec: 600,
      managed: const MCPManagedProcessConfig(
        enabled: true,
        runtime: kMCPManagedRuntimePython,
        command: 'python3',
        args: ['-m', 'qingya_rag.server', '--port', '19801'],
        readyUrl: 'http://127.0.0.1:19801/health',
        startTimeoutSec: 30,
        stopGraceSec: 5,
      ),
      enabled: true,
      updatedAt: now.subtract(const Duration(days: 1)),
    ),
  ];

  final projects = [
    MCPProject(
      id: 'agent-status',
      name: 'Qingya 轻芽',
      description: '多设备代理状态监控与原生 MCP 网关仓库',
      note: '内部主仓库',
      color: '#159A6E',
      disabledTools: const ['github__force_push'],
      upstreams: [
        MCPUpstreamTemplate(
          id: 'sqlite-dev',
          scope: 'agent-status',
          title: '本地 SQLite 调试',
          transport: kMCPTransportStdio,
          command: 'npx',
          args: const ['-y', '@modelcontextprotocol/server-sqlite', '\${PROJECT_ROOT}/dev.db'],
          shareScope: kMCPShareScopeProject,
          sleepPolicy: kMCPSleepPolicyOnDemand,
          enabled: true,
        ),
      ],
      updatedAt: now.subtract(const Duration(hours: 4)),
    ),
    MCPProject(
      id: 'docs-hub',
      name: '文档中心',
      description: '产品手册与架构设计文档工作区',
      color: '#1C6BA3',
      updatedAt: now.subtract(const Duration(days: 2)),
    ),
  ];

  final overrides = [
    MCPDeviceOverride(
      machineId: 'm-thinkbook',
      enabled: true,
      listenHost: '127.0.0.1',
      listenPort: 18790,
      serverKey: kMCPDefaultServerKey,
      projectRoots: const {
        'agent-status': '/home/demo/projects/agent-status',
        'docs-hub': '/home/demo/docs',
      },
      localUpstreams: const [
        MCPUpstreamTemplate(
          id: 'fs-linux',
          scope: kMCPScopeGlobal,
          title: 'Linux 工作区文件',
          transport: kMCPTransportStdio,
          command: 'npx',
          args: ['-y', '@modelcontextprotocol/server-filesystem', '/home/demo/projects'],
          shareScope: kMCPShareScopeSession,
          sleepPolicy: kMCPSleepPolicyOnDemand,
          enabled: true,
        ),
      ],
      updatedAt: now.subtract(const Duration(hours: 1)),
    ),
    MCPDeviceOverride(
      machineId: 'm-macbook',
      enabled: true,
      listenHost: '127.0.0.1',
      listenPort: 18790,
      serverKey: kMCPDefaultServerKey,
      projectRoots: const {
        'agent-status': '/Users/demo/projects/agent-status',
      },
      updatedAt: now.subtract(const Duration(hours: 2)),
    ),
  ];

  final tokens = [
    MCPEntryToken(
      id: 'tok-default',
      name: 'default',
      tokenSuffix: '···42a9',
      isDefault: true,
      createdAt: now.subtract(const Duration(days: 7)),
      updatedAt: now.subtract(const Duration(days: 7)),
    ),
    MCPEntryToken(
      id: 'tok-claude',
      name: 'Claude Code 专用',
      tokenSuffix: '···88c1',
      clientKind: 'claude-code',
      agent: 'claude',
      color: '#C96F4E',
      createdAt: now.subtract(const Duration(days: 3)),
      updatedAt: now.subtract(const Duration(days: 1)),
    ),
  ];

  final secrets = [
    MCPSecretMeta(
      name: 'CONTEXT7_API_KEY',
      scope: kMCPScopeGlobal,
      description: 'Context7 文档检索 API Key',
      maskedHint: 'sk-···9f2a',
      hasValue: true,
      updatedAt: now.subtract(const Duration(days: 2)),
    ),
    MCPSecretMeta(
      name: 'GITHUB_PAT',
      scope: kMCPScopeGlobal,
      description: 'GitHub 只读代码搜索令牌',
      maskedHint: 'ghp_···7e10',
      hasValue: true,
      updatedAt: now.subtract(const Duration(days: 5)),
    ),
  ];

  final toolOverrides = [
    MCPToolOverride(
      serviceId: 'global/context7',
      originalToolName: 'resolve-library-id',
      scopeType: kMCPOverrideScopeDefault,
      aliasSuffix: 'find_lib',
      description: '根据库名称检索 Context7 规范 ID（精简描述以节省词元）',
      updatedAt: now.subtract(const Duration(hours: 5)),
    ),
  ];

  final config = MCPConfigSnapshot(
    version: 12,
    settings: const MCPGatewaySettings(),
    upstreams: upstreams,
    projects: projects,
    deviceOverrides: overrides,
    entryTokens: tokens,
    toolOverrides: toolOverrides,
    secrets: secrets,
    updatedAt: now.subtract(const Duration(minutes: 10)),
  );

  final overview = MCPMachinesOverviewResponse(
    configVersion: 12,
    machines: [
      MCPMachineOverviewItem(
        machineId: 'm-thinkbook',
        machineName: 'ThinkPad-X1',
        platform: 'linux',
        online: true,
        summary: demoMcpSummaryFor('m-thinkbook'),
      ),
      MCPMachineOverviewItem(
        machineId: 'm-macbook',
        machineName: 'MacBook-Pro',
        platform: 'darwin',
        online: true,
        summary: demoMcpSummaryFor('m-macbook'),
      ),
      MCPMachineOverviewItem(
        machineId: 'm-macmini',
        machineName: 'Mac mini',
        platform: 'darwin',
        online: true,
        summary: demoMcpSummaryFor('m-macmini'),
      ),
      MCPMachineOverviewItem(
        machineId: 'm-ubuntu',
        machineName: 'Ubuntu-Server',
        platform: 'linux',
        online: false,
        summary: demoMcpSummaryFor('m-ubuntu'),
      ),
    ],
  );

  final thinkpadUpstreams = [
    MCPUpstreamRuntime(
      serviceId: 'global/context7',
      scope: kMCPScopeGlobal,
      upstreamId: 'context7',
      title: 'Context7 文档库',
      transport: kMCPTransportStreamableHTTP,
      shareScope: kMCPShareScopeGlobal,
      enabled: true,
      status: kMCPLifecycleRunning,
      health: kMCPUpstreamHealthRunning,
      lifecycle: const MCPManagedServiceStatus(state: kMCPLifecycleRunning),
      exposedTools: 2,
      totalTools: 2,
      estimatedTokens: 320,
      originalEstimatedTokens: 540,
      runningInstances: 1,
      tools: const [
        MCPCatalogToolItem(
          originalName: 'resolve-library-id',
          exposedName: 'context7__find_lib',
          effectiveName: 'context7__find_lib',
          aliasSuffix: 'find_lib',
          description: 'Resolves a general library name into a Context7-compatible library ID.',
          effectiveDescription: '根据库名称检索 Context7 规范 ID（精简描述以节省词元）',
          overrideSource: kMCPOverrideSourceDefault,
          aliasSource: kMCPOverrideSourceDefault,
          descriptionSource: kMCPOverrideSourceDefault,
          estimatedTokens: 140,
          originalEstimatedTokens: 290,
          allowed: true,
        ),
        MCPCatalogToolItem(
          originalName: 'get-library-docs',
          exposedName: 'context7__get-library-docs',
          effectiveName: 'context7__get-library-docs',
          description: 'Fetches up-to-date documentation for a library.',
          effectiveDescription: 'Fetches up-to-date documentation for a library.',
          overrideSource: kMCPOverrideSourceUpstream,
          estimatedTokens: 180,
          originalEstimatedTokens: 250,
          allowed: true,
        ),
      ],
    ),
    MCPUpstreamRuntime(
      serviceId: 'global/local-rag',
      scope: kMCPScopeGlobal,
      upstreamId: 'local-rag',
      title: '本地知识库检索',
      transport: kMCPTransportStreamableHTTP,
      shareScope: kMCPShareScopeGlobal,
      enabled: true,
      managed: true,
      status: kMCPLifecycleRunning,
      health: kMCPUpstreamHealthRunning,
      lifecycle: MCPManagedServiceStatus(
        state: kMCPLifecycleRunning,
        managed: true,
        runtime: kMCPManagedRuntimePython,
        sleepPolicy: kMCPSleepPolicyOnDemand,
        idleSleepSec: 600,
        pid: 18422,
        memoryBytes: 74 * 1024 * 1024,
        startedAt: now.subtract(const Duration(minutes: 28)),
        lastActiveAt: now.subtract(const Duration(seconds: 40)),
      ),
      exposedTools: 4,
      totalTools: 4,
      estimatedTokens: 640,
      originalEstimatedTokens: 640,
      runningInstances: 1,
      memoryBytes: 74 * 1024 * 1024,
      tools: const [
        MCPCatalogToolItem(
          originalName: 'semantic_search',
          exposedName: 'local-rag__semantic_search',
          effectiveName: 'local-rag__semantic_search',
          description: 'Search indexed project notes using semantic embeddings.',
          effectiveDescription: 'Search indexed project notes using semantic embeddings.',
          estimatedTokens: 190,
          originalEstimatedTokens: 190,
          allowed: true,
        ),
      ],
    ),
    const MCPUpstreamRuntime(
      serviceId: 'global/fs-linux',
      scope: kMCPScopeGlobal,
      upstreamId: 'fs-linux',
      title: 'Linux 工作区文件',
      transport: kMCPTransportStdio,
      shareScope: kMCPShareScopeSession,
      enabled: true,
      localOnly: true,
      status: kMCPLifecycleSleeping,
      health: kMCPUpstreamHealthReady,
      lifecycle: MCPManagedServiceStatus(
        state: kMCPLifecycleSleeping,
        managed: false,
        sleepPolicy: kMCPSleepPolicyOnDemand,
        idleSleepSec: 600,
        memoryBytes: 0,
      ),
      exposedTools: 8,
      totalTools: 12,
      estimatedTokens: 1220,
      originalEstimatedTokens: 1680,
      runningInstances: 0,
      memoryBytes: 0,
    ),
  ];

  final thinkpadDetail = MCPMachineDetailResponse(
    machineId: 'm-thinkbook',
    machineName: 'ThinkPad-X1',
    platform: 'linux',
    online: true,
    configVersion: 12,
    summary: demoMcpSummaryFor('m-thinkbook'),
    override: overrides.first,
    upstreams: thinkpadUpstreams,
    activeSessions: [
      MCPActiveSession(
        sessionId: 'mcp-sess-1',
        clientName: 'Claude Code',
        clientKind: 'claude-code',
        tokenName: 'Claude Code 专用',
        tokenSuffix: '···88c1',
        projectId: 'agent-status',
        autoMode: true,
        pendingSync: true,
        configVersion: 11,
        inFlightCalls: 1,
        toolCount: 14,
        connectedAt: now.subtract(const Duration(minutes: 25)),
        lastActiveAt: now.subtract(const Duration(seconds: 12)),
        agentSessionId: 's1',
        agentSessionName: 'auth-service',
        agentSessionState: 'confirm',
        agentSlug: 'claude',
        agentSessionCwd: '/home/demo/projects/auth-service',
        linkConfidence: kMCPLinkConfidenceExact,
      ),
      MCPActiveSession(
        sessionId: 'mcp-sess-2',
        clientName: 'Codex',
        clientKind: 'codex',
        tokenName: 'default',
        tokenSuffix: '···42a9',
        autoMode: true,
        pendingSync: false,
        configVersion: 12,
        toolCount: 14,
        connectedAt: now.subtract(const Duration(minutes: 10)),
        lastActiveAt: now.subtract(const Duration(minutes: 1)),
      ),
    ],
    clientStatuses: _demoClientStatuses(),
    updatedAt: now,
  );

  final macDetail = MCPMachineDetailResponse(
    machineId: 'm-macbook',
    machineName: 'MacBook-Pro',
    platform: 'darwin',
    online: true,
    configVersion: 12,
    summary: demoMcpSummaryFor('m-macbook'),
    override: overrides[1],
    upstreams: [thinkpadUpstreams.first, thinkpadUpstreams[1]],
    activeSessions: [
      MCPActiveSession(
        sessionId: 'mcp-sess-mac-1',
        clientName: 'Codex',
        clientKind: 'codex',
        tokenName: 'default',
        tokenSuffix: '···42a9',
        autoMode: true,
        pendingSync: false,
        configVersion: 12,
        toolCount: 10,
        connectedAt: now.subtract(const Duration(minutes: 40)),
        lastActiveAt: now.subtract(const Duration(minutes: 2)),
        agentSessionId: 's2',
        agentSessionName: 'file-center',
        agentSessionState: 'working',
        agentSlug: 'codex',
        agentSessionCwd: '/Users/demo/projects/file-center',
        linkConfidence: kMCPLinkConfidenceInferred,
      ),
    ],
    clientStatuses: _demoClientStatuses(),
    updatedAt: now,
  );

  return McpGatewayState(
    config: config,
    overview: overview,
    machineDetails: {
      'm-thinkbook': thinkpadDetail,
      'm-macbook': macDetail,
      'm-macmini': MCPMachineDetailResponse(
        machineId: 'm-macmini',
        machineName: 'Mac mini',
        platform: 'darwin',
        online: true,
        configVersion: 11,
        summary: demoMcpSummaryFor('m-macmini'),
        override: const MCPDeviceOverride(machineId: 'm-macmini'),
        upstreams: [thinkpadUpstreams.first],
        clientStatuses: _demoClientStatuses(),
        updatedAt: now,
      ),
      'm-ubuntu': MCPMachineDetailResponse(
        machineId: 'm-ubuntu',
        machineName: 'Ubuntu-Server',
        platform: 'linux',
        online: false,
        configVersion: 10,
        summary: demoMcpSummaryFor('m-ubuntu'),
        override: const MCPDeviceOverride(machineId: 'm-ubuntu'),
        updatedAt: now,
      ),
    },
    scanResults: {'m-thinkbook': _demoScanResult('m-thinkbook')},
    snapshots: {'m-thinkbook': _demoSnapshots()},
    callsPage: _filterDemoCalls(const McpCallsFilter()),
    analytics: _demoAnalytics(),
    initialized: true,
  );
}

List<MCPClientSetupStatus> _demoClientStatuses() {
  return [
    for (final id in kMCPPresetClientIds)
      MCPClientSetupStatus(
        client: id,
        displayName: mcpClientDisplayName(id),
        format: id == 'codex'
            ? kMCPClientFormatTOML
            : (id == 'vscode' || id == 'opencode'
                ? kMCPClientFormatJSONC
                : kMCPClientFormatJSON),
        supported: true,
        installed: const {'claude-code', 'codex', 'cursor', 'vscode', 'opencode'}
            .contains(id),
        defaultPath: id == 'codex'
            ? '~/.codex/config.toml'
            : '~/.config/$id/mcp.json',
        candidatePaths: [
          id == 'codex' ? '~/.codex/config.toml' : '~/.config/$id/mcp.json',
        ],
        fileExists: const {'claude-code', 'codex', 'cursor', 'vscode'}
            .contains(id),
        configured: const {'claude-code', 'codex'}.contains(id),
        serverKey: const {'claude-code', 'codex'}.contains(id)
            ? kMCPDefaultServerKey
            : '',
        reusableOldMcps: id == 'cursor' ? const ['legacy-github', 'local-sqlite'] : const [],
      ),
  ];
}

MCPClientScanResult _demoScanResult(String machineId) {
  return MCPClientScanResult(
    machineId: machineId,
    mcpBaseUrl: 'http://127.0.0.1:18790/mcp',
    clients: _demoClientStatuses(),
    candidates: const [
      MCPImportCandidate(
        id: 'cand-1',
        sourceClient: 'claude-code',
        sourcePath: '~/.claude.json',
        rawName: 'linear-mcp',
        suggestedId: 'linear',
        transport: kMCPTransportStreamableHTTP,
        isRemote: true,
        defaultTarget: kMCPImportTargetGlobal,
        redactedDefinition: MCPUpstreamTemplate(
          id: 'linear',
          title: 'Linear 议题',
          transport: kMCPTransportStreamableHTTP,
          url: 'https://mcp.linear.app/mcp',
        ),
        detectedSecrets: ['Authorization'],
        conflict: kMCPImportConflictNone,
      ),
      MCPImportCandidate(
        id: 'cand-2',
        sourceClient: 'cursor',
        sourcePath: '~/.cursor/mcp.json',
        rawName: 'local-sqlite',
        suggestedId: 'local-sqlite',
        transport: kMCPTransportStdio,
        isRemote: false,
        defaultTarget: kMCPImportTargetDeviceOverride,
        redactedDefinition: MCPUpstreamTemplate(
          id: 'local-sqlite',
          title: '本地 SQLite 查询',
          transport: kMCPTransportStdio,
          command: 'npx',
          args: ['-y', '@modelcontextprotocol/server-sqlite', './app.db'],
        ),
        conflict: kMCPImportConflictNone,
      ),
      MCPImportCandidate(
        id: 'cand-3',
        sourceClient: 'codex',
        sourcePath: '~/.codex/config.toml',
        rawName: 'figma-remote',
        suggestedId: 'figma',
        transport: kMCPTransportStreamableHTTP,
        isRemote: true,
        defaultTarget: kMCPImportTargetGlobal,
        redactedDefinition: MCPUpstreamTemplate(
          id: 'figma',
          title: 'Figma 设计稿',
          transport: kMCPTransportStreamableHTTP,
          url: 'https://mcp.figma.com/mcp',
        ),
        detectedSecrets: ['FIGMA_TOKEN'],
        conflict: kMCPImportConflictNone,
      ),
    ],
    scannedAt: DateTime.now(),
  );
}

List<MCPClientSnapshot> _demoSnapshots() {
  final now = DateTime.now();
  return [
    MCPClientSnapshot(
      id: 'snap-demo-1',
      client: 'claude-code',
      targetPath: '~/.claude.json',
      existedBefore: true,
      sha256Before: '8a91b2c3d4e5f607',
      createdAt: now.subtract(const Duration(hours: 5)),
      archivedUpstreams: const ['old-context7'],
      serverKey: kMCPDefaultServerKey,
      kind: kMCPSnapshotKindApply,
      matchesCurrent: false,
    ),
    MCPClientSnapshot(
      id: 'snap-demo-2',
      client: 'codex',
      targetPath: '~/.codex/config.toml',
      existedBefore: true,
      sha256Before: '1234abcd5678ef90',
      createdAt: now.subtract(const Duration(days: 1)),
      serverKey: kMCPDefaultServerKey,
      kind: kMCPSnapshotKindApply,
      matchesCurrent: false,
    ),
  ];
}

final _demoCalls = <MCPCallSummary>[
  MCPCallSummary(
    callId: 'call-demo-1',
    machineId: 'm-thinkbook',
    machineName: 'ThinkPad-X1',
    sessionId: 'mcp-sess-1',
    agentSessionId: 's1',
    clientName: 'Claude Code',
    clientKind: 'claude-code',
    tokenName: 'Claude Code 专用',
    projectId: 'agent-status',
    upstreamId: 'context7',
    serviceId: 'global/context7',
    toolName: 'context7__find_lib',
    originalToolName: 'resolve-library-id',
    status: kMCPCallStatusOK,
    durationMs: 245,
    hasDetail: true,
    requestBytes: 184,
    responseBytes: 1620,
    occurredAt: DateTime.now().subtract(const Duration(minutes: 2)),
  ),
  MCPCallSummary(
    callId: 'call-demo-2',
    machineId: 'm-thinkbook',
    machineName: 'ThinkPad-X1',
    sessionId: 'mcp-sess-1',
    agentSessionId: 's1',
    clientName: 'Claude Code',
    clientKind: 'claude-code',
    projectId: 'agent-status',
    upstreamId: 'local-rag',
    serviceId: 'global/local-rag',
    toolName: 'local-rag__semantic_search',
    originalToolName: 'semantic_search',
    status: kMCPCallStatusOK,
    durationMs: 412,
    hasDetail: true,
    requestBytes: 220,
    responseBytes: 3480,
    occurredAt: DateTime.now().subtract(const Duration(minutes: 5)),
  ),
  MCPCallSummary(
    callId: 'call-demo-3',
    machineId: 'm-macbook',
    machineName: 'MacBook-Pro',
    sessionId: 'mcp-sess-mac-1',
    agentSessionId: 's2',
    clientName: 'Codex',
    clientKind: 'codex',
    upstreamId: 'github',
    serviceId: 'global/github',
    toolName: 'github__search_code',
    originalToolName: 'search_code',
    status: kMCPCallStatusToolError,
    durationMs: 680,
    errorSummary: 'rate limit exceeded (403)',
    hasDetail: true,
    occurredAt: DateTime.now().subtract(const Duration(minutes: 14)),
  ),
  MCPCallSummary(
    callId: 'call-demo-4',
    machineId: 'm-thinkbook',
    machineName: 'ThinkPad-X1',
    sessionId: 'mcp-sess-1',
    agentSessionId: 's1',
    clientName: 'Claude Code',
    clientKind: 'claude-code',
    upstreamId: 'github',
    serviceId: 'global/github',
    toolName: 'github__delete_repository',
    originalToolName: 'delete_repository',
    status: kMCPCallStatusBlocked,
    durationMs: 4,
    errorSummary: '已被工具黑名单策略拦截',
    hasDetail: false,
    occurredAt: DateTime.now().subtract(const Duration(minutes: 22)),
  ),
];

MCPCallsListResponse _filterDemoCalls(McpCallsFilter f) {
  final (from, to) = f.resolveTimeBounds();
  final scoped = _demoCalls.where((c) {
    if (from != null && c.occurredAt != null && c.occurredAt!.isBefore(from)) {
      return false;
    }
    if (to != null && c.occurredAt != null && c.occurredAt!.isAfter(to)) {
      return false;
    }
    if (f.machineId.isNotEmpty && c.machineId != f.machineId) return false;
    if (f.upstreamId.isNotEmpty && c.upstreamId != f.upstreamId) return false;
    if (f.projectId.isNotEmpty && c.projectId != f.projectId) return false;
    if (f.client.isNotEmpty &&
        c.clientKind.toLowerCase() != f.client.toLowerCase() &&
        c.clientName.toLowerCase() != f.client.toLowerCase()) {
      return false;
    }
    if (f.keyword.trim().isNotEmpty) {
      final q = f.keyword.trim().toLowerCase();
      final hay = '${c.toolName} ${c.upstreamId} ${c.clientName} ${c.errorSummary}'.toLowerCase();
      if (!hay.contains(q)) return false;
    }
    return true;
  }).toList();
  final counts = MCPCallStatusCounts(
    all: scoped.length,
    ok: scoped.where((c) => c.status == kMCPCallStatusOK).length,
    toolError: scoped.where((c) => c.status == kMCPCallStatusToolError).length,
    failed: scoped.where((c) => c.status == kMCPCallStatusFailed).length,
    blocked: scoped.where((c) => c.status == kMCPCallStatusBlocked).length,
    cancelled: scoped.where((c) => c.status == kMCPCallStatusCancelled).length,
  );
  final items = f.status.isEmpty
      ? scoped
      : scoped.where((c) => c.status == f.status).toList();
  return MCPCallsListResponse(
    items: items,
    total: items.length,
    limit: 50,
    offset: 0,
    hasMore: false,
    counts: counts,
  );
}

MCPAnalyticsResponse _demoAnalytics({String machineId = ''}) {
  final filtered = machineId.isEmpty
      ? _demoCalls
      : _demoCalls.where((c) => c.machineId == machineId).toList();
  final okCount = filtered.where((c) => c.status == kMCPCallStatusOK).length;
  final errCount = filtered
      .where((c) =>
          c.status == kMCPCallStatusToolError ||
          c.status == kMCPCallStatusFailed)
      .length;
  final blockedCount =
      filtered.where((c) => c.status == kMCPCallStatusBlocked).length;
  return MCPAnalyticsResponse(
    from: DateTime.now().subtract(const Duration(days: 7)),
    to: DateTime.now(),
    groupBy: 'tool',
    counts: MCPCallStatusCounts(
      all: filtered.length * 6,
      ok: okCount * 6,
      toolError: errCount * 6,
      blocked: blockedCount * 6,
    ),
    avgDurationMs: 318,
    groups: const [
      MCPAnalyticsGroup(
        key: 'context7__find_lib',
        label: 'context7__find_lib',
        upstreamId: 'context7',
        callCount: 11,
        okCount: 11,
        errorCount: 0,
        errorRate: 0.0,
        avgDurationMs: 224,
      ),
      MCPAnalyticsGroup(
        key: 'local-rag__semantic_search',
        label: 'local-rag__semantic_search',
        upstreamId: 'local-rag',
        callCount: 8,
        okCount: 8,
        errorCount: 0,
        errorRate: 0.0,
        avgDurationMs: 386,
      ),
      MCPAnalyticsGroup(
        key: 'github__search_code',
        label: 'github__search_code',
        upstreamId: 'github',
        callCount: 5,
        okCount: 4,
        errorCount: 1,
        errorRate: 0.2,
        avgDurationMs: 540,
      ),
    ],
  );
}

SessionMcpLinkageData? _demoSessionLinkage(
  String machineId,
  String sessionId,
) {
  final demo = _buildDemoMcpState();
  final detail = machineId.isNotEmpty
      ? demo.detailFor(machineId)
      : (demo.machineDetails.isNotEmpty
          ? demo.machineDetails.values.first
          : null);
  final linkedSessions = <MCPActiveSession>[
    for (final d in demo.machineDetails.values)
      if (machineId.isEmpty || d.machineId == machineId)
        for (final s in d.activeSessions)
          if (s.agentSessionId == sessionId || s.sessionId == sessionId) s,
  ];
  final matched = _demoCalls
      .where((c) => c.sessionId == sessionId || c.agentSessionId == sessionId)
      .toList();
  if (matched.isEmpty && linkedSessions.isEmpty) return null;
  final okCount = matched.where((c) => c.status == kMCPCallStatusOK).length;
  final errCount = matched
      .where((c) =>
          c.status == kMCPCallStatusToolError ||
          c.status == kMCPCallStatusFailed)
      .length;
  final blockedCount =
      matched.where((c) => c.status == kMCPCallStatusBlocked).length;
  final avgMs = matched.isEmpty
      ? 0
      : (matched.fold<int>(0, (s, c) => s + c.durationMs) / matched.length)
          .round();
  final byTool = <String, List<MCPCallSummary>>{};
  for (final c in matched) {
    byTool.putIfAbsent(c.toolName, () => []).add(c);
  }
  final groups = [
    for (final e in byTool.entries)
      MCPAnalyticsGroup(
        key: e.key,
        label: e.key,
        upstreamId: e.value.first.upstreamId,
        callCount: e.value.length,
        okCount: e.value.where((c) => c.status == kMCPCallStatusOK).length,
        errorCount: e.value
            .where((c) =>
                c.status == kMCPCallStatusToolError ||
                c.status == kMCPCallStatusFailed)
            .length,
        blockedCount:
            e.value.where((c) => c.status == kMCPCallStatusBlocked).length,
        errorRate: e.value.isEmpty
            ? 0
            : e.value
                    .where((c) =>
                        c.status == kMCPCallStatusToolError ||
                        c.status == kMCPCallStatusFailed)
                    .length /
                e.value.length,
        avgDurationMs: (e.value.fold<int>(0, (s, c) => s + c.durationMs) /
                e.value.length)
            .round(),
      ),
  ];
  return SessionMcpLinkageData(
    analytics: MCPAnalyticsResponse(
      groupBy: 'tool',
      counts: MCPCallStatusCounts(
        all: matched.length,
        ok: okCount,
        toolError: errCount,
        blocked: blockedCount,
      ),
      avgDurationMs: avgMs,
      groups: groups,
    ),
    calls: MCPCallsListResponse(
      items: matched,
      total: matched.length,
      counts: MCPCallStatusCounts(
        all: matched.length,
        ok: okCount,
        toolError: errCount,
        blocked: blockedCount,
      ),
    ),
    activeSessions: linkedSessions,
    gatewaySummary: detail?.summary,
  );
}

class _ClientGatewayIntent {
  const _ClientGatewayIntent({
    required this.configured,
    this.targetPath = '',
    this.serverKey = '',
    this.tokenId = '',
    this.archiveOldMcps = false,
  });

  final bool configured;
  final String targetPath;
  final String serverKey;
  final String tokenId;
  final bool archiveOldMcps;
}

class _BatchAgentVisibilityIntent {
  const _BatchAgentVisibilityIntent({
    required this.items,
    required this.targets,
    this.deviceOverrideOps = const {},
    required this.isRollbackBaseline,
    required this.baselineGlobalRules,
    required this.baselineLocalRules,
    this.baselineDeviceAgentOverrides = const {},
  });

  final List<MCPAgentVisibilityBatchItem> items;
  final Map<String, bool> targets;
  final Map<String, bool?> deviceOverrideOps;
  final bool isRollbackBaseline;
  final Map<String, MCPAgentVisibilityRules> baselineGlobalRules;
  final Map<String, MCPAgentVisibilityRules> baselineLocalRules;
  final Map<String, Map<String, bool>> baselineDeviceAgentOverrides;
}
