import 'dart:convert';

import '../../domain/mcp_models.dart';
import 'rest_client.dart';

/// 封装全部 `/api/v2/mcp/*` 控制面、观测面接口与 20 条 `mcp_*` 远程监测端命令。
extension McpRestApi on RestClient {
  // ---- 2.1 配置控制面 ----

  Future<MCPConfigSnapshot> fetchMcpConfig() async {
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/config'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPConfigSnapshot.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> updateMcpSettings(
    MCPGatewaySettings settings,
  ) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/mcp/settings'),
          headers: apiHeaders(json: true),
          body: jsonEncode(settings.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<List<MCPUpstreamTemplate>> fetchMcpUpstreams() async {
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/upstreams'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = (body['items'] as List? ?? const []);
    return [
      for (final item in list)
        if (item is Map)
          MCPUpstreamTemplate.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<MCPMutationResponse> upsertMcpUpstream(
    MCPUpstreamTemplate upstream,
  ) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/mcp/upstreams/${Uri.encodeComponent(upstream.id)}'),
          headers: apiHeaders(json: true),
          body: jsonEncode(upstream.copyWith(scope: kMCPScopeGlobal).toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> deleteMcpUpstream(String id) async {
    final res = await httpClient
        .delete(
          apiUri('/api/v2/mcp/upstreams/${Uri.encodeComponent(id)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  /// 原子批量更新多个全局/本机上游服务对单个代理的可见性规则。
  Future<MCPAgentVisibilityBatchResponse> batchUpdateMcpAgentVisibility({
    required String clientId,
    required List<MCPAgentVisibilityBatchItem> items,
  }) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/mcp/agents/visibility/batch'),
          headers: apiHeaders(json: true),
          body: jsonEncode({
            'client_id': clientId,
            'items': [for (final item in items) item.toJson()],
          }),
        )
        .timeout(const Duration(seconds: 25));
    ensureOk(res);
    return MCPAgentVisibilityBatchResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<List<MCPProject>> fetchMcpProjects() async {
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/projects'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = (body['items'] as List? ?? const []);
    return [
      for (final item in list)
        if (item is Map) MCPProject.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<MCPMutationResponse> upsertMcpProject(MCPProject project) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/mcp/projects/${Uri.encodeComponent(project.id)}'),
          headers: apiHeaders(json: true),
          body: jsonEncode(project.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> deleteMcpProject(String id) async {
    final res = await httpClient
        .delete(
          apiUri('/api/v2/mcp/projects/${Uri.encodeComponent(id)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> upsertMcpProjectUpstream(
    String projectId,
    MCPUpstreamTemplate upstream,
  ) async {
    final res = await httpClient
        .put(
          apiUri(
            '/api/v2/mcp/projects/${Uri.encodeComponent(projectId)}/upstreams/${Uri.encodeComponent(upstream.id)}',
          ),
          headers: apiHeaders(json: true),
          body: jsonEncode(upstream.copyWith(scope: projectId).toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> deleteMcpProjectUpstream(
    String projectId,
    String upstreamId,
  ) async {
    final res = await httpClient
        .delete(
          apiUri(
            '/api/v2/mcp/projects/${Uri.encodeComponent(projectId)}/upstreams/${Uri.encodeComponent(upstreamId)}',
          ),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMachinesOverviewResponse> fetchMcpMachines() async {
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/machines'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMachinesOverviewResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMachineDetailResponse> fetchMcpMachineDetail(
    String machineId,
  ) async {
    final res = await httpClient
        .get(
          apiUri('/api/v2/mcp/machines/${Uri.encodeComponent(machineId)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMachineDetailResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPDeviceOverride> fetchMcpDeviceOverride(String machineId) async {
    final res = await httpClient
        .get(
          apiUri(
            '/api/v2/mcp/machines/${Uri.encodeComponent(machineId)}/override',
          ),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPDeviceOverride.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> upsertMcpDeviceOverride(
    MCPDeviceOverride override,
  ) async {
    final res = await httpClient
        .put(
          apiUri(
            '/api/v2/mcp/machines/${Uri.encodeComponent(override.machineId)}/override',
          ),
          headers: apiHeaders(json: true),
          body: jsonEncode(override.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<List<MCPSecretMeta>> fetchMcpSecrets({String? scope}) async {
    final q = <String, String>{
      if (scope != null && scope.trim().isNotEmpty) 'scope': scope.trim(),
    };
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/secrets', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = (body['items'] as List? ?? const []);
    return [
      for (final item in list)
        if (item is Map) MCPSecretMeta.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<MCPMutationResponse> upsertMcpSecret(
    String name,
    MCPSecretUpsertRequest req,
  ) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/mcp/secrets/${Uri.encodeComponent(name)}'),
          headers: apiHeaders(json: true),
          body: jsonEncode(req.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> deleteMcpSecret(
    String name, {
    String scope = kMCPScopeGlobal,
  }) async {
    final res = await httpClient
        .delete(
          apiUri(
            '/api/v2/mcp/secrets/${Uri.encodeComponent(name)}',
            {'scope': scope},
          ),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<List<MCPEntryToken>> fetchMcpEntryTokens() async {
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/tokens'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = (body['items'] as List? ?? const []);
    return [
      for (final item in list)
        if (item is Map) MCPEntryToken.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<MCPMutationResponse> createMcpEntryToken(
    MCPEntryTokenUpsertRequest req,
  ) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/mcp/tokens'),
          headers: apiHeaders(json: true),
          body: jsonEncode(req.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> updateMcpEntryToken(
    String id,
    MCPEntryTokenUpsertRequest req,
  ) async {
    final res = await httpClient
        .patch(
          apiUri('/api/v2/mcp/tokens/${Uri.encodeComponent(id)}'),
          headers: apiHeaders(json: true),
          body: jsonEncode(req.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> rotateMcpEntryToken(String id) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/mcp/tokens/${Uri.encodeComponent(id)}/rotate'),
          headers: apiHeaders(json: true),
          body: '{}',
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> revealMcpEntryToken(String id) async {
    final res = await httpClient
        .get(
          apiUri('/api/v2/mcp/tokens/${Uri.encodeComponent(id)}/reveal'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> deleteMcpEntryToken(String id) async {
    final res = await httpClient
        .delete(
          apiUri('/api/v2/mcp/tokens/${Uri.encodeComponent(id)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<List<MCPToolOverride>> fetchMcpToolOverrides({
    String? serviceId,
  }) async {
    final q = <String, String>{
      if (serviceId != null && serviceId.trim().isNotEmpty)
        'service_id': serviceId.trim(),
    };
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/tool-overrides', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = (body['items'] as List? ?? const []);
    return [
      for (final item in list)
        if (item is Map) MCPToolOverride.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<MCPMutationResponse> upsertMcpToolOverride(
    MCPToolOverride override,
  ) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/mcp/tool-overrides'),
          headers: apiHeaders(json: true),
          body: jsonEncode(override.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<MCPMutationResponse> deleteMcpToolOverride({
    required String serviceId,
    required String originalToolName,
    required String scopeType,
    String scopeId = '',
  }) async {
    final res = await httpClient
        .delete(
          apiUri('/api/v2/mcp/tool-overrides', {
            'service_id': serviceId,
            'original_tool_name': originalToolName,
            'scope_type': scopeType,
            if (scopeId.isNotEmpty) 'scope_id': scopeId,
          }),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return MCPMutationResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  // ---- 2.3 可观测性与会话/用量联动 ----

  Future<MCPCallsListResponse> fetchMcpCalls({
    String? machineId,
    String? sessionId,
    String? agentSessionId,
    String? client,
    String? projectId,
    String? upstreamId,
    String? tool,
    String? status,
    String? keyword,
    DateTime? from,
    DateTime? to,
    int limit = 50,
    int offset = 0,
  }) async {
    final q = <String, String>{
      'limit': '$limit',
      if (offset > 0) 'offset': '$offset',
      if (machineId != null && machineId.isNotEmpty) 'machine_id': machineId,
      if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
      if (agentSessionId != null && agentSessionId.isNotEmpty)
        'agent_session_id': agentSessionId,
      if (client != null && client.isNotEmpty) 'client': client,
      if (projectId != null && projectId.isNotEmpty) 'project_id': projectId,
      if (upstreamId != null && upstreamId.isNotEmpty)
        'upstream_id': upstreamId,
      if (tool != null && tool.isNotEmpty) 'tool': tool,
      if (status != null && status.isNotEmpty) 'status': status,
      if (keyword != null && keyword.trim().isNotEmpty) 'q': keyword.trim(),
      if (from != null) 'from_ms': '${from.toUtc().millisecondsSinceEpoch}',
      if (to != null) 'to_ms': '${to.toUtc().millisecondsSinceEpoch}',
    };
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/calls', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 25));
    ensureOk(res);
    return MCPCallsListResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<int> deleteMcpCalls({String? machineId, DateTime? before}) async {
    final q = <String, String>{
      if (machineId != null && machineId.isNotEmpty) 'machine_id': machineId,
      if (before != null)
        'before_ms': '${before.toUtc().millisecondsSinceEpoch}',
    };
    final res = await httpClient
        .delete(apiUri('/api/v2/mcp/calls', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 25));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final d = body['deleted'];
    return d is num ? d.toInt() : 0;
  }

  Future<MCPAnalyticsResponse> fetchMcpAnalytics({
    DateTime? from,
    DateTime? to,
    String? machineId,
    String? sessionId,
    String? agentSessionId,
    String? client,
    String? projectId,
    String? upstreamId,
    String groupBy = 'tool',
    int limit = 50,
  }) async {
    final tzMin = DateTime.now().timeZoneOffset.inMinutes;
    final q = <String, String>{
      'group_by': groupBy,
      'tz_offset_min': '$tzMin',
      'limit': '$limit',
      if (from != null) 'from_ms': '${from.toUtc().millisecondsSinceEpoch}',
      if (to != null) 'to_ms': '${to.toUtc().millisecondsSinceEpoch}',
      if (machineId != null && machineId.isNotEmpty) 'machine_id': machineId,
      if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
      if (agentSessionId != null && agentSessionId.isNotEmpty)
        'agent_session_id': agentSessionId,
      if (client != null && client.isNotEmpty) 'client': client,
      if (projectId != null && projectId.isNotEmpty) 'project_id': projectId,
      if (upstreamId != null && upstreamId.isNotEmpty)
        'upstream_id': upstreamId,
    };
    final res = await httpClient
        .get(apiUri('/api/v2/mcp/analytics', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 25));
    ensureOk(res);
    return MCPAnalyticsResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  // ---- 4. 20 条远程监测端 MCP 命令执行封装 ----

  Future<Map<String, dynamic>> _runMcpCommandJson({
    required String machineId,
    required String type,
    MCPCommandPayload payload = const MCPCommandPayload(),
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final cmd = await runMonitorCommand(
      machineId: machineId,
      type: type,
      payload: payload.toCommandPayload(),
      timeout: timeout,
    );
    if (!cmd.isSuccess) {
      final msg =
          cmd.errorMessage.trim().isNotEmpty ? cmd.errorMessage : cmd.status;
      throw RestException(502, '远程命令 $type 执行失败：$msg');
    }
    return cmd.resultMap ?? const <String, dynamic>{};
  }

  Future<MCPMachineSummary> mcpSyncConfig(
    String machineId, {
    int targetVersion = 0,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_sync_config',
      payload: MCPCommandPayload(targetVersion: targetVersion),
    );
    return MCPMachineSummary.fromJson(map);
  }

  Future<Map<String, dynamic>> mcpGetStatus(String machineId) {
    return _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_get_status',
    );
  }

  Future<MCPClientScanResult> mcpScanClients(
    String machineId, {
    bool includeCandidates = true,
    bool force = false,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_scan_clients',
      payload: MCPCommandPayload(
        includeCandidates: includeCandidates,
        force: force,
      ),
      timeout: const Duration(seconds: 60),
    );
    return MCPClientScanResult.fromJson(map);
  }

  Future<MCPClientPreviewResult> mcpPreviewClient(
    String machineId, {
    required String client,
    String targetPath = '',
    String serverKey = '',
    String tokenId = '',
    bool archiveOldMcps = false,
    List<String> archiveKeys = const [],
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_preview_client',
      payload: MCPCommandPayload(
        client: client,
        targetPath: targetPath,
        serverKey: serverKey,
        tokenId: tokenId,
        archiveOldMcps: archiveOldMcps,
        archiveKeys: archiveKeys,
      ),
    );
    return MCPClientPreviewResult.fromJson(map);
  }

  Future<MCPClientApplyResult> mcpApplyClient(
    String machineId, {
    required String client,
    String targetPath = '',
    String serverKey = '',
    String tokenId = '',
    bool archiveOldMcps = false,
    List<String> archiveKeys = const [],
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_apply_client',
      payload: MCPCommandPayload(
        client: client,
        targetPath: targetPath,
        serverKey: serverKey,
        tokenId: tokenId,
        archiveOldMcps: archiveOldMcps,
        archiveKeys: archiveKeys,
      ),
    );
    return MCPClientApplyResult.fromJson(map);
  }

  Future<MCPClientApplyResult> mcpUnapplyClient(
    String machineId, {
    required String client,
    String targetPath = '',
    String serverKey = '',
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_unapply_client',
      payload: MCPCommandPayload(
        client: client,
        targetPath: targetPath,
        serverKey: serverKey,
      ),
    );
    return MCPClientApplyResult.fromJson(map);
  }

  Future<MCPClientSnapshotsResult> mcpListSnapshots(
    String machineId, {
    String client = '',
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_list_snapshots',
      payload: MCPCommandPayload(client: client),
    );
    return MCPClientSnapshotsResult.fromJson(map);
  }

  Future<MCPClientSnapshotContent> mcpGetSnapshot(
    String machineId, {
    required String snapshotId,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_get_snapshot',
      payload: MCPCommandPayload(snapshotId: snapshotId),
    );
    return MCPClientSnapshotContent.fromJson(map);
  }

  Future<MCPClientRestoreResult> mcpRestoreSnapshot(
    String machineId, {
    required String snapshotId,
    String expectedSha256 = '',
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_restore_snapshot',
      payload: MCPCommandPayload(
        snapshotId: snapshotId,
        expectedSha256: expectedSha256,
      ),
    );
    return MCPClientRestoreResult.fromJson(map);
  }

  Future<MCPClientDeleteSnapshotsResult> mcpDeleteSnapshots(
    String machineId, {
    String snapshotId = '',
    String client = '',
    int keepLatest = 0,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_delete_snapshots',
      payload: MCPCommandPayload(
        snapshotId: snapshotId,
        client: client,
        keepLatest: keepLatest,
      ),
    );
    return MCPClientDeleteSnapshotsResult.fromJson(map);
  }

  Future<MCPClientImportResult> mcpImportClients(
    String machineId, {
    required List<MCPImportSelection> imports,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_import_clients',
      payload: MCPCommandPayload(imports: imports),
      timeout: const Duration(seconds: 60),
    );
    return MCPClientImportResult.fromJson(map);
  }

  Future<MCPUpstreamTestResult> mcpTestUpstream(
    String machineId, {
    required String serviceId,
    int timeoutSec = 25,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_test_upstream',
      payload: MCPCommandPayload(serviceId: serviceId, timeoutSec: timeoutSec),
      timeout: Duration(seconds: timeoutSec + 15),
    );
    return MCPUpstreamTestResult.fromJson(map);
  }

  Future<MCPToolTestResult> mcpTestTool(
    String machineId, {
    required String serviceId,
    required String toolName,
    dynamic arguments,
    String projectId = '',
    String clientKind = '',
    bool dryRun = false,
    int timeoutSec = 30,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_test_tool',
      payload: MCPCommandPayload(
        serviceId: serviceId,
        toolName: toolName,
        arguments: arguments,
        projectId: projectId,
        clientKind: clientKind,
        dryRun: dryRun,
        timeoutSec: timeoutSec,
      ),
      timeout: Duration(seconds: timeoutSec + 15),
    );
    return MCPToolTestResult.fromJson(map);
  }

  Future<MCPToolTestResult> mcpReplayCall(
    String machineId, {
    required String callId,
    dynamic arguments,
    int timeoutSec = 30,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_replay_call',
      payload: MCPCommandPayload(
        callId: callId,
        arguments: arguments,
        timeoutSec: timeoutSec,
      ),
      timeout: Duration(seconds: timeoutSec + 15),
    );
    return MCPToolTestResult.fromJson(map);
  }

  Future<MCPCallDetail> mcpGetCallDetail(
    String machineId, {
    required String callId,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_get_call_detail',
      payload: MCPCommandPayload(callId: callId),
    );
    return MCPCallDetail.fromJson(map);
  }

  Future<MCPServiceLogsResult> mcpGetServiceLogs(
    String machineId, {
    required String serviceId,
    int logLines = 200,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_get_service_logs',
      payload: MCPCommandPayload(serviceId: serviceId, logLines: logLines),
    );
    return MCPServiceLogsResult.fromJson(map);
  }

  Future<bool> mcpClearServiceLogs(
    String machineId, {
    required String serviceId,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_clear_service_logs',
      payload: MCPCommandPayload(serviceId: serviceId),
    );
    return map['ok'] == true;
  }

  Future<MCPLifecycleActionResult> mcpWakeService(
    String machineId, {
    required String serviceId,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_wake_service',
      payload: MCPCommandPayload(serviceId: serviceId),
      timeout: const Duration(seconds: 60),
    );
    return MCPLifecycleActionResult.fromJson(map);
  }

  Future<MCPLifecycleActionResult> mcpSleepService(
    String machineId, {
    required String serviceId,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_sleep_service',
      payload: MCPCommandPayload(serviceId: serviceId),
    );
    return MCPLifecycleActionResult.fromJson(map);
  }

  Future<MCPLifecycleActionResult> mcpSleepAllServices(
    String machineId, {
    bool includeAlwaysOn = false,
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_sleep_all_services',
      payload: MCPCommandPayload(includeAlwaysOn: includeAlwaysOn),
    );
    return MCPLifecycleActionResult.fromJson(map);
  }

  Future<MCPFlushPrefixCacheResult> mcpFlushPrefixCache(
    String machineId, {
    List<String> sessionIds = const [],
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_flush_prefix_cache',
      payload: MCPCommandPayload(sessionIds: sessionIds),
    );
    return MCPFlushPrefixCacheResult.fromJson(map);
  }

  Future<MCPDetectedProxyInfo> mcpDetectProxy(String machineId) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_detect_proxy',
      timeout: const Duration(seconds: 20),
    );
    return MCPDetectedProxyInfo.fromJson(map);
  }

  Future<MCPProxyTestResult> mcpTestProxy(
    String machineId, {
    MCPProxyConfig? proxy,
    String testUrl = '',
  }) async {
    final map = await _runMcpCommandJson(
      machineId: machineId,
      type: 'mcp_test_proxy',
      payload: MCPCommandPayload(proxy: proxy, testUrl: testUrl),
      timeout: const Duration(seconds: 25),
    );
    return MCPProxyTestResult.fromJson(map);
  }
}
