import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../domain/changelog_parser.dart';
import '../../domain/models.dart';
import '../repo/server_info_provider.dart';

Map<String, dynamic> _decodeJsonMapSync(String raw) =>
    jsonDecode(raw) as Map<String, dynamic>;

class RestClient {
  RestClient({
    required this.baseUrl,
    required this.apiKey,
    http.Client? httpClient,
  }) : _client = httpClient ?? _sharedClient;

  /// 全局复用的持久连接客户端，开启 HTTP Keep-Alive，避免每次并发请求重复 TCP/TLS 握手。
  static final http.Client _sharedClient = http.Client();
  static const int _isolateDecodeThresholdBytes = 16 * 1024;
  static const int _maxRecentTerminalCommands = 64;
  static final StreamController<MachineCommand> _commandUpdateCtrl =
      StreamController<MachineCommand>.broadcast();
  static final Map<String, MachineCommand> _recentTerminalCommands =
      <String, MachineCommand>{};

  /// 由 WebSocket 层在收到 `command_updated` 时调用，即时唤醒正在等待命令结果的调用方。
  static void notifyCommandUpdated(MachineCommand cmd) {
    if (cmd.id.isEmpty) return;
    if (cmd.isTerminal) {
      _recentTerminalCommands.remove(cmd.id);
      _recentTerminalCommands[cmd.id] = cmd;
      while (_recentTerminalCommands.length > _maxRecentTerminalCommands) {
        _recentTerminalCommands.remove(_recentTerminalCommands.keys.first);
      }
    }
    if (!_commandUpdateCtrl.isClosed) {
      _commandUpdateCtrl.add(cmd);
    }
  }

  final String baseUrl;
  final String apiKey;
  final http.Client _client;

  /// 暴露复用的 HTTP 长连接客户端供 MCP 等扩展接口共享连接池。
  http.Client get httpClient => _client;

  /// 供扩展接口复用的大报文后台 Isolate JSON 解码入口。
  Future<Map<String, dynamic>> decodeJsonObject(String body) =>
      _decodeJsonObject(body);

  Future<Map<String, dynamic>> _decodeJsonObject(String body) {
    if (kIsWeb || body.length < _isolateDecodeThresholdBytes) {
      return Future<Map<String, dynamic>>.value(_decodeJsonMapSync(body));
    }
    return compute(_decodeJsonMapSync, body);
  }

  /// 规范化用户输入：去空白、去尾 `/`、去掉误填的 `/api` 后缀。
  String get _root {
    var root = baseUrl.trim();
    while (root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    // 用户若填了 https://host/api、/api/v1 或 /api/v2，归一到根域名
    if (root.endsWith('/api/v2')) {
      root = root.substring(0, root.length - '/api/v2'.length);
    } else if (root.endsWith('/api/v1')) {
      root = root.substring(0, root.length - '/api/v1'.length);
    } else if (root.endsWith('/api')) {
      root = root.substring(0, root.length - '/api'.length);
    }
    return root;
  }

  Uri _u(String path) => Uri.parse('$_root$path');

  /// 构造带可选查询参数的完整接口地址（供 MCP 等扩展客户端复用）。
  Uri apiUri(String path, [Map<String, String>? query]) {
    final uri = _u(path);
    if (query == null || query.isEmpty) return uri;
    return uri.replace(queryParameters: query);
  }

  Map<String, String> get _headers => {
        'Authorization': 'Bearer ${apiKey.trim()}',
        'X-Qingya-Key': apiKey.trim(),
        'Accept': 'application/json',
      };

  /// 返回鉴权请求头，可选附带 JSON 内容类型。
  Map<String, String> apiHeaders({bool json = false}) => {
        ..._headers,
        if (json) 'Content-Type': 'application/json',
      };

  Future<List<Machine>> fetchMachines() async {
    final res = await _client
        .get(_u('/api/v2/machines'), headers: _headers)
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final list =
        (body['machines'] as List? ?? const []).cast<Map<String, dynamic>>();
    return list.map(Machine.fromJson).toList();
  }

  Future<List<Session>> fetchSessions(String machineId) async {
    final res = await _client
        .get(
          _u('/api/v2/machines/${Uri.encodeComponent(machineId)}/sessions'),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final list =
        (body['sessions'] as List? ?? const []).cast<Map<String, dynamic>>();
    return list
        .map((e) => Session.fromJson({...e, 'machine_id': machineId}))
        .toList();
  }

  /// 修改设备显示名（服务端锁定，监测端上报不再覆盖）。
  Future<Machine> renameMachine(String machineId, String name) async {
    final res = await _client
        .patch(
          _u('/api/v2/machines/${Uri.encodeComponent(machineId)}'),
          headers: {
            ..._headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({'machine_name': name}),
        )
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final m = body['machine'];
    if (m is Map<String, dynamic>) {
      return Machine.fromJson(m);
    }
    return Machine.fromJson({
      'machine_id': machineId,
      'machine_name': name,
    });
  }

  /// 永久删除设备及其关联的全部服务端数据（会话、历史、用量与额度）。
  Future<void> deleteMachine(String machineId) async {
    final res = await _client
        .delete(
          _u('/api/v2/machines/${Uri.encodeComponent(machineId)}'),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
  }

  Future<UsageSummary> fetchUsageSummary({
    required DateTime from,
    required DateTime to,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    final res = await _client
        .get(
          _usageUri('/api/v2/usage/summary', from, to,
              machineId: machineId, agent: agent, model: model),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
    return UsageSummary.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  Future<UsageTrendsData> fetchUsageTrends({
    required DateTime from,
    required DateTime to,
    String? granularity,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    final uri = _usageUri(
      '/api/v2/usage/trends',
      from,
      to,
      machineId: machineId,
      agent: agent,
      model: model,
      extra: granularity != null && granularity.isNotEmpty
          ? {'granularity': granularity}
          : null,
    );
    final res = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
    return UsageTrendsData.fromJson(await _decodeJsonObject(res.body));
  }

  Future<UsageHeatmapData> fetchUsageHeatmap({
    required DateTime from,
    required DateTime to,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    final res = await _client
        .get(
          _usageUri('/api/v2/usage/heatmap', from, to,
              machineId: machineId, agent: agent, model: model),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
    return UsageHeatmapData.fromJson(await _decodeJsonObject(res.body));
  }

  Future<UsageRhythmData> fetchUsageRhythm({
    required DateTime from,
    required DateTime to,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    final res = await _client
        .get(
          _usageUri('/api/v2/usage/rhythm', from, to,
              machineId: machineId, agent: agent, model: model),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
    return UsageRhythmData.fromJson(await _decodeJsonObject(res.body));
  }

  Future<UsageRankingsData> fetchUsageRankings({
    required DateTime from,
    required DateTime to,
    String dimension = 'model',
    int limit = 20,
    String? machineId,
    String? agent,
    String? model,
  }) async {
    final res = await _client
        .get(
          _usageUri(
            '/api/v2/usage/rankings',
            from,
            to,
            machineId: machineId,
            agent: agent,
            model: model,
            extra: {
              'dimension': dimension,
              'limit': '$limit',
            },
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
    return UsageRankingsData.fromJson(await _decodeJsonObject(res.body));
  }

  Future<UsageBreakdown> fetchUsageBreakdown({
    required DateTime from,
    required DateTime to,
    String groupBy = 'model',
    String? machineId,
    String? agent,
    String? model,
  }) async {
    final res = await _client
        .get(
          _usageUri(
            '/api/v2/usage/breakdown',
            from,
            to,
            machineId: machineId,
            agent: agent,
            model: model,
            groupBy: groupBy,
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 30));
    _ensureOk(res);
    return UsageBreakdown.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// 拉取服务端模型定价与目录元数据（可选按单模型过滤）。
  Future<List<ModelPriceInfo>> fetchUsagePricing({String? model}) async {
    final q = <String, String>{};
    if (model != null && model.trim().isNotEmpty) {
      q['model'] = model.trim();
    }
    final uri = q.isEmpty
        ? _u('/api/v2/usage/pricing')
        : _u('/api/v2/usage/pricing').replace(queryParameters: q);
    final res = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final list = (body['models'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => ModelPriceInfo.fromJson(e.cast<String, dynamic>()))
        .toList();
    return list;
  }

  /// 获取单维度用量洞察详单（模型/渠道/项目/设备/单日/节律/异动）。
  Future<UsageInsightData> fetchUsageInsight({
    required String kind,
    String key = '',
    String? moverDim,
    int? weekday,
    int? hour,
    DateTime? from,
    DateTime? to,
    DateTime? prevFrom,
    DateTime? prevTo,
    String? machineId,
    String? agent,
  }) async {
    final tzOffsetMin = DateTime.now().timeZoneOffset.inMinutes;
    final q = <String, String>{
      'kind': kind,
      'tz_offset_min': '$tzOffsetMin',
    };
    if (key.isNotEmpty) q['key'] = key;
    if (moverDim != null && moverDim.isNotEmpty) q['mover_dim'] = moverDim;
    if (weekday != null) q['weekday'] = '$weekday';
    if (hour != null) q['hour'] = '$hour';
    if (from != null) {
      q['from_ms'] = '${from.toUtc().millisecondsSinceEpoch}';
    }
    if (to != null) {
      q['to_ms'] = '${to.toUtc().millisecondsSinceEpoch}';
    }
    if (prevFrom != null) {
      q['prev_from_ms'] = '${prevFrom.toUtc().millisecondsSinceEpoch}';
    }
    if (prevTo != null) {
      q['prev_to_ms'] = '${prevTo.toUtc().millisecondsSinceEpoch}';
    }
    if (machineId != null && machineId.isNotEmpty) q['machine_id'] = machineId;
    if (agent != null && agent.isNotEmpty) q['agent'] = agent;

    final res = await _client
        .get(
          _u('/api/v2/usage/insight').replace(queryParameters: q),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 25));
    _ensureOk(res);
    return UsageInsightData.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  Uri _usageUri(
    String path,
    DateTime from,
    DateTime to, {
    String? machineId,
    String? agent,
    String? model,
    String? groupBy,
    Map<String, String>? extra,
  }) {
    final tzOffsetMin = DateTime.now().timeZoneOffset.inMinutes;
    final q = <String, String>{
      'from_ms': '${from.toUtc().millisecondsSinceEpoch}',
      'to_ms': '${to.toUtc().millisecondsSinceEpoch}',
      'tz_offset_min': '$tzOffsetMin',
    };
    if (machineId != null && machineId.isNotEmpty) {
      q['machine_id'] = machineId;
    }
    if (agent != null && agent.isNotEmpty) {
      q['agent'] = agent;
    }
    if (model != null && model.isNotEmpty) {
      q['model'] = model;
    }
    if (groupBy != null && groupBy.isNotEmpty) {
      q['group_by'] = groupBy;
    }
    if (extra != null && extra.isNotEmpty) {
      q.addAll(extra);
    }
    return _u(path).replace(queryParameters: q);
  }

  /// 获取状态变更历史（可选按设备/代理/会话过滤）。
  Future<List<HistoryEntry>> fetchHistory({
    int limit = 60,
    String? machineId,
    String? agent,
    String? sessionId,
  }) async {
    final q = <String, String>{'limit': '$limit'};
    if (machineId != null && machineId.isNotEmpty) q['machine_id'] = machineId;
    if (agent != null && agent.isNotEmpty) q['agent'] = agent;
    if (sessionId != null && sessionId.isNotEmpty) q['session_id'] = sessionId;
    final res = await _client
        .get(_u('/api/v2/history').replace(queryParameters: q), headers: _headers)
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final list = ((body['items'] ?? body['history']) as List? ?? const [])
        .cast<Map<String, dynamic>>();
    return list.map(HistoryEntry.fromJson).toList();
  }

  /// 分页检索全量历史会话（支持关键词、设备、代理、时间窗、排序与子代理归并）。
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
  }) async {
    final q = <String, String>{
      'sort': sort,
      'rollup_subagents': rollupSubagents ? 'true' : 'false',
      'limit': '$limit',
      'offset': '$offset',
    };
    if (query != null && query.trim().isNotEmpty) q['q'] = query.trim();
    if (machineId != null && machineId.isNotEmpty) q['machine_id'] = machineId;
    if (agent != null && agent.isNotEmpty) q['agent'] = agent;
    if (from != null) {
      q['from_ms'] = '${from.toUtc().millisecondsSinceEpoch}';
    }
    if (to != null) {
      q['to_ms'] = '${to.toUtc().millisecondsSinceEpoch}';
    }
    final res = await _client
        .get(
          _u('/api/v2/sessions/history').replace(queryParameters: q),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 25));
    _ensureOk(res);
    return SessionHistoryPage.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// 获取单会话用量明细与时间趋势曲线。
  Future<SessionUsageData> fetchSessionUsage({
    required String machineId,
    String? agent,
    required String sessionId,
  }) async {
    final tzOffsetMin = DateTime.now().timeZoneOffset.inMinutes;
    final q = <String, String>{
      'machine_id': machineId,
      'session_id': sessionId,
      'tz_offset_min': '$tzOffsetMin',
    };
    if (agent != null && agent.isNotEmpty) q['agent'] = agent;
    final res = await _client
        .get(
          _u('/api/v2/usage/session').replace(queryParameters: q),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    return SessionUsageData.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// 游标分页拉取多设备、多渠道单次调用记录明细。
  Future<UsageEventsPage> fetchUsageEvents({
    DateTime? from,
    DateTime? to,
    String? machineId,
    String? agent,
    String? model,
    String? sessionId,
    String? query,
    int limit = 50,
    String? cursor,
  }) async {
    final q = <String, String>{
      'limit': '$limit',
    };
    if (from != null) {
      q['from_ms'] = '${from.toUtc().millisecondsSinceEpoch}';
    }
    if (to != null) {
      q['to_ms'] = '${to.toUtc().millisecondsSinceEpoch}';
    }
    if (machineId != null && machineId.isNotEmpty) q['machine_id'] = machineId;
    if (agent != null && agent.isNotEmpty) q['agent'] = agent;
    if (model != null && model.isNotEmpty) q['model'] = model;
    if (sessionId != null && sessionId.isNotEmpty) q['session_id'] = sessionId;
    if (query != null && query.trim().isNotEmpty) q['q'] = query.trim();
    if (cursor != null && cursor.isNotEmpty) q['cursor'] = cursor;
    final res = await _client
        .get(
          _u('/api/v2/usage/events').replace(queryParameters: q),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 25));
    _ensureOk(res);
    return UsageEventsPage.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  Future<String> enqueueCommand({
    required String machineId,
    required String app,
    required String type,
    required Map<String, dynamic> payload,
  }) async {
    final cmd = await enqueueCommandFull(
      machineId: machineId,
      app: app,
      type: type,
      payload: payload,
    );
    return cmd.id;
  }

  /// 下发单条远程命令并返回服务端持久化的命令快照（用于后端托管升级立即展示）。
  Future<MachineCommand> enqueueCommandFull({
    required String machineId,
    required String app,
    required String type,
    required Map<String, dynamic> payload,
  }) async {
    final res = await _client
        .post(
          _u('/api/v2/machines/${Uri.encodeComponent(machineId)}/commands'),
          headers: {
            ..._headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'app': app,
            'type': type,
            'payload': payload,
          }),
        )
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final rawCmd = body['command'];
    if (rawCmd is Map) {
      return MachineCommand.fromJson(rawCmd.cast<String, dynamic>());
    }
    return MachineCommand(
      id: '${body['command_id'] ?? ''}',
      machineId: machineId,
      app: app,
      type: type,
      status: '${body['status'] ?? 'queued'}',
      stage: type == 'self_update' ? UpgradeStage.queued : '',
      targetVersion: '${payload['target_version'] ?? ''}',
    );
  }

  /// 查询服务端持久化的活跃/近期远程命令（前端切走再回可完整恢复升级进度）。
  Future<List<MachineCommand>> fetchCommands({
    String? machineId,
    String? type,
    bool activeOnly = false,
    int recentSec = 900,
    int limit = 50,
  }) async {
    final q = <String, String>{
      if (machineId != null && machineId.trim().isNotEmpty)
        'machine_id': machineId.trim(),
      if (type != null && type.trim().isNotEmpty) 'type': type.trim(),
      if (activeOnly) 'active_only': '1',
      if (!activeOnly && recentSec > 0) 'recent_sec': '$recentSec',
      'limit': '$limit',
    };
    final res = await _client
        .get(
          _u('/api/v2/commands').replace(queryParameters: q),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final body = await _decodeJsonObject(res.body);
    final raw = body['commands'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) MachineCommand.fromJson(item.cast<String, dynamic>()),
    ];
  }

  /// 一次提交多台设备的远程升级目标，由后端统一创建并托管推进。
  Future<BatchUpgradeResult> startBatchUpgrade({
    required List<Map<String, dynamic>> targets,
    String targetVersion = '',
  }) async {
    final res = await _client
        .post(
          _u('/api/v2/upgrades/batch'),
          headers: {
            ..._headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'targets': targets,
            if (targetVersion.trim().isNotEmpty)
              'target_version': targetVersion.trim(),
          }),
        )
        .timeout(const Duration(seconds: 25));
    _ensureOk(res);
    return BatchUpgradeResult.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  Future<MachineCommand> fetchCommand(String commandId) async {
    final res = await _client
        .get(
          _u('/api/v2/commands/${Uri.encodeComponent(commandId)}'),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    return MachineCommand.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// Enqueue and wait for terminal status via WebSocket push with HTTP polling fallback.
  Future<MachineCommand> runCommandAndWait({
    required String machineId,
    required String app,
    required String type,
    required Map<String, dynamic> payload,
    Duration timeout = const Duration(seconds: 90),
    Duration interval = const Duration(milliseconds: 500),
  }) async {
    final completer = Completer<MachineCommand>();
    String? pendingId;
    final earlyBuffered = <String, MachineCommand>{};
    final sub = _commandUpdateCtrl.stream.listen((cmd) {
      if (!cmd.isTerminal) return;
      if (pendingId != null) {
        if (cmd.id == pendingId && !completer.isCompleted) {
          completer.complete(cmd);
        }
      } else {
        earlyBuffered[cmd.id] = cmd;
      }
    });
    try {
      final id = await enqueueCommand(
        machineId: machineId,
        app: app,
        type: type,
        payload: payload,
      );
      if (id.isEmpty) {
        throw RestException(500, '服务端未返回 command_id');
      }
      pendingId = id;
      final early = earlyBuffered[id] ?? _recentTerminalCommands[id];
      if (early != null && early.isTerminal) {
        return early;
      }
      final deadline = DateTime.now().add(timeout);
      // 优先由 WebSocket 实时推送唤醒；首轮短等待后仅在未收到推送时按间隔兜底轮询。
      var nextWait = Duration(
        milliseconds:
            interval.inMilliseconds < 250 ? interval.inMilliseconds : 250,
      );
      while (!completer.isCompleted && DateTime.now().isBefore(deadline)) {
        final remaining = deadline.difference(DateTime.now());
        final wait = nextWait < remaining ? nextWait : remaining;
        nextWait = interval;
        if (wait > Duration.zero) {
          await Future.any<void>([
            completer.future.then((_) {}),
            Future<void>.delayed(wait),
          ]);
        }
        if (completer.isCompleted) break;
        final cmd = await fetchCommand(id);
        if (cmd.isTerminal && !completer.isCompleted) {
          completer.complete(cmd);
          break;
        }
      }
      if (completer.isCompleted) {
        return await completer.future;
      }
      return MachineCommand(
        id: id,
        machineId: machineId,
        app: app,
        type: type,
        status: 'timed_out',
        errorMessage: '等待命令结果超时',
      );
    } finally {
      await sub.cancel();
    }
  }

  /// 生成 10 分钟一次性配对令牌及 Linux / Windows 安装命令。
  Future<PairingTokenInfo> createPairingToken({
    String label = '',
    int ttlSeconds = 600,
  }) async {
    final reqHeaders = {
      ..._headers,
      'Content-Type': 'application/json',
    };
    final payload = jsonEncode({
      if (label.trim().isNotEmpty) 'label': label.trim(),
      'ttl_seconds': ttlSeconds,
    });
    var res = await _client
        .post(
          _u('/api/v2/pairing/tokens'),
          headers: reqHeaders,
          body: payload,
        )
        .timeout(const Duration(seconds: 20));
    if (res.statusCode == 404) {
      res = await _client
          .post(
            _u('/api/v2/pairing-tokens'),
            headers: reqHeaders,
            body: payload,
          )
          .timeout(const Duration(seconds: 20));
    }
    _ensureOk(res);
    return PairingTokenInfo.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// 查询服务端缓存转发的最新监测端版本信息。
  Future<ReleaseInfo> fetchLatestRelease({bool refresh = false}) async {
    final uri = _u('/api/v2/releases/latest').replace(
      queryParameters: refresh ? {'refresh': '1'} : null,
    );
    final res = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 25));
    _ensureOk(res);
    return ReleaseInfo.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// 查询服务端缓存的历史发布版本与更新日志列表。
  Future<List<ReleaseHistoryItem>> fetchReleaseHistory({
    bool refresh = false,
    int limit = 20,
  }) async {
    final qp = <String, String>{
      'limit': '${limit.clamp(1, 30)}',
      if (refresh) 'refresh': '1',
    };
    final uri = _u('/api/v2/releases').replace(queryParameters: qp);
    final res = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    final obj = await _decodeJsonObject(res.body);
    final rawItems = obj['items'];
    if (rawItems is! List) return const [];
    return rawItems
        .whereType<Map>()
        .map((e) => ReleaseHistoryItem.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// 查询当前中心服务端版本、校验摘要与自更新状态。
  Future<ServerInfoData> fetchServerInfo() async {
    final res = await _client
        .get(_u('/api/v2/server/info'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    _ensureOk(res);
    return ServerInfoData.fromJson(await _decodeJsonObject(res.body));
  }

  /// 触发当前中心服务端后台远程升级。
  Future<ServerUpgradeStatusInfo> triggerServerUpgrade({
    String? targetVersion,
  }) async {
    final body = <String, dynamic>{
      if (targetVersion != null && targetVersion.trim().isNotEmpty)
        'target_version': targetVersion.trim(),
    };
    final res = await _client
        .post(
          _u('/api/v2/server/upgrade'),
          headers: _headers,
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 15));
    _ensureOk(res);
    final data = await _decodeJsonObject(res.body);
    final raw = data['upgrade'];
    if (raw is Map<String, dynamic>) {
      return ServerUpgradeStatusInfo.fromJson(raw);
    }
    return const ServerUpgradeStatusInfo();
  }

  /// 查询服务端保存的已登录代理订阅额度快照及设备诊断。
  Future<QuotaListData> fetchQuotas({
    String? machineId,
    String? agent,
  }) async {
    final q = <String, String>{};
    if (machineId != null && machineId.isNotEmpty) q['machine_id'] = machineId;
    if (agent != null && agent.isNotEmpty) q['agent'] = agent;
    final uri = _u('/api/v2/quotas').replace(
      queryParameters: q.isEmpty ? null : q,
    );
    final res = await _client
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 20));
    _ensureOk(res);
    return QuotaListData.fromJson(
      await _decodeJsonObject(res.body),
    );
  }

  /// 查询某个订阅账号各限额桶当前周期内对应的本地监测 token 用量与估算费用。
  Future<Map<String, QuotaWindowBucketUsage>> fetchQuotaWindowUsage({
    required String agent,
    required String accountKey,
    required List<String> machineIds,
    required List<QuotaBucket> buckets,
  }) async {
    if (buckets.isEmpty) return const {};
    final uri = _u('/api/v2/quotas/window-usage');
    final body = jsonEncode({
      'agent': agent,
      'account_key': accountKey,
      'machine_ids': machineIds,
      'buckets': [
        for (final b in buckets)
          {
            'id': b.id,
            if (b.group.isNotEmpty) 'group': b.group,
            if (b.label.isNotEmpty) 'label': b.label,
            'window': b.window,
            if (b.windowMinutes > 0) 'window_minutes': b.windowMinutes,
            if (b.resetsAt != null)
              'resets_at_ms': b.resetsAt!.toUtc().millisecondsSinceEpoch,
            if (b.idle) 'idle': true,
          },
      ],
    });
    final res = await _client
        .post(uri, headers: apiHeaders(json: true), body: body)
        .timeout(const Duration(seconds: 15));
    _ensureOk(res);
    final doc = await _decodeJsonObject(res.body);
    final rawList = doc['buckets'];
    if (rawList is! List) return const {};
    final out = <String, QuotaWindowBucketUsage>{};
    for (final item in rawList) {
      if (item is Map<String, dynamic>) {
        final parsed = QuotaWindowBucketUsage.fromJson(item);
        if (parsed.bucketId.isNotEmpty) {
          out[parsed.bucketId] = parsed;
        }
      }
    }
    return out;
  }

  /// 远程触发指定设备立即刷新订阅额度。
  Future<MachineCommand> refreshMachineQuota(
    String machineId, {
    String? agent,
  }) {
    return runMonitorCommand(
      machineId: machineId,
      type: 'refresh_quota',
      payload: {
        if (agent != null && agent.trim().isNotEmpty)
          'quota_agent': agent.trim(),
      },
      timeout: const Duration(seconds: 45),
    );
  }

  /// 下发监测端自身远程运维命令（self_update / get_usage_config / update_usage_config / rescan_usage / refresh_quota / fs_list_dirs）。
  Future<MachineCommand> runMonitorCommand({
    required String machineId,
    required String type,
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 90),
  }) {
    return runCommandAndWait(
      machineId: machineId,
      app: 'monitor',
      type: type,
      payload: payload,
      timeout: timeout,
    );
  }

  /// 远程只读列举目标机器指定目录下的子文件夹（供新建项目与编辑目录映射使用）。
  Future<Map<String, dynamic>> listRemoteDirectories({
    required String machineId,
    String path = '',
    bool showHidden = false,
  }) async {
    final cmd = await runMonitorCommand(
      machineId: machineId,
      type: 'fs_list_dirs',
      payload: {
        if (path.trim().isNotEmpty) 'fs_path': path.trim(),
        if (showHidden) 'fs_show_hidden': true,
      },
      timeout: const Duration(seconds: 25),
    );
    if (cmd.status != 'succeeded') {
      throw RestException(
        500,
        cmd.errorMessage.isNotEmpty
            ? cmd.errorMessage
            : '远程读取目录失败（${cmd.status}）',
        message: cmd.errorMessage.isNotEmpty
            ? cmd.errorMessage
            : '远程读取目录失败（${cmd.status}）',
      );
    }
    final raw = cmd.resultJson.trim();
    if (raw.isEmpty) {
      throw RestException(500, '远程未返回目录信息', message: '远程未返回目录信息');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw RestException(500, '远程目录数据格式无效', message: '远程目录数据格式无效');
    }
    return decoded.cast<String, dynamic>();
  }

  void ensureOk(http.Response res) => _ensureOk(res);

  void _ensureOk(http.Response res) {
    if (res.statusCode >= 200 && res.statusCode < 300) return;
    var code = '';
    var message = '';
    try {
      final decoded = jsonDecode(res.body);
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is Map) {
          code = '${err['code'] ?? ''}'.trim();
          message = '${err['message'] ?? ''}'.trim();
        } else if (err is String && err.trim().isNotEmpty) {
          message = err.trim();
        }
        if (message.isEmpty && decoded['message'] is String) {
          message = '${decoded['message']}'.trim();
        }
        if (code.isEmpty && decoded['code'] is String) {
          code = '${decoded['code']}'.trim();
        }
      }
    } catch (_) {}
    if (res.statusCode == 401 && message.isEmpty) {
      message = '密钥无效或未填写（401）。请确认与服务端 QINGYA_KEY 一致';
    }
    throw RestException(
      res.statusCode,
      res.body,
      code: code,
      message: message,
    );
  }
}

class RestException implements Exception {
  RestException(
    this.statusCode,
    this.body, {
    this.code = '',
    this.message = '',
  });
  final int statusCode;
  final String body;
  final String code;
  final String message;

  bool get isUnauthorized => statusCode == 401 || code == 'unauthorized';
  bool get isNotFound => statusCode == 404 || code == 'not_found';
  bool get isHighRiskBlocked =>
      statusCode == 422 || code == 'high_risk_blocked';
  bool get isUpgradeInProgress =>
      statusCode == 409 && code == 'upgrade_in_progress';

  @override
  String toString() {
    if (message.isNotEmpty) return message;
    return body.isNotEmpty ? body : 'HTTP $statusCode';
  }
}
