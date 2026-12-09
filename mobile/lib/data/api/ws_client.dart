import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

typedef WsHandler = void Function(String type, Map<String, dynamic> payload);

/// MCP 网关与技能管理相关实时 WebSocket 事件名常量。
const kWsEventMcpConfigUpdated = 'mcp_config_updated';
const kWsEventMcpStatusUpdated = 'mcp_status_updated';
const kWsEventMcpCallsUpdated = 'mcp_calls_updated';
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
  void Function(bool connected)? onConnectionChanged;
  bool _closed = false;
  bool _connected = false;

  bool get isConnected => _connected;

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
    if (root.startsWith('https://')) {
      root = 'wss://${root.substring('https://'.length)}';
    } else if (root.startsWith('http://')) {
      root = 'ws://${root.substring('http://'.length)}';
    }
    final uri = Uri.parse(
      '$root/api/v1/ws?key=${Uri.encodeComponent(apiKey.trim())}',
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
            final type = '${map['type'] ?? ''}';
            final payload = (map['payload'] as Map?)?.cast<String, dynamic>() ??
                <String, dynamic>{};
            onEvent?.call(type, payload);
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
