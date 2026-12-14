import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

typedef WsHandler = void Function(String type, Map<String, dynamic> payload);

/// `/api/v2/ws` 统一实时推送事件信封（对应 `core-types::ws::WsEnvelope`）。
class WsEnvelope {
  const WsEnvelope({
    this.seq,
    required this.atMs,
    required this.type,
    this.payload = const <String, dynamic>{},
  });

  final int? seq;
  final int atMs;
  final String type;
  final Map<String, dynamic> payload;

  factory WsEnvelope.fromJson(Map<String, dynamic> json) {
    final rawSeq = json['seq'];
    final rawTs = json['at_ms'] ?? json['ts_ms'];
    return WsEnvelope(
      seq: rawSeq is num ? rawSeq.toInt() : null,
      atMs: rawTs is num ? rawTs.toInt() : 0,
      type: '${json['type'] ?? ''}',
      payload: (json['payload'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{},
    );
  }
}

/// 统一 `/api/v2/ws` 实时 WebSocket 事件名常量。
const kWsEventQuotaAlert = 'quota_alert';
const kWsEventError = 'error';
const kWsEventMcpConfigUpdated = 'mcp_config_updated';
const kWsEventMcpStatusUpdated = 'mcp_status_updated';
const kWsEventMcpCallsUpdated = 'mcp_calls_updated';
const kWsEventMcpLiveWatch = 'mcp_live_watch';
const kWsEventSkillConfigUpdated = 'skill_config_updated';
const kWsEventSkillStatusUpdated = 'skill_status_updated';

class WsClient {
  WsClient({required this.baseUrl, required this.apiKey});

  final String baseUrl;
  final String apiKey;

  WebSocketChannel? _channel;
  StreamSubscription? _sub;
  Timer? _reconnect;
  WsHandler? onEvent;
  void Function(WsEnvelope envelope)? onEnvelope;
  void Function(bool connected)? onConnectionChanged;
  bool _closed = false;
  bool _connected = false;
  int? _lastSeq;

  bool get isConnected => _connected;
  int? get lastSeq => _lastSeq;

  void _setConnected(bool value) {
    if (_connected == value) return;
    _connected = value;
    onConnectionChanged?.call(value);
  }

  void connect() {
    _closed = false;
    _open();
  }

  void _open() {
    _sub?.cancel();
    _channel?.sink.close();
    _setConnected(false);
    var root = baseUrl.trim();
    while (root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    if (root.endsWith('/api/v2')) {
      root = root.substring(0, root.length - '/api/v2'.length);
    } else if (root.endsWith('/api/v1')) {
      root = root.substring(0, root.length - '/api/v1'.length);
    } else if (root.endsWith('/api')) {
      root = root.substring(0, root.length - '/api'.length);
    }
    if (root.startsWith('https://')) {
      root = 'wss://${root.substring('https://'.length)}';
    } else if (root.startsWith('http://')) {
      root = 'ws://${root.substring('http://'.length)}';
    }
    final uri = Uri.parse(
      '$root/api/v2/ws?key=${Uri.encodeComponent(apiKey.trim())}',
    );
    try {
      final channel = WebSocketChannel.connect(uri);
      _channel = channel;
      unawaited(
        channel.ready.then((_) {
          if (_closed || _channel != channel) return;
          _setConnected(true);
        }).catchError((_) {
          if (_closed || _channel != channel) return;
          _setConnected(false);
          _scheduleReconnect();
        }),
      );
      _sub = channel.stream.listen(
        (raw) {
          if (_closed || _channel != channel) return;
          _setConnected(true);
          try {
            final map = jsonDecode('$raw') as Map<String, dynamic>;
            final env = WsEnvelope.fromJson(map);
            if (env.seq != null) {
              _lastSeq = env.seq;
            }
            onEnvelope?.call(env);
            onEvent?.call(env.type, env.payload);
          } catch (_) {}
        },
        onDone: () {
          if (_channel != channel) return;
          _setConnected(false);
          _scheduleReconnect();
        },
        onError: (_) {
          if (_channel != channel) return;
          _setConnected(false);
          _scheduleReconnect();
        },
      );
    } catch (_) {
      _setConnected(false);
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    if (_closed) return;
    _reconnect?.cancel();
    _reconnect = Timer(const Duration(seconds: 3), _open);
  }

  Future<void> dispose() async {
    _closed = true;
    _setConnected(false);
    _reconnect?.cancel();
    await _sub?.cancel();
    await _channel?.sink.close();
  }
}
