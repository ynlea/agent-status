import 'dart:convert';
import 'dart:typed_data';

import '../models/skill_models.dart';
import 'rest_client.dart';

/// 封装全部 `/api/v2/skills/*` 控制面、归档中转、市场搜索接口与 9 条 `skill_*` 远程监测端命令。
extension SkillRestApi on RestClient {
  // ---- 1. 配置、设置、记录、分配与私有源 ----

  Future<SkillConfigSnapshot> fetchSkillConfig() async {
    final res = await httpClient
        .get(apiUri('/api/v2/skills/config'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillConfigSnapshot.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillSettings> fetchSkillSettings() async {
    final res = await httpClient
        .get(apiUri('/api/v2/skills/settings'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillSettings.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMutationResponse> updateSkillSettings(
    SkillSettings settings,
  ) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/skills/settings'),
          headers: apiHeaders(json: true),
          body: jsonEncode(settings.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<List<SkillRecord>> fetchSkillRecords({
    String? scope,
    String? machineId,
    String? projectId,
    String? query,
  }) async {
    final q = <String, String>{
      if (scope != null && scope.trim().isNotEmpty) 'scope': scope.trim(),
      if (machineId != null && machineId.trim().isNotEmpty)
        'machine_id': machineId.trim(),
      if (projectId != null && projectId.trim().isNotEmpty)
        'project_id': projectId.trim(),
      if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
    };
    final res = await httpClient
        .get(apiUri('/api/v2/skills', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = body['items'] as List? ?? const [];
    return [
      for (final item in list)
        if (item is Map) SkillRecord.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<SkillMutationResponse> createSkillRecord(SkillRecord record) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/skills'),
          headers: apiHeaders(json: true),
          body: jsonEncode(record.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMutationResponse> updateSkillRecord(SkillRecord record) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/skills/${Uri.encodeComponent(record.id)}'),
          headers: apiHeaders(json: true),
          body: jsonEncode(record.toJson()),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMutationResponse> deleteSkillRecord(String id) async {
    final res = await httpClient
        .delete(
          apiUri('/api/v2/skills/${Uri.encodeComponent(id)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<List<SkillAssignment>> fetchSkillAssignments({
    String? skillId,
    String? machineId,
    String? clientId,
  }) async {
    final q = <String, String>{
      if (skillId != null && skillId.trim().isNotEmpty)
        'skill_id': skillId.trim(),
      if (machineId != null && machineId.trim().isNotEmpty)
        'machine_id': machineId.trim(),
      if (clientId != null && clientId.trim().isNotEmpty)
        'client_id': clientId.trim(),
    };
    final res = await httpClient
        .get(apiUri('/api/v2/skills/assignments', q), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = body['items'] as List? ?? const [];
    return [
      for (final item in list)
        if (item is Map)
          SkillAssignment.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<SkillMutationResponse> upsertSkillAssignment(
    SkillAssignment assignment, {
    bool clearMachineOverrides = false,
  }) async {
    final res = await httpClient
        .put(
          apiUri('/api/v2/skills/assignments'),
          headers: apiHeaders(json: true),
          body: jsonEncode(
            assignment.toJson(clearMachineOverrides: clearMachineOverrides),
          ),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMutationResponse> batchUpsertSkillAssignments(
    List<SkillAssignment> items, {
    bool clearMachineOverrides = false,
  }) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/skills/assignments/batch'),
          headers: apiHeaders(json: true),
          body: jsonEncode({
            'items': [
              for (final a in items)
                a.toJson(clearMachineOverrides: clearMachineOverrides),
            ],
            if (clearMachineOverrides) 'clear_machine_overrides': true,
          }),
        )
        .timeout(const Duration(seconds: 25));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  /// 删除单条技能分配记录（优先按 ID 删除，否则按键字段删除；目标不存在时视为幂等成功）。
  Future<SkillMutationResponse> deleteSkillAssignment(
    SkillAssignment assignment,
  ) async {
    final aid = assignment.id.trim();
    final Uri uri;
    if (aid.isNotEmpty) {
      uri = apiUri('/api/v2/skills/assignments/${Uri.encodeComponent(aid)}');
    } else {
      final sc = normalizeSkillAssignmentScope(assignment.scope);
      final q = <String, String>{
        'skill_id': assignment.skillId.trim(),
        if (assignment.machineId.trim().isNotEmpty)
          'machine_id': assignment.machineId.trim(),
        'client_id': assignment.clientId.trim().toLowerCase(),
        if (assignment.targetKey.trim().isNotEmpty)
          'target_key': assignment.targetKey.trim(),
        'scope': sc,
        if (sc == kSkillScopeProject && assignment.projectId.trim().isNotEmpty)
          'project_id': assignment.projectId.trim(),
      };
      uri = apiUri('/api/v2/skills/assignments', q);
    }
    final res = await httpClient
        .delete(uri, headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    if (res.statusCode == 404) {
      return const SkillMutationResponse(ok: true);
    }
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<List<SkillSource>> fetchSkillSources() async {
    final res = await httpClient
        .get(apiUri('/api/v2/skills/sources'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    final body = await decodeJsonObject(res.body);
    final list = body['items'] as List? ?? const [];
    return [
      for (final item in list)
        if (item is Map) SkillSource.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<SkillMutationResponse> upsertSkillSource(
    SkillSource source, {
    String? writeOnlyToken,
  }) async {
    final isCreate = source.id.trim().isEmpty;
    final uri = isCreate
        ? apiUri('/api/v2/skills/sources')
        : apiUri('/api/v2/skills/sources/${Uri.encodeComponent(source.id)}');
    final body = jsonEncode(source.toJson(writeOnlyToken: writeOnlyToken));
    final res = await (isCreate
            ? httpClient.post(uri, headers: apiHeaders(json: true), body: body)
            : httpClient.put(uri, headers: apiHeaders(json: true), body: body))
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMutationResponse> deleteSkillSource(String id) async {
    final res = await httpClient
        .delete(
          apiUri('/api/v2/skills/sources/${Uri.encodeComponent(id)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  // ---- 2. 内容寻址归档、设备同步状态、发现、拉取预览、安装与更新检测 ----

  Future<SkillBundleUploadResponse> uploadSkillBundle(
    Uint8List bytes, {
    String? sha256,
    String contentType = 'application/octet-stream',
  }) async {
    final trimmedSha = (sha256 ?? '').trim();
    final path = trimmedSha.isNotEmpty
        ? '/api/v2/skills/bundles/${Uri.encodeComponent(trimmedSha)}'
        : '/api/v2/skills/bundles';
    final res = await httpClient
        .post(
          apiUri(path),
          headers: {
            ...apiHeaders(),
            'Content-Type': contentType,
          },
          body: bytes,
        )
        .timeout(const Duration(seconds: 60));
    ensureOk(res);
    return SkillBundleUploadResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMachinesOverviewResponse> fetchSkillMachines() async {
    final res = await httpClient
        .get(apiUri('/api/v2/skills/machines'), headers: apiHeaders())
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMachinesOverviewResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<SkillMachineStatus> fetchSkillMachineStatus(String machineId) async {
    final res = await httpClient
        .get(
          apiUri('/api/v2/skills/machines/${Uri.encodeComponent(machineId)}'),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMachineStatus.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillMutationResponse> triggerSkillSync({
    String machineId = '',
    String reason = '',
  }) async {
    final trimmed = machineId.trim();
    if (trimmed.isNotEmpty) {
      final res = await httpClient
          .post(
            apiUri('/api/v2/skills/machines/${Uri.encodeComponent(trimmed)}/sync'),
            headers: apiHeaders(json: true),
            body: jsonEncode({
              if (reason.isNotEmpty) 'reason': reason,
            }),
          )
          .timeout(const Duration(seconds: 20));
      ensureOk(res);
      return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
    }
    final res = await httpClient
        .post(
          apiUri('/api/v2/skills/sync/trigger'),
          headers: apiHeaders(json: true),
          body: jsonEncode({
            if (reason.isNotEmpty) 'reason': reason,
          }),
        )
        .timeout(const Duration(seconds: 20));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillSearchResponse> discoverSkills({
    required String query,
    String source = 'all',
    int limit = 20,
  }) async {
    final res = await httpClient
        .get(
          apiUri('/api/v2/skills/discover', {
            'q': query.trim(),
            if (source.trim().isNotEmpty) 'source': source.trim(),
            'limit': '$limit',
          }),
          headers: apiHeaders(),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 403) {
      return SkillSearchResponse(
        query: query.trim(),
        enabled: false,
        warnings: const ['在线公开技能市场已在设置中关闭'],
      );
    }
    ensureOk(res);
    return SkillSearchResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillFetchPreviewResponse> fetchSkillPreview(
    SkillFetchRequest req,
  ) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/skills/fetch'),
          headers: apiHeaders(json: true),
          body: jsonEncode(req.toJson()),
        )
        .timeout(const Duration(seconds: 90));
    ensureOk(res);
    return SkillFetchPreviewResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  Future<SkillMutationResponse> installSkill(SkillInstallRequest req) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/skills/install'),
          headers: apiHeaders(json: true),
          body: jsonEncode(req.toJson()),
        )
        .timeout(const Duration(seconds: 30));
    ensureOk(res);
    return SkillMutationResponse.fromJson(await decodeJsonObject(res.body));
  }

  Future<SkillCheckUpdatesResponse> checkSkillUpdates({
    List<String> skillIds = const [],
  }) async {
    final res = await httpClient
        .post(
          apiUri('/api/v2/skills/check-updates'),
          headers: apiHeaders(json: true),
          body: jsonEncode({
            if (skillIds.isNotEmpty) 'skill_ids': skillIds,
          }),
        )
        .timeout(const Duration(seconds: 60));
    ensureOk(res);
    return SkillCheckUpdatesResponse.fromJson(
      await decodeJsonObject(res.body),
    );
  }

  // ---- 3. 全部 9 条 `skill_*` 远程监测端命令 ----

  Future<Map<String, dynamic>> _runSkillCommandJson({
    required String machineId,
    required String type,
    SkillCommandPayload payload = const SkillCommandPayload(),
    Duration timeout = const Duration(seconds: 60),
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

  Future<SkillScanResult> skillScan(
    String machineId, {
    String projectId = '',
    bool includeProjectSkills = true,
    bool includeWsl = true,
    bool includeOrca = true,
    bool includeUnmanaged = false,
    bool skipCandidates = false,
    bool force = false,
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdScan,
      payload: SkillCommandPayload(
        projectId: projectId.trim(),
        includeProjectSkills: includeProjectSkills,
        includeWsl: includeWsl,
        includeOrca: includeOrca,
        includeUnmanaged: includeUnmanaged,
        skipCandidates: skipCandidates,
        force: force,
      ),
      timeout: const Duration(seconds: 60),
    );
    return SkillScanResult.fromJson(map);
  }

  Future<SkillImportCommitResult> skillImportCommit(
    String machineId, {
    required List<SkillImportSelection> imports,
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdImportCommit,
      payload: SkillCommandPayload(imports: imports),
      timeout: const Duration(seconds: 90),
    );
    return SkillImportCommitResult.fromJson(map);
  }

  Future<SkillPreviewApplyResult> skillPreviewApply(
    String machineId, {
    bool apply = false,
    int targetVersion = 0,
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdPreviewApply,
      payload: SkillCommandPayload(
        apply: apply,
        targetVersion: targetVersion,
      ),
      timeout: const Duration(seconds: 60),
    );
    return SkillPreviewApplyResult.fromJson(map);
  }

  Future<SkillFetchSourceResult> skillFetchSource(
    String machineId, {
    required String sourceInput,
    String sourceId = '',
    String ref = '',
    String subpath = '',
    bool uploadBundle = true,
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdFetchSource,
      payload: SkillCommandPayload(
        sourceInput: sourceInput,
        sourceId: sourceId,
        ref: ref,
        subpath: subpath,
        uploadBundle: uploadBundle,
      ),
      timeout: const Duration(seconds: 120),
    );
    return SkillFetchSourceResult.fromJson(map);
  }

  Future<SkillReadFileResult> skillReadFile(
    String machineId, {
    String skillId = '',
    String skillSlug = '',
    required String relativePath,
    int maxBytes = kSkillReadFileMaxBytes,
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdReadFile,
      payload: SkillCommandPayload(
        skillId: skillId,
        skillSlug: skillSlug,
        relativePath: relativePath,
        maxBytes: maxBytes,
      ),
      timeout: const Duration(seconds: 30),
    );
    return SkillReadFileResult.fromJson(map);
  }

  Future<SkillResolveConflictResult> skillResolveConflict(
    String machineId, {
    required String conflictId,
    required String conflictAction,
    String skillId = '',
    String skillSlug = '',
    String clientId = '',
    String targetKey = '',
    String targetPath = '',
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdResolveConflict,
      payload: SkillCommandPayload(
        conflictId: conflictId,
        conflictAction: conflictAction,
        skillId: skillId,
        skillSlug: skillSlug,
        clientId: clientId,
        targetKey: targetKey,
        targetPath: targetPath,
      ),
      timeout: const Duration(seconds: 60),
    );
    return SkillResolveConflictResult.fromJson(map);
  }

  Future<SkillCheckUpdatesResponse> skillCheckUpdatesCommand(
    String machineId, {
    List<String> skillIds = const [],
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdCheckUpdates,
      payload: SkillCommandPayload(skillIds: skillIds),
      timeout: const Duration(seconds: 90),
    );
    return SkillCheckUpdatesResponse.fromJson(map);
  }

  Future<SkillListSnapshotsResult> skillListSnapshots(
    String machineId, {
    String skillSlug = '',
    String clientId = '',
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdListSnapshots,
      payload: SkillCommandPayload(
        skillSlug: skillSlug,
        clientId: clientId,
      ),
      timeout: const Duration(seconds: 30),
    );
    return SkillListSnapshotsResult.fromJson(map);
  }

  Future<SkillRestoreSnapshotResult> skillRestoreSnapshot(
    String machineId, {
    required String snapshotId,
    String expectedTreeSha256 = '',
  }) async {
    final map = await _runSkillCommandJson(
      machineId: machineId,
      type: kSkillCmdRestoreSnapshot,
      payload: SkillCommandPayload(
        snapshotId: snapshotId,
        expectedTreeSha256: expectedTreeSha256,
      ),
      timeout: const Duration(seconds: 60),
    );
    return SkillRestoreSnapshotResult.fromJson(map);
  }
}
