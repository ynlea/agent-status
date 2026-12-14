import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../domain/mcp_models.dart';

const kWsEventMcpLiveCall = 'mcp_live_call';
const kWsEventMcpLiveSnapshot = 'mcp_live_snapshot';

typedef McpLiveWsClientFactory = McpLiveRoutingWsClient Function({
  required String baseUrl,
  required String apiKey,
  required String machineId,
});

/// 允许单测注入自定义实时路由连接器，校验“仅在此页面建连、离页即断”。
final mcpLiveWsClientFactoryProvider = Provider<McpLiveWsClientFactory>(
  (ref) => ({
    required String baseUrl,
    required String apiKey,
    required String machineId,
  }) =>
      McpLiveRoutingWsClient(
        baseUrl: baseUrl,
        apiKey: apiKey,
        machineId: machineId,
      ),
);

/// 仅归属「实时路由」页面的按需 WebSocket 客户端：
/// 仅在用户停留在实时路由页时建立 `/api/v2/mcp/live/ws?machine_id=...` 连接，
/// 离开页面、切换子页或退入后台时立刻关闭释放，服务端同步通知监测端停推。
class McpLiveRoutingWsClient {
  McpLiveRoutingWsClient({
    required this.baseUrl,
    required this.apiKey,
    required this.machineId,
  });

  final String baseUrl;
  final String apiKey;
  final String machineId;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnect;
  bool _closed = false;
  bool _connected = false;

  void Function(bool connected)? onConnectionChanged;
  void Function(List<MCPLiveCallEvent> inFlight)? onSnapshot;
  void Function(String machineId, List<MCPLiveCallEvent> inFlight)?
      onMachineSnapshot;
  void Function(MCPLiveCallEvent event)? onCallEvent;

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
    if (_closed) return;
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
    if (root.isEmpty || machineId.trim().isEmpty) return;

    final uri = Uri.parse(
      '$root/api/v2/mcp/live/ws'
      '?machine_id=${Uri.encodeQueryComponent(machineId.trim())}'
      '&key=${Uri.encodeQueryComponent(apiKey.trim())}',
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
          _handleRawMessage('$raw');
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

  void _handleRawMessage(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final map = decoded.cast<String, dynamic>();
      final type = '${map['type'] ?? ''}';
      final payload = (map['payload'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};
      if (type == kWsEventMcpLiveCall) {
        final ev = MCPLiveCallEvent.fromJson(payload);
        if (ev.callId.isNotEmpty) {
          onCallEvent?.call(ev);
        }
      } else if (type == kWsEventMcpLiveSnapshot) {
        final snapMachineId = '${payload['machine_id'] ?? ''}'.trim();
        final rawList = payload['in_flight'];
        final items = <MCPLiveCallEvent>[
          if (rawList is List)
            for (final item in rawList)
              if (item is Map)
                MCPLiveCallEvent.fromJson(item.cast<String, dynamic>()),
        ];
        onMachineSnapshot?.call(
          snapMachineId.isNotEmpty ? snapMachineId : machineId,
          items,
        );
        onSnapshot?.call(items);
      }
    } catch (_) {}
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
    _reconnect = null;
    onConnectionChanged = null;
    onSnapshot = null;
    onMachineSnapshot = null;
    onCallEvent = null;
    await _sub?.cancel();
    _sub = null;
    await _channel?.sink.close();
    _channel = null;
  }
}
