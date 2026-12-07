import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// `dsh-pet` 外部工作状态枚举（与上游 OpenAPI 3.1 契约一致）。
enum DshPetWorkState {
  thinking,
  working,
  result,
  waiting,
  success,
  error;

  String get wireValue => name;
}

/// 指向本机 `dsh-pet` 服务的连接凭据。
class DshPetConnection {
  const DshPetConnection({
    required this.baseUrl,
    this.token = '',
    this.pid,
    this.version = '',
    this.managed = true,
  });

  /// 服务根地址，如 `http://127.0.0.1:43210`（不含 `/dsh-pet-7340` 后缀）。
  final String baseUrl;

  /// 独立模式写接口所需的 `x-dsh-pet-token` 能力令牌；DSH 宿主模式下可为空。
  final String token;
  final int? pid;
  final String version;
  final bool managed;

  String get normalizedBaseUrl => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
}

/// `GET /health` 响应摘要。
class DshPetHealth {
  const DshPetHealth({
    required this.ok,
    this.version = '',
    this.pid,
    this.port,
    this.petIds = const [],
  });

  final bool ok;
  final String version;
  final int? pid;
  final int? port;
  final List<String> petIds;
}

/// `GET /dsh-pet-7340/menu/events` 长轮询结果。
class DshPetMenuPollResult {
  const DshPetMenuPollResult({
    required this.ok,
    this.clicked = const [],
    this.needsReregister = false,
  });

  final bool ok;
  final List<({String label, String petId})> clicked;
  final bool needsReregister;
}

/// `dsh-pet` 本机 HTTP 协议客户端（纯 Dart，跨平台可单测）。
class DshPetClient {
  DshPetClient({
    required this.connection,
    http.Client? client,
    this.timeout = const Duration(seconds: 4),
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null;

  static const String routePrefix = '/dsh-pet-7340';
  static const int maxWorkTaskCodePoints = 40;

  final DshPetConnection connection;
  final http.Client _client;
  final bool _ownsClient;
  final Duration timeout;

  /// 按 Unicode 码点安全截断工作状态短文案（上游限制 ≤ 40 码点）。
  static String truncateTask(
    String raw, {
    int maxCodePoints = maxWorkTaskCodePoints,
  }) {
    final normalized =
        raw.replaceAll(RegExp(r'[\r\n\t]+'), ' ').replaceAll(RegExp(r' +'), ' ').trim();
    if (normalized.isEmpty) return '';
    final runes = normalized.runes.toList(growable: false);
    if (runes.length <= maxCodePoints) return normalized;
    if (maxCodePoints <= 1) {
      return String.fromCharCodes(runes.take(maxCodePoints));
    }
    return '${String.fromCharCodes(runes.take(maxCodePoints - 1))}…';
  }

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse(connection.normalizedBaseUrl);
    final mergedPath = '${base.path.replaceAll(RegExp(r'/+$'), '')}$path';
    return base.replace(
      path: mergedPath,
      queryParameters: query == null || query.isEmpty ? null : query,
    );
  }

  Map<String, String> _headers({bool jsonBody = false}) {
    final headers = <String, String>{
      'Accept': 'application/json',
    };
    if (jsonBody) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
    final tok = connection.token.trim();
    if (tok.isNotEmpty) {
      headers['x-dsh-pet-token'] = tok;
    }
    return headers;
  }

  /// 探活并读取宠物列表（支持独立版 `/health` 与 DSH 宿主 `/dsh-pet-7340/state`）。
  Future<DshPetHealth?> health() async {
    try {
      final resp = await _client
          .get(_uri('/health'), headers: _headers())
          .timeout(timeout);
      if (resp.statusCode == 200) {
        final parsed = jsonDecode(utf8.decode(resp.bodyBytes));
        if (parsed is Map) {
          final pets = <String>[];
          final rawPets = parsed['pets'];
          if (rawPets is List) {
            for (final item in rawPets) {
              if (item is Map) {
                final id = '${item['id'] ?? ''}'.trim();
                if (id.isNotEmpty) pets.add(id);
              }
            }
          }
          final plugin = parsed['plugin'];
          final version = '${parsed['version'] ?? (plugin is Map ? plugin['version'] : '') ?? ''}'.trim();
          return DshPetHealth(
            ok: true,
            version: version,
            pid: parsed['pid'] is num ? (parsed['pid'] as num).toInt() : null,
            port: parsed['port'] is num ? (parsed['port'] as num).toInt() : null,
            petIds: pets,
          );
        }
        return const DshPetHealth(ok: true);
      }
    } catch (_) {}

    // DSH 宿主模式没有根 `/health`，退回探测 `/dsh-pet-7340/state`。
    try {
      final resp = await _client
          .get(_uri('$routePrefix/state'), headers: _headers())
          .timeout(timeout);
      if (resp.statusCode == 200) {
        return const DshPetHealth(ok: true);
      }
    } catch (_) {}
    return null;
  }

  /// 写入外部工作状态（动画 + 40 字内短气泡，无需加锁）。
  Future<bool> setWorkStatus({
    required DshPetWorkState state,
    String? task,
  }) async {
    final body = <String, dynamic>{
      'state': state.wireValue,
    };
    if (task != null) {
      final clean = truncateTask(task);
      body['task'] = clean.isEmpty ? null : clean;
    }
    return _postOk('$routePrefix/work-status', body: body);
  }

  /// 清空外部工作状态槽，让桌宠恢复日常空闲与漫游。
  Future<bool> clearWorkStatus() async {
    return _deleteOk('$routePrefix/work-status');
  }

  /// 向指定宠物投喂完整播报气泡（不抢占独占锁，用户可随时拖拽交互）。
  Future<bool> broadcast({
    required String petId,
    required String text,
    int durationMs = 10000,
    bool anim = true,
  }) async {
    final trimmedText = text.trim();
    if (trimmedText.isEmpty) return false;
    final cleanPet = petId.trim().isEmpty ? 'main' : petId.trim();
    return _postOk(
      '$routePrefix/broadcast',
      query: {'pet': cleanPet},
      body: <String, dynamic>{
        'text': trimmedText,
        'duration': durationMs < 0 ? 0 : durationMs,
        'anim': anim,
      },
    );
  }

  /// 清空指定宠物的当前气泡。
  Future<bool> clearBubble({required String petId}) async {
    final cleanPet = petId.trim().isEmpty ? 'main' : petId.trim();
    return _postOk('$routePrefix/bubble/clear', query: {'pet': cleanPet});
  }

  /// 在桌宠右键「更多」下注册菜单项（同一 owner 整体覆盖）。
  Future<bool> registerMenuItems({
    required String owner,
    required List<String> labels,
  }) async {
    final cleanOwner = owner.trim();
    final cleanLabels =
        labels.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (cleanOwner.isEmpty || cleanLabels.isEmpty) return false;
    return _postOk(
      '$routePrefix/menu/item',
      body: <String, dynamic>{
        'owner': cleanOwner,
        'labels': cleanLabels,
      },
    );
  }

  /// 清除已注册的右键菜单项。
  Future<bool> deleteMenuItems({required String owner}) async {
    final cleanOwner = owner.trim();
    if (cleanOwner.isEmpty) return false;
    return _deleteOk('$routePrefix/menu/item', query: {'owner': cleanOwner});
  }

  /// 长轮询右键菜单点击事件（返回即消费；若宿主重启则标记 needsReregister）。
  Future<DshPetMenuPollResult> pollMenuEvents({
    required String owner,
    int waitMs = 10000,
  }) async {
    final cleanOwner = owner.trim();
    if (cleanOwner.isEmpty) {
      return const DshPetMenuPollResult(ok: false);
    }
    final clampedWait = waitMs.clamp(0, 10000);
    try {
      final resp = await _client
          .get(
            _uri('$routePrefix/menu/events', {
              'owner': cleanOwner,
              'wait': '$clampedWait',
            }),
            headers: _headers(),
          )
          .timeout(Duration(milliseconds: clampedWait + 4000));
      if (resp.statusCode != 200) {
        return const DshPetMenuPollResult(ok: false);
      }
      final parsed = jsonDecode(utf8.decode(resp.bodyBytes));
      if (parsed is! Map) {
        return const DshPetMenuPollResult(ok: false);
      }
      final ok = parsed['ok'] == true;
      if (!ok) {
        final reason = '${parsed['reason'] ?? ''}'.trim();
        return DshPetMenuPollResult(
          ok: false,
          needsReregister: reason == 'unknown-owner',
        );
      }
      final events = parsed['events'];
      final clicked = <({String label, String petId})>[];
      if (events is Map) {
        events.forEach((key, value) {
          if (value is String && value.trim().isNotEmpty) {
            clicked.add((label: '$key', petId: value.trim()));
          }
        });
      }
      return DshPetMenuPollResult(ok: true, clicked: clicked);
    } catch (_) {
      return const DshPetMenuPollResult(ok: false);
    }
  }

  /// 请求独立模式桌宠优雅停机。
  Future<bool> shutdown() async {
    return _postOk('/shutdown');
  }

  Future<bool> _postOk(
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) async {
    try {
      final resp = await _client
          .post(
            _uri(path, query),
            headers: _headers(jsonBody: body != null),
            body: body == null ? null : jsonEncode(body),
          )
          .timeout(timeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return false;
      final text = utf8.decode(resp.bodyBytes).trim();
      if (text.isEmpty) return true;
      final parsed = jsonDecode(text);
      if (parsed is Map && parsed.containsKey('ok')) {
        return parsed['ok'] == true;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _deleteOk(
    String path, {
    Map<String, String>? query,
  }) async {
    try {
      final resp = await _client
          .delete(_uri(path, query), headers: _headers())
          .timeout(timeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return false;
      final text = utf8.decode(resp.bodyBytes).trim();
      if (text.isEmpty) return true;
      final parsed = jsonDecode(text);
      if (parsed is Map && parsed.containsKey('ok')) {
        return parsed['ok'] == true;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }
}
