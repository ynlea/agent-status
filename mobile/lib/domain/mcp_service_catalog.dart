import '../data/repo/mcp_repository.dart';
import 'mcp_models.dart';
import 'models.dart';

/// 判断运行态或模板是否属于默认全局作用域（非项目专属）。
bool isMcpDefaultScope(String scope) {
  final s = scope.trim().toLowerCase();
  return s.isEmpty || s == kMCPScopeGlobal;
}

/// 某台设备在指定默认服务（`global/<id>`）上的生效切片。
class McpServiceDeviceSlice {
  const McpServiceDeviceSlice({
    required this.machine,
    this.localTemplate,
    this.fieldOverride,
    this.runtime,
    required this.effectiveEnabled,
  });

  final MCPMachineOverviewItem machine;
  final MCPUpstreamTemplate? localTemplate;
  final MCPUpstreamOverride? fieldOverride;
  final MCPUpstreamRuntime? runtime;
  final bool effectiveEnabled;

  /// 该设备是否以本机专属配置完整覆盖了全局服务。
  bool get hasLocalVersion => localTemplate != null;

  /// 该设备是否对全局服务设置了单机字段覆写。
  bool get hasFieldOverride => fieldOverride != null;

  /// 该设备是否偏离全局默认配置（本机版或字段覆写）。
  bool get hasAnyOverride => hasLocalVersion || hasFieldOverride;

  bool get isRunning =>
      effectiveEnabled &&
      (runtime?.status == kMCPLifecycleRunning ||
          runtime?.health == kMCPUpstreamHealthRunning);

  bool get isSleeping =>
      effectiveEnabled && runtime?.status == kMCPLifecycleSleeping;

  bool get isFailed =>
      effectiveEnabled &&
      (runtime?.status == kMCPLifecycleFailed ||
          runtime?.health == kMCPUpstreamHealthOffline);
}

/// 工具服务页单行聚合模型：始终按 service_id 合并为一条，不包含项目专属服务。
class McpAggregatedServiceItem {
  const McpAggregatedServiceItem({
    required this.serviceId,
    required this.upstreamId,
    required this.displayName,
    required this.transport,
    required this.hasGlobalTemplate,
    this.globalTemplate,
    this.singleDeviceLocalTemplate,
    this.singleDeviceFieldOverride,
    this.singleDeviceRuntime,
    this.singleDeviceMachine,
    required this.devices,
    required this.isSingleDeviceView,
  });

  final String serviceId;
  final String upstreamId;
  final String displayName;
  final String transport;

  /// 是否存在跨设备的全局共享模板。
  final bool hasGlobalTemplate;
  final MCPUpstreamTemplate? globalTemplate;

  /// 单设备视图（或仅归属单台设备的专属服务）下直接生效的本地模板、字段覆写、运行态与设备。
  final MCPUpstreamTemplate? singleDeviceLocalTemplate;
  final MCPUpstreamOverride? singleDeviceFieldOverride;
  final MCPUpstreamRuntime? singleDeviceRuntime;
  final MCPMachineOverviewItem? singleDeviceMachine;

  /// 涉及该服务的所有设备切片（全局服务含全部设备；纯设备专属仅含拥有该服务的设备）。
  final List<McpServiceDeviceSlice> devices;

  /// 当前是否处于「单台设备」筛选视图。
  final bool isSingleDeviceView;

  /// 是否为纯设备专属服务（不存在全局模板）。
  bool get isLocalOnly => !hasGlobalTemplate;

  /// 全局服务中被任意设备以本机版或字段覆写覆盖的设备切片列表。
  List<McpServiceDeviceSlice> get overriddenDevices => [
        for (final d in devices)
          if (d.hasAnyOverride) d,
      ];

  int get overrideCount => overriddenDevices.length;

  /// 单设备视图下，当前设备是否覆盖了全局服务。
  bool get overridesGlobalOnCurrentDevice =>
      isSingleDeviceView &&
      hasGlobalTemplate &&
      (singleDeviceLocalTemplate != null || singleDeviceFieldOverride != null);

  /// 直接绑定的目标设备（单设备视图、单机舰队或仅归属 1 台设备的专属服务）。
  MCPMachineOverviewItem? get directTargetMachine {
    if (singleDeviceMachine != null) return singleDeviceMachine;
    if (devices.length == 1) return devices.first.machine;
    return null;
  }

  /// 直接绑定的运行态（单设备视图、单机舰队或单归属专属服务）。
  MCPUpstreamRuntime? get directRuntime {
    if (singleDeviceRuntime != null) return singleDeviceRuntime;
    if (devices.length == 1) return devices.first.runtime;
    return null;
  }

  /// 行内开关是否可操作。
  bool get canToggle {
    if (isSingleDeviceView) {
      return singleDeviceLocalTemplate != null || globalTemplate != null;
    }
    if (globalTemplate != null) return true;
    // 全部设备视图下，若某设备专属服务仅归属 1 台设备，可直接开关它。
    return devices.length == 1 && devices.first.localTemplate != null;
  }

  /// 当前行呈现的启用状态。
  bool get effectiveEnabled {
    if (isSingleDeviceView) {
      if (singleDeviceLocalTemplate != null) {
        return singleDeviceLocalTemplate!.enabled;
      }
      if (singleDeviceFieldOverride?.enabled != null) {
        return singleDeviceFieldOverride!.enabled!;
      }
      return globalTemplate?.enabled ?? singleDeviceRuntime?.enabled ?? true;
    }
    if (globalTemplate != null) return globalTemplate!.enabled;
    if (devices.isNotEmpty) {
      return devices.any((d) => d.effectiveEnabled);
    }
    return singleDeviceRuntime?.enabled ?? true;
  }

  int get runningDeviceCount => devices.where((d) => d.isRunning).length;
  int get sleepingDeviceCount => devices.where((d) => d.isSleeping).length;
  int get failedDeviceCount => devices.where((d) => d.isFailed).length;
  int get activeDeviceCount => devices.length;

  bool get isRunning {
    if (isSingleDeviceView || devices.length <= 1) {
      final rt = directRuntime;
      return effectiveEnabled &&
          (rt?.status == kMCPLifecycleRunning ||
              rt?.health == kMCPUpstreamHealthRunning);
    }
    return runningDeviceCount > 0;
  }

  bool get isSleeping {
    if (isSingleDeviceView || devices.length <= 1) {
      final rt = directRuntime;
      return effectiveEnabled && rt?.status == kMCPLifecycleSleeping;
    }
    return runningDeviceCount == 0 && sleepingDeviceCount > 0;
  }

  bool get isFailed {
    if (isSingleDeviceView || devices.length <= 1) {
      final rt = directRuntime;
      return effectiveEnabled &&
          (rt?.status == kMCPLifecycleFailed ||
              rt?.health == kMCPUpstreamHealthOffline);
    }
    return runningDeviceCount == 0 && failedDeviceCount > 0;
  }

  /// 暴露工具数：取各设备中的最大值（同一全局服务在多机部署不重复叠加）。
  int get exposedTools {
    if (isSingleDeviceView) {
      return singleDeviceRuntime?.exposedTools ?? 0;
    }
    var best = singleDeviceRuntime?.exposedTools ?? 0;
    for (final d in devices) {
      final n = d.runtime?.exposedTools ?? 0;
      if (n > best) best = n;
    }
    return best;
  }

  /// 进程内存占用：单设备取本机值，全部设备取各机之和。
  int get memoryBytes {
    if (isSingleDeviceView) {
      return singleDeviceRuntime?.memoryBytes ?? 0;
    }
    if (devices.isEmpty) return singleDeviceRuntime?.memoryBytes ?? 0;
    var total = 0;
    for (final d in devices) {
      total += d.runtime?.memoryBytes ?? 0;
    }
    return total;
  }

  /// 首个可见错误信息（用于副标题提示）。
  String get firstError {
    final directErr = directRuntime?.lastError.trim() ?? '';
    if (directErr.isNotEmpty) return directErr;
    for (final d in devices) {
      final err = d.runtime?.lastError.trim() ?? '';
      if (err.isNotEmpty) return err;
    }
    return '';
  }

  /// 搜索索引文本（名称、ID、命令、地址、所属设备名）。
  String get searchHaystack {
    final buf = StringBuffer()
      ..write(displayName)
      ..write(' ')
      ..write(upstreamId)
      ..write(' ')
      ..write(serviceId)
      ..write(' ')
      ..write(globalTemplate?.command ?? '')
      ..write(' ')
      ..write(globalTemplate?.url ?? '')
      ..write(' ')
      ..write(singleDeviceLocalTemplate?.command ?? '')
      ..write(' ')
      ..write(singleDeviceLocalTemplate?.url ?? '');
    for (final d in devices) {
      buf
        ..write(' ')
        ..write(d.machine.machineName)
        ..write(' ')
        ..write(d.localTemplate?.command ?? '')
        ..write(' ')
        ..write(d.localTemplate?.url ?? '');
    }
    return buf.toString().toLowerCase();
  }
}

/// 获取指定设备最新的单机覆写配置（优先使用最新拉取的详情，其次回退配置快照）。
MCPDeviceOverride? resolveMachineOverride(
  McpGatewayState state,
  String machineId,
) {
  final detail = state.detailFor(machineId);
  if (detail != null) return detail.override;
  return state.config?.overrideFor(machineId);
}

/// 收集所有已知设备（概览列表 + 配置覆写/详情中出现但尚未在概览中的设备）。
/// 若传入 [allowedMachineIds]（来自监控中心设备页权威列表），自动剔除已删除设备的残留项。
/// 若传入 [statusMachines]（主状态权威设备列表），自动覆写最新在线态、设备名与平台，防止网关缓存滞后。
List<MCPMachineOverviewItem> collectKnownMcpMachines(
  McpGatewayState state, {
  Set<String>? allowedMachineIds,
  List<Machine>? statusMachines,
}) {
  final byId = <String, MCPMachineOverviewItem>{};
  final order = <String>[];
  final statusById = <String, Machine>{
    for (final m in statusMachines ?? const <Machine>[])
      if (m.machineId.trim().isNotEmpty) m.machineId.trim(): m,
  };
  bool isAllowed(String mid) =>
      allowedMachineIds == null || allowedMachineIds.contains(mid);
  MCPMachineOverviewItem overlayStatus(MCPMachineOverviewItem item) {
    final sm = statusById[item.machineId];
    if (sm == null) return item;
    final nextName = sm.machineName.trim().isNotEmpty
        ? sm.machineName.trim()
        : item.machineName;
    final nextPlatform =
        sm.platform.trim().isNotEmpty ? sm.platform.trim() : item.platform;
    if (item.online == sm.online &&
        item.machineName == nextName &&
        item.platform == nextPlatform) {
      return item;
    }
    return item.copyWith(
      machineName: nextName,
      platform: nextPlatform,
      online: sm.online,
    );
  }

  void put(MCPMachineOverviewItem item) {
    if (!isAllowed(item.machineId)) return;
    if (!byId.containsKey(item.machineId)) {
      order.add(item.machineId);
    }
    byId[item.machineId] = overlayStatus(item);
  }

  for (final m in state.machines) {
    if (m.machineId.trim().isEmpty) continue;
    put(m);
  }
  for (final ov in state.config?.deviceOverrides ?? const <MCPDeviceOverride>[]) {
    final mid = ov.machineId.trim();
    if (mid.isEmpty || byId.containsKey(mid) || !isAllowed(mid)) continue;
    final detail = state.detailFor(mid);
    put(
      MCPMachineOverviewItem(
        machineId: mid,
        machineName: detail?.machineName.isNotEmpty == true
            ? detail!.machineName
            : mid,
        platform: detail?.platform ?? '',
        online: detail?.online ?? false,
        summary: detail?.summary ?? const MCPMachineSummary(),
      ),
    );
  }
  for (final entry in state.machineDetails.entries) {
    final mid = entry.key.trim();
    if (mid.isEmpty || byId.containsKey(mid) || !isAllowed(mid)) continue;
    final d = entry.value;
    put(
      MCPMachineOverviewItem(
        machineId: mid,
        machineName: d.machineName.isNotEmpty ? d.machineName : mid,
        platform: d.platform,
        online: d.online,
        summary: d.summary,
      ),
    );
  }
  if (statusMachines != null && state.overview != null) {
    for (final sm in statusMachines) {
      final mid = sm.machineId.trim();
      if (mid.isEmpty || byId.containsKey(mid) || !isAllowed(mid)) continue;
      put(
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
  }
  return [for (final id in order) byId[id]!];
}

/// 查找某台设备在默认全局作用域下对应 serviceId 的运行态（绝不误匹配项目级服务）。
MCPUpstreamRuntime? findDefaultScopeRuntime(
  MCPMachineDetailResponse? detail,
  String serviceId,
  String upstreamId,
) {
  if (detail == null) return null;
  for (final r in detail.upstreams) {
    if (!isMcpDefaultScope(r.scope)) continue;
    if (r.serviceId == serviceId) return r;
  }
  for (final r in detail.upstreams) {
    if (!isMcpDefaultScope(r.scope)) continue;
    if (r.upstreamId == upstreamId) return r;
  }
  return null;
}

/// 构建工具服务页的规范列表：
/// - 严格排除项目专属服务（scope != global）
/// - filterMachineId 为空时多设备聚合，按 serviceId 合并成一行（全局为主，标注覆盖设备数）
/// - filterMachineId 非空时展示该设备生效的默认服务池（本机覆盖全局时合并成一行）
List<McpAggregatedServiceItem> buildMcpAggregatedServices(
  McpGatewayState state, {
  String? filterMachineId,
  Set<String>? allowedMachineIds,
  List<Machine>? statusMachines,
}) {
  final targetMid = (filterMachineId ?? '').trim();
  final isSingleDevice = targetMid.isNotEmpty;
  final knownMachines = collectKnownMcpMachines(
    state,
    allowedMachineIds: allowedMachineIds,
    statusMachines: statusMachines,
  );

  final globalUpstreams = [
    for (final g in state.config?.upstreams ?? const <MCPUpstreamTemplate>[])
      if (isMcpDefaultScope(g.scope)) g,
  ];
  final globalBySid = <String, MCPUpstreamTemplate>{
    for (final g in globalUpstreams) g.serviceId: g,
  };

  if (isSingleDevice) {
    final machine = knownMachines.cast<MCPMachineOverviewItem?>().firstWhere(
          (m) => m?.machineId == targetMid,
          orElse: () => null,
        );
    final detail = state.detailFor(targetMid);
    final override = resolveMachineOverride(state, targetMid);
    final localList = [
      for (final l in override?.localUpstreams ?? const <MCPUpstreamTemplate>[])
        if (isMcpDefaultScope(l.scope)) l,
    ];
    final localBySid = <String, MCPUpstreamTemplate>{
      for (final l in localList) l.serviceId: l,
    };
    final fieldOverrides =
        override?.upstreamOverrides ?? const <String, MCPUpstreamOverride>{};

    final orderedIds = <String>[];
    final seen = <String>{};
    void addId(String sid) {
      if (seen.add(sid)) orderedIds.add(sid);
    }

    for (final g in globalUpstreams) {
      addId(g.serviceId);
    }
    for (final l in localList) {
      addId(l.serviceId);
    }
    final defaultRuntimes = [
      for (final r in detail?.upstreams ?? const <MCPUpstreamRuntime>[])
        if (isMcpDefaultScope(r.scope)) r,
    ];
    final runtimeBySid = <String, MCPUpstreamRuntime>{
      for (final r in defaultRuntimes) r.serviceId: r,
    };
    for (final r in defaultRuntimes) {
      addId(r.serviceId);
    }

    final out = <McpAggregatedServiceItem>[];
    for (final sid in orderedIds) {
      final g = globalBySid[sid];
      final l = localBySid[sid];
      final upId = l?.id ?? g?.id ?? runtimeBySid[sid]?.upstreamId ?? sid;
      final rt = findDefaultScopeRuntime(detail, sid, upId);
      final fieldOv = fieldOverrides[sid] ?? fieldOverrides[upId];
      final effectiveEnabled =
          l?.enabled ?? fieldOv?.enabled ?? g?.enabled ?? rt?.enabled ?? true;
      final displayName = l != null
          ? l.displayTitle
          : (g != null ? g.displayTitle : (rt?.displayTitle ?? upId));
      final transport = l?.transport ?? g?.transport ?? rt?.transport ?? '';

      final slice = machine == null
          ? null
          : McpServiceDeviceSlice(
              machine: machine,
              localTemplate: l,
              fieldOverride: fieldOv,
              runtime: rt,
              effectiveEnabled: effectiveEnabled,
            );

      out.add(
        McpAggregatedServiceItem(
          serviceId: sid,
          upstreamId: upId,
          displayName: displayName,
          transport: transport,
          hasGlobalTemplate: g != null,
          globalTemplate: g,
          singleDeviceLocalTemplate: l,
          singleDeviceFieldOverride: fieldOv,
          singleDeviceRuntime: rt,
          singleDeviceMachine: machine,
          devices: slice == null ? const [] : [slice],
          isSingleDeviceView: true,
        ),
      );
    }
    return out;
  }

  // ---- 全部设备聚合视图 ----
  final orderedIds = <String>[];
  final seen = <String>{};
  void addId(String sid) {
    if (seen.add(sid)) orderedIds.add(sid);
  }

  // 1. 先按顺序放入全部全局共享服务
  for (final g in globalUpstreams) {
    addId(g.serviceId);
  }

  // 2. 收集各台设备的本地专属服务与单机覆写
  final localByMachineAndSid = <String, Map<String, MCPUpstreamTemplate>>{};
  final fieldOvByMachine = <String, Map<String, MCPUpstreamOverride>>{};
  final fallbackRuntimeBySid = <String, (MCPMachineOverviewItem, MCPUpstreamRuntime)>{};

  for (final m in knownMachines) {
    final ov = resolveMachineOverride(state, m.machineId);
    final locals = <String, MCPUpstreamTemplate>{};
    for (final l in ov?.localUpstreams ?? const <MCPUpstreamTemplate>[]) {
      if (!isMcpDefaultScope(l.scope)) continue;
      locals[l.serviceId] = l;
      addId(l.serviceId);
    }
    localByMachineAndSid[m.machineId] = locals;
    fieldOvByMachine[m.machineId] =
        ov?.upstreamOverrides ?? const <String, MCPUpstreamOverride>{};

    final detail = state.detailFor(m.machineId);
    for (final r in detail?.upstreams ?? const <MCPUpstreamRuntime>[]) {
      if (!isMcpDefaultScope(r.scope)) continue;
      addId(r.serviceId);
      fallbackRuntimeBySid.putIfAbsent(r.serviceId, () => (m, r));
    }
  }

  final out = <McpAggregatedServiceItem>[];
  for (final sid in orderedIds) {
    final g = globalBySid[sid];
    final devices = <McpServiceDeviceSlice>[];
    MCPUpstreamTemplate? firstLocal;

    for (final m in knownMachines) {
      final l = localByMachineAndSid[m.machineId]?[sid];
      if (l != null && firstLocal == null) firstLocal = l;
      final upId = g?.id ?? l?.id ?? fallbackRuntimeBySid[sid]?.$2.upstreamId ?? sid;
      final ovMap = fieldOvByMachine[m.machineId] ?? const {};
      final fieldOv = ovMap[sid] ?? ovMap[upId];
      final rt = findDefaultScopeRuntime(state.detailFor(m.machineId), sid, upId);

      if (g != null) {
        // 全局服务：在所有已知设备上都有对应切片
        final effEnabled =
            l?.enabled ?? fieldOv?.enabled ?? g.enabled;
        devices.add(
          McpServiceDeviceSlice(
            machine: m,
            localTemplate: l,
            fieldOverride: fieldOv,
            runtime: rt,
            effectiveEnabled: effEnabled,
          ),
        );
      } else if (l != null || rt != null) {
        // 纯设备专属服务：仅收录实际拥有它的设备
        final effEnabled = l?.enabled ?? rt?.enabled ?? true;
        devices.add(
          McpServiceDeviceSlice(
            machine: m,
            localTemplate: l,
            fieldOverride: fieldOv,
            runtime: rt,
            effectiveEnabled: effEnabled,
          ),
        );
      }
    }

    final fallback = fallbackRuntimeBySid[sid];
    final upId = g?.id ?? firstLocal?.id ?? fallback?.$2.upstreamId ?? sid;
    final displayName = g != null
        ? g.displayTitle
        : (firstLocal != null
            ? firstLocal.displayTitle
            : (fallback?.$2.displayTitle ?? upId));
    final transport =
        g?.transport ?? firstLocal?.transport ?? fallback?.$2.transport ?? '';

    final singleSlice = devices.length == 1 ? devices.first : null;
    out.add(
      McpAggregatedServiceItem(
        serviceId: sid,
        upstreamId: upId,
        displayName: displayName,
        transport: transport,
        hasGlobalTemplate: g != null,
        globalTemplate: g,
        singleDeviceLocalTemplate: singleSlice?.localTemplate,
        singleDeviceFieldOverride: singleSlice?.fieldOverride,
        singleDeviceRuntime: singleSlice?.runtime ?? fallback?.$2,
        singleDeviceMachine: singleSlice?.machine ?? fallback?.$1,
        devices: devices,
        isSingleDeviceView: false,
      ),
    );
  }
  return out;
}
