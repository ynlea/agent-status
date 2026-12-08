import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/mcp_models.dart';
import '../../domain/models.dart';
import '../api/mcp_api.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';

/// 当前网关页选中的标签页索引（0 服务 / 1 客户端 / 2 项目 / 3 调用）。
final mcpGatewayTabProvider = StateProvider<int>((ref) => 0);

/// 当前网关页聚焦的设备 ID（支持通过 `/gateway?machine=<id>` 深链切换）。
final mcpSelectedMachineIdProvider = StateProvider<String?>((ref) => null);

class McpCallsFilter {
  const McpCallsFilter({
    this.machineId = '',
    this.status = '',
    this.upstreamId = '',
    this.projectId = '',
    this.keyword = '',
  });

  final String machineId;
  final String status;
  final String upstreamId;
  final String projectId;
  final String keyword;

  McpCallsFilter copyWith({
    String? machineId,
    String? status,
    String? upstreamId,
    String? projectId,
    String? keyword,
  }) {
    return McpCallsFilter(
      machineId: machineId ?? this.machineId,
      status: status ?? this.status,
      upstreamId: upstreamId ?? this.upstreamId,
      projectId: projectId ?? this.projectId,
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
    _ref.listen<AppSettings>(settingsProvider, (prev, next) {
      if (prev?.baseUrl != next.baseUrl ||
          prev?.apiKey != next.apiKey ||
          prev?.demoMode != next.demoMode) {
        unawaited(refreshAll());
      }
    });
  }

  final Ref _ref;
  Timer? _wsConfigDebounce;
  Timer? _wsCallsDebounce;

  AppSettings get _settings => _ref.read(settingsProvider);

  RestClient? _client() {
    final s = _settings;
    if (s.demoMode || !s.isConfigured) return null;
    return createRestClient(s.baseUrl, s.apiKey);
  }

  /// 供测试注入自定义 RestClient 校验线协议载荷。
  @visibleForTesting
  RestClient createRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  @override
  void dispose() {
    _wsConfigDebounce?.cancel();
    _wsCallsDebounce?.cancel();
    super.dispose();
  }

  // ---- WebSocket 增量联动 ----

  void onConfigUpdated({int version = 0, String machineId = ''}) {
    final s = _settings;
    if (!s.isConfigured || s.demoMode || !state.initialized) return;
    _wsConfigDebounce?.cancel();
    _wsConfigDebounce = Timer(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      unawaited(refreshAll(silent: true));
      if (machineId.isNotEmpty && state.machineDetails.containsKey(machineId)) {
        unawaited(loadMachineDetail(machineId, silent: true));
      }
    });
  }

  void onStatusUpdated(String machineId, MCPMachineSummary summary) {
    if (!mounted || machineId.isEmpty) return;
    final overview = state.overview;
    if (overview != null) {
      final updatedList = [
        for (final item in overview.machines)
          if (item.machineId == machineId)
            item.copyWith(summary: summary)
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
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
            ..[machineId] = detail.copyWith(summary: summary);
      state = state.copyWith(machineDetails: nextDetails);
    }
  }

  void onCallsUpdated({String machineId = '', int accepted = 0}) {
    final s = _settings;
    if (!s.isConfigured || s.demoMode || !state.initialized) return;
    _wsCallsDebounce?.cancel();
    _wsCallsDebounce = Timer(const Duration(milliseconds: 900), () {
      if (!mounted) return;
      unawaited(loadCalls(silent: true));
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
    state = state.copyWith(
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

  Future<void> refreshAll({bool silent = false}) async {
    final s = _settings;
    if (s.demoMode) {
      if (!state.initialized || state.config == null) {
        state = _buildDemoMcpState();
      }
      return;
    }
    if (!s.isConfigured) {
      state = const McpGatewayState(initialized: true);
      return;
    }
    if (!silent) {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final client = RestClient(baseUrl: s.baseUrl, apiKey: s.apiKey);
      final results = await Future.wait<dynamic>([
        client.fetchMcpConfig(),
        client.fetchMcpMachines(),
        client.fetchMcpCalls(
          machineId: state.callsFilter.machineId,
          status: state.callsFilter.status,
          upstreamId: state.callsFilter.upstreamId,
          projectId: state.callsFilter.projectId,
          keyword: state.callsFilter.keyword,
          limit: 50,
        ),
        client.fetchMcpAnalytics(
          from: DateTime.now().subtract(const Duration(days: 7)),
          to: DateTime.now(),
          groupBy: 'tool',
          limit: 12,
        ),
      ]);
      if (!mounted) return;
      final config = results[0] as MCPConfigSnapshot;
      final overview = results[1] as MCPMachinesOverviewResponse;
      final calls = results[2] as MCPCallsListResponse;
      final analytics = results[3] as MCPAnalyticsResponse;
      state = state.copyWith(
        config: config,
        overview: overview,
        callsPage: calls,
        analytics: analytics,
        loading: false,
        initialized: true,
        clearError: true,
      );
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
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        loading: false,
        initialized: true,
        error: silent ? state.error : _friendlyError(e),
      );
    }
  }

  Future<MCPMachineDetailResponse?> loadMachineDetail(
    String machineId, {
    bool silent = false,
  }) async {
    final mid = machineId.trim();
    if (mid.isEmpty) return null;
    if (_settings.demoMode) {
      if (!state.initialized) state = _buildDemoMcpState();
      return state.machineDetails[mid];
    }
    final client = _client();
    if (client == null) return null;
    try {
      final detail = await client.fetchMcpMachineDetail(mid);
      if (!mounted) return detail;
      final nextDetails =
          Map<String, MCPMachineDetailResponse>.from(state.machineDetails)
            ..[mid] = detail;
      state = state.copyWith(machineDetails: nextDetails);
      return detail;
    } catch (e) {
      if (!silent && mounted) {
        state = state.copyWith(error: _friendlyError(e));
      }
      return null;
    }
  }

  Future<void> loadCalls({
    McpCallsFilter? filter,
    bool silent = false,
  }) async {
    final nextFilter = filter ?? state.callsFilter;
    if (filter != null) {
      state = state.copyWith(callsFilter: nextFilter);
    }
    if (_settings.demoMode) {
      if (!state.initialized) state = _buildDemoMcpState();
      state = state.copyWith(
        callsPage: _filterDemoCalls(nextFilter),
        callsLoading: false,
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    if (!silent) {
      state = state.copyWith(callsLoading: true);
    }
    try {
      final page = await client.fetchMcpCalls(
        machineId: nextFilter.machineId,
        status: nextFilter.status,
        upstreamId: nextFilter.upstreamId,
        projectId: nextFilter.projectId,
        keyword: nextFilter.keyword,
        limit: 50,
      );
      if (!mounted) return;
      state = state.copyWith(callsPage: page, callsLoading: false);
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        callsLoading: false,
        error: silent ? state.error : _friendlyError(e),
      );
    }
  }

  // ---- 配置变更操作 ----

  Future<void> updateSettings(MCPGatewaySettings settings) async {
    if (_settings.demoMode) {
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
    await _runBusy('正在保存全局网关策略…', () async {
      await client.updateMcpSettings(settings);
      await refreshAll(silent: true);
    });
  }

  Future<void> upsertGlobalUpstream(MCPUpstreamTemplate upstream) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final normalized = upstream.copyWith(
        scope: kMCPScopeGlobal,
        updatedAt: DateTime.now(),
      );
      final list = [
        for (final u in cur.upstreams)
          if (u.id != normalized.id) u,
        normalized,
      ];
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, upstreams: list),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在保存全局服务 ${upstream.displayTitle}…', () async {
      await client.upsertMcpUpstream(upstream);
      await refreshAll(silent: true);
    });
  }

  Future<void> toggleGlobalUpstream(
    MCPUpstreamTemplate upstream,
    bool enabled,
  ) =>
      upsertGlobalUpstream(upstream.copyWith(enabled: enabled));

  Future<void> deleteGlobalUpstream(String id) async {
    if (_settings.demoMode) {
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
      await client.deleteMcpUpstream(id);
      await refreshAll(silent: true);
    });
  }

  Future<void> upsertProject(MCPProject project) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final next = project.copyWith(updatedAt: DateTime.now());
      final list = [
        for (final p in cur.projects)
          if (p.id != next.id) p,
        next,
      ];
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, projects: list),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在保存项目 ${project.name}…', () async {
      await client.upsertMcpProject(project);
      await refreshAll(silent: true);
    });
  }

  Future<void> deleteProject(String projectId) async {
    if (_settings.demoMode) {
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
      await client.deleteMcpProject(projectId);
      await refreshAll(silent: true);
    });
  }

  Future<void> upsertProjectUpstream(
    String projectId,
    MCPUpstreamTemplate upstream,
  ) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final normalized =
          upstream.copyWith(scope: projectId, updatedAt: DateTime.now());
      final nextProjects = [
        for (final p in cur.projects)
          if (p.id == projectId)
            p.copyWith(
              upstreams: [
                for (final u in p.upstreams)
                  if (u.id != normalized.id) u,
                normalized,
              ],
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
      await client.upsertMcpProjectUpstream(projectId, upstream);
      await refreshAll(silent: true);
    });
  }

  Future<void> deleteProjectUpstream(
    String projectId,
    String upstreamId,
  ) async {
    if (_settings.demoMode) {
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
      await client.deleteMcpProjectUpstream(projectId, upstreamId);
      await refreshAll(silent: true);
    });
  }

  Future<void> upsertDeviceOverride(MCPDeviceOverride override) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final nextOv = override.copyWith(updatedAt: DateTime.now());
      final list = [
        for (final o in cur.deviceOverrides)
          if (o.machineId != nextOv.machineId) o,
        nextOv,
      ];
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
    await _runBusy('正在保存设备覆写配置…', () async {
      await client.upsertMcpDeviceOverride(override);
      await Future.wait([
        refreshAll(silent: true),
        loadMachineDetail(override.machineId, silent: true),
      ]);
    });
  }

  Future<void> toggleMachineGateway(String machineId, bool enabled) async {
    final existing = state.detailFor(machineId)?.override ??
        state.config?.overrideFor(machineId) ??
        MCPDeviceOverride(machineId: machineId);
    await upsertDeviceOverride(existing.copyWith(enabled: enabled));
  }

  Future<void> upsertSecret(
    String name,
    MCPSecretUpsertRequest req,
  ) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final masked = _maskPreview(req.value);
      final meta = MCPSecretMeta(
        name: name,
        scope: req.scope.isEmpty ? kMCPScopeGlobal : req.scope,
        description: req.description,
        maskedHint: masked,
        hasValue: true,
        updatedAt: DateTime.now(),
      );
      final list = [
        for (final s in cur.secrets)
          if (!(s.name == meta.name && s.scope == meta.scope)) s,
        meta,
      ];
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, secrets: list),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy('正在加密保存密钥 $name…', () async {
      await client.upsertMcpSecret(name, req);
      await refreshAll(silent: true);
    });
  }

  Future<void> deleteSecret(String name, {String scope = kMCPScopeGlobal}) async {
    if (_settings.demoMode) {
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
      await client.deleteMcpSecret(name, scope: scope);
      await refreshAll(silent: true);
    });
  }

  Future<MCPEntryToken?> createEntryToken(MCPEntryTokenUpsertRequest req) async {
    if (_settings.demoMode) {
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
          entryTokens: [
            ...cur.entryTokens,
            MCPEntryToken(
              id: created.id,
              name: created.name,
              tokenSuffix: created.tokenSuffix,
              agent: created.agent,
              clientKind: created.clientKind,
              color: created.color,
              machineId: created.machineId,
              createdAt: created.createdAt,
              updatedAt: created.updatedAt,
            ),
          ],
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
      await refreshAll(silent: true);
    });
    return created;
  }

  Future<MCPEntryToken?> rotateEntryToken(String id) async {
    if (_settings.demoMode) {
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
          nextList.add(MCPEntryToken(
            id: rotated.id,
            name: rotated.name,
            tokenSuffix: rotated.tokenSuffix,
            agent: rotated.agent,
            clientKind: rotated.clientKind,
            color: rotated.color,
            machineId: rotated.machineId,
            isDefault: rotated.isDefault,
            createdAt: rotated.createdAt,
            updatedAt: rotated.updatedAt,
          ));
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
      await refreshAll(silent: true);
    });
    return rotated;
  }

  Future<MCPEntryToken?> revealEntryToken(String id) async {
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
      await client.deleteMcpEntryToken(id);
      await refreshAll(silent: true);
    });
  }

  Future<void> upsertToolOverride(MCPToolOverride override) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      final nextList = [
        for (final o in cur.toolOverrides)
          if (!(o.serviceId == override.serviceId &&
              o.originalToolName == override.originalToolName &&
              o.scopeType == override.scopeType &&
              o.scopeId == override.scopeId))
            o,
        MCPToolOverride(
          serviceId: override.serviceId,
          originalToolName: override.originalToolName,
          scopeType: override.scopeType,
          scopeId: override.scopeId,
          aliasSuffix: override.aliasSuffix,
          description: override.description,
          updatedAt: DateTime.now(),
        ),
      ];
      state = state.copyWith(
        config: cur.copyWith(version: cur.version + 1, toolOverrides: nextList),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy(
      '正在保存工具覆写…',
      () async {
        await client.upsertMcpToolOverride(override);
        await refreshAll(silent: true);
      },
      rethrowError: true,
    );
  }

  Future<void> deleteToolOverride(MCPToolOverride override) async {
    if (_settings.demoMode) {
      final cur = state.config ?? _buildDemoMcpState().config!;
      state = state.copyWith(
        config: cur.copyWith(
          version: cur.version + 1,
          toolOverrides: cur.toolOverrides
              .where(
                (o) => !(o.serviceId == override.serviceId &&
                    o.originalToolName == override.originalToolName &&
                    o.scopeType == override.scopeType &&
                    o.scopeId == override.scopeId),
              )
              .toList(),
        ),
      );
      return;
    }
    final client = _client();
    if (client == null) return;
    await _runBusy(
      '正在重置工具覆写…',
      () async {
        await client.deleteMcpToolOverride(
          serviceId: override.serviceId,
          originalToolName: override.originalToolName,
          scopeType: override.scopeType,
          scopeId: override.scopeId,
        );
        await refreshAll(silent: true);
      },
      rethrowError: true,
    );
  }

  // ---- 远程命令操作 ----

  Future<MCPMachineSummary?> syncMachineConfig(String machineId) async {
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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

  Future<MCPToolTestResult?> testTool({
    required String machineId,
    required String serviceId,
    required String toolName,
    dynamic arguments,
    String projectId = '',
    String clientKind = '',
    bool dryRun = false,
  }) async {
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) return true;
    final client = _client();
    if (client == null) return false;
    return client.mcpClearServiceLogs(machineId, serviceId: serviceId);
  }

  // ---- 客户端扫描、导入、差异预览、一键接入与快照回滚 ----

  Future<MCPClientScanResult?> scanClients(String machineId) async {
    if (_settings.demoMode) {
      final res = _demoScanResult(machineId);
      final nextScans = Map<String, MCPClientScanResult>.from(state.scanResults)
        ..[machineId] = res;
      state = state.copyWith(scanResults: nextScans);
      return res;
    }
    final client = _client();
    if (client == null) return null;
    MCPClientScanResult? result;
    await _runBusy('正在扫描本机 16 类客户端配置…', () async {
      result = await client.mcpScanClients(machineId);
      if (result != null && mounted) {
        final nextScans =
            Map<String, MCPClientScanResult>.from(state.scanResults)
              ..[machineId] = result!;
        state = state.copyWith(scanResults: nextScans);
      }
      await loadMachineDetail(machineId, silent: true);
    });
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
    if (_settings.demoMode) {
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

  Future<MCPClientApplyResult?> applyClient({
    required String machineId,
    required String clientId,
    String targetPath = '',
    String serverKey = '',
    String tokenId = '',
    bool archiveOldMcps = false,
  }) async {
    if (_settings.demoMode) {
      final key = serverKey.trim().isEmpty ? kMCPDefaultServerKey : serverKey.trim();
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
      return MCPClientApplyResult(
        ok: true,
        client: clientId,
        targetPath: snap.targetPath,
        serverKey: key,
        configured: true,
        snapshot: snap,
      );
    }
    final client = _client();
    if (client == null) return null;
    MCPClientApplyResult? result;
    await _runBusy(
      '正在原子写入 ${mcpClientDisplayName(clientId)} 配置并生成快照…',
      () async {
        result = await client.mcpApplyClient(
          machineId,
          client: clientId,
          targetPath: targetPath,
          serverKey: serverKey,
          tokenId: tokenId,
          archiveOldMcps: archiveOldMcps,
        );
        await Future.wait([
          loadMachineDetail(machineId, silent: true),
          listSnapshots(machineId),
        ]);
      },
      rethrowError: true,
    );
    return result;
  }

  Future<MCPClientImportResult?> importCandidates(
    String machineId,
    List<MCPImportSelection> selections,
  ) async {
    if (_settings.demoMode) {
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

        final serviceId = isGlobal ? 'global/$id' : 'local/$id';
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
      final nextOverride = MCPDeviceOverride(
        machineId: currentDetail.override.machineId,
        enabled: currentDetail.override.enabled,
        listenHost: currentDetail.override.listenHost,
        listenPort: currentDetail.override.listenPort,
        serverKey: currentDetail.override.serverKey,
        projectRoots: currentDetail.override.projectRoots,
        upstreamOverrides: currentDetail.override.upstreamOverrides,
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
      await Future.wait([
        refreshAll(silent: true),
        loadMachineDetail(machineId, silent: true),
      ]);
    });
    return res;
  }

  Future<List<MCPClientSnapshot>> listSnapshots(
    String machineId, {
    String clientId = '',
  }) async {
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    if (_settings.demoMode) {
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
    final raw = '$e';
    if (raw.contains('SocketException') || raw.contains('Failed host lookup')) {
      return '无法连接服务端，请检查网络与服务地址';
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
  });

  final MCPAnalyticsResponse analytics;
  final MCPCallsListResponse calls;

  bool get hasCalls => analytics.counts.all > 0 || calls.items.isNotEmpty;
}

final sessionMcpLinkageProvider = FutureProvider.autoDispose
    .family<SessionMcpLinkageData?, SessionMcpLinkageKey>((ref, key) async {
  final settings = ref.watch(settingsProvider);
  if (settings.demoMode) {
    return _demoSessionLinkage(key.sessionId);
  }
  if (!settings.isConfigured || key.sessionId.trim().isEmpty) return null;
  try {
    final client = RestClient(baseUrl: settings.baseUrl, apiKey: settings.apiKey);
    final res = await Future.wait<dynamic>([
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
    ]);
    return SessionMcpLinkageData(
      analytics: res[0] as MCPAnalyticsResponse,
      calls: res[1] as MCPCallsListResponse,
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
  final settings = ref.watch(settingsProvider);
  if (settings.demoMode) {
    return _demoAnalytics(machineId: key.machineId);
  }
  if (!settings.isConfigured) return null;
  try {
    final client = RestClient(baseUrl: settings.baseUrl, apiKey: settings.apiKey);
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
        clientName: 'Cursor',
        clientKind: 'cursor',
        tokenName: 'default',
        tokenSuffix: '···42a9',
        autoMode: true,
        pendingSync: false,
        configVersion: 12,
        toolCount: 10,
        connectedAt: now.subtract(const Duration(minutes: 40)),
        lastActiveAt: now.subtract(const Duration(minutes: 2)),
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
    sessionId: 's1',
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
    sessionId: 's1',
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
    sessionId: 's2',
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
    sessionId: 's1',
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
  final scoped = _demoCalls.where((c) {
    if (f.machineId.isNotEmpty && c.machineId != f.machineId) return false;
    if (f.upstreamId.isNotEmpty && c.upstreamId != f.upstreamId) return false;
    if (f.projectId.isNotEmpty && c.projectId != f.projectId) return false;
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

SessionMcpLinkageData? _demoSessionLinkage(String sessionId) {
  final matched =
      _demoCalls.where((c) => c.sessionId == sessionId || c.agentSessionId == sessionId).toList();
  if (matched.isEmpty) return null;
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
  );
}
