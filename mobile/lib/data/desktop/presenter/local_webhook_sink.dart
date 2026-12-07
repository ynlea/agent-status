import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'presenter_models.dart';

/// 本地 Webhook 推送配置。
class LocalWebhookConfig {
  const LocalWebhookConfig({
    this.enabled = false,
    this.url = '',
    this.token = '',
  });

  final bool enabled;
  final String url;
  final String token;

  bool get isRunnable => enabled && parseValidUri(url) != null;

  static Uri? parseValidUri(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    return uri;
  }

  /// 判断目标地址是否指向本机回环（用于 UI 安全提示）。
  static bool isLoopbackUrl(String raw) {
    final uri = parseValidUri(raw);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }
}

/// 本地事件推送运行状态（供设置页展示最近推送结果）。
class LocalWebhookStatus {
  const LocalWebhookStatus({
    this.active = false,
    this.sentCount = 0,
    this.lastEventType,
    this.lastStatusCode,
    this.lastSentAt,
    this.lastError,
  });

  final bool active;
  final int sentCount;
  final String? lastEventType;
  final int? lastStatusCode;
  final DateTime? lastSentAt;
  final String? lastError;

  LocalWebhookStatus copyWith({
    bool? active,
    int? sentCount,
    String? lastEventType,
    int? lastStatusCode,
    DateTime? lastSentAt,
    String? lastError,
    bool clearError = false,
  }) {
    return LocalWebhookStatus(
      active: active ?? this.active,
      sentCount: sentCount ?? this.sentCount,
      lastEventType: lastEventType ?? this.lastEventType,
      lastStatusCode: lastStatusCode ?? this.lastStatusCode,
      lastSentAt: lastSentAt ?? this.lastSentAt,
      lastError: clearError ? null : (lastError ?? this.lastError),
    );
  }
}

/// 单次推送测试结果。
class LocalWebhookSendResult {
  const LocalWebhookSendResult({
    required this.ok,
    this.statusCode,
    required this.message,
  });

  final bool ok;
  final int? statusCode;
  final String message;
}

/// 标准本地事件推送插件（HTTP POST JSON，schema_version = 1）。
///
/// - `snapshot` 事件按内容签名去重并做防抖，避免心跳刷屏；
/// - `announcement` 事件按顺序即时投递；
/// - 所有网络错误均在内部兜底记录，绝不阻塞主界面或其他展示插件。
class LocalWebhookSink implements DesktopPresenterSink {
  LocalWebhookSink({
    http.Client? client,
    this.debounceDuration = const Duration(milliseconds: 500),
    this.requestTimeout = const Duration(seconds: 3),
    DateTime Function()? clock,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _clock = clock ?? DateTime.now;

  static const int schemaVersion = 1;

  final http.Client _client;
  final bool _ownsClient;
  final Duration debounceDuration;
  final Duration requestTimeout;
  final DateTime Function() _clock;

  final StreamController<LocalWebhookStatus> _statusController =
      StreamController<LocalWebhookStatus>.broadcast();

  LocalWebhookConfig _config = const LocalWebhookConfig();
  LocalWebhookStatus _status = const LocalWebhookStatus();
  DesktopPresentationSnapshot? _latestSnapshot;
  String? _lastSentSignature;
  Timer? _debounceTimer;
  Future<void> _sendChain = Future<void>.value();
  bool _active = false;
  bool _disposed = false;

  @override
  String get id => 'local_webhook';

  LocalWebhookConfig get config => _config;
  LocalWebhookStatus get status => _status;
  Stream<LocalWebhookStatus> get statusStream => _statusController.stream;

  void _emitStatus(LocalWebhookStatus next) {
    _status = next;
    if (!_disposed && !_statusController.isClosed) {
      _statusController.add(next);
    }
  }

  void configure(LocalWebhookConfig config) {
    final urlChanged = _config.url.trim() != config.url.trim();
    _config = config;
    if (urlChanged) {
      _lastSentSignature = null;
    }
    if (!config.isRunnable) {
      _debounceTimer?.cancel();
      if (_active) {
        _active = false;
        _emitStatus(_status.copyWith(active: false));
      }
    }
  }

  @override
  Future<void> onActivate() async {
    if (_disposed) return;
    _active = _config.isRunnable;
    _emitStatus(_status.copyWith(active: _active, clearError: _active));
  }

  @override
  Future<void> onDeactivate() async {
    _debounceTimer?.cancel();
    _active = false;
    _lastSentSignature = null;
    _emitStatus(_status.copyWith(active: false));
  }

  @override
  Future<void> onSnapshot(DesktopPresentationSnapshot snapshot) async {
    _latestSnapshot = snapshot;
    if (_disposed || !_active || !_config.isRunnable) return;
    final sig = snapshot.dedupSignature;
    if (sig == _lastSentSignature) return;

    _debounceTimer?.cancel();
    if (debounceDuration <= Duration.zero) {
      _lastSentSignature = sig;
      _enqueuePost(
        eventType: 'snapshot',
        payload: buildEnvelope(
          eventType: 'snapshot',
          snapshot: snapshot,
          timestamp: _clock().toUtc(),
        ),
      );
      return;
    }
    _debounceTimer = Timer(debounceDuration, () {
      if (_disposed || !_active || !_config.isRunnable) return;
      final latest = _latestSnapshot;
      if (latest == null) return;
      final latestSig = latest.dedupSignature;
      if (latestSig == _lastSentSignature) return;
      _lastSentSignature = latestSig;
      _enqueuePost(
        eventType: 'snapshot',
        payload: buildEnvelope(
          eventType: 'snapshot',
          snapshot: latest,
          timestamp: _clock().toUtc(),
        ),
      );
    });
  }

  @override
  Future<void> onAnnouncement(DesktopAnnouncementEvent event) async {
    if (_disposed || !_active || !_config.isRunnable) return;
    _enqueuePost(
      eventType: 'announcement',
      payload: buildEnvelope(
        eventType: 'announcement',
        snapshot: _latestSnapshot,
        announcement: event,
        timestamp: event.occurredAt,
      ),
    );
  }

  /// 构造标准化 v1 事件信封（同步用于快照、播报与测试事件）。
  static Map<String, dynamic> buildEnvelope({
    required String eventType,
    DesktopPresentationSnapshot? snapshot,
    DesktopAnnouncementEvent? announcement,
    DateTime? timestamp,
  }) {
    final ts = (timestamp ?? DateTime.now()).toUtc().toIso8601String();
    return <String, dynamic>{
      'schema_version': schemaVersion,
      'source': 'qingya-desktop',
      'event': eventType,
      'timestamp': ts,
      'summary': snapshot?.toSummaryJson(),
      'primary': snapshot?.primaryToJson(),
      'announcement': announcement?.toJson(),
    };
  }

  /// 立即发送一条测试事件（忽略总开关，仅校验配置地址是否合法）。
  Future<LocalWebhookSendResult> sendTestEvent({
    LocalWebhookConfig? overrideConfig,
    DesktopPresentationSnapshot? snapshot,
  }) async {
    final cfg = overrideConfig ?? _config;
    final uri = LocalWebhookConfig.parseValidUri(cfg.url);
    if (uri == null) {
      return const LocalWebhookSendResult(
        ok: false,
        message: '请填写有效的 http:// 或 https:// 接收地址',
      );
    }
    final payload = buildEnvelope(
      eventType: 'test',
      snapshot: snapshot ?? _latestSnapshot,
      timestamp: _clock().toUtc(),
    );
    return _postNow(uri: uri, token: cfg.token, eventType: 'test', payload: payload);
  }

  void _enqueuePost({
    required String eventType,
    required Map<String, dynamic> payload,
  }) {
    final uri = LocalWebhookConfig.parseValidUri(_config.url);
    if (uri == null) return;
    final token = _config.token;
    _sendChain = _sendChain.then((_) async {
      if (_disposed) return;
      await _postNow(
        uri: uri,
        token: token,
        eventType: eventType,
        payload: payload,
      );
    });
  }

  Future<LocalWebhookSendResult> _postNow({
    required Uri uri,
    required String token,
    required String eventType,
    required Map<String, dynamic> payload,
  }) async {
    final headers = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      'User-Agent': 'qingya-desktop-webhook/$schemaVersion',
    };
    final trimmedToken = token.trim();
    if (trimmedToken.isNotEmpty) {
      headers['Authorization'] = 'Bearer $trimmedToken';
    }
    try {
      final resp = await _client
          .post(uri, headers: headers, body: jsonEncode(payload))
          .timeout(requestTimeout);
      final now = _clock().toUtc();
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        _emitStatus(
          _status.copyWith(
            sentCount: _status.sentCount + 1,
            lastEventType: eventType,
            lastStatusCode: resp.statusCode,
            lastSentAt: now,
            clearError: true,
          ),
        );
        return LocalWebhookSendResult(
          ok: true,
          statusCode: resp.statusCode,
          message: '推送成功（HTTP ${resp.statusCode}）',
        );
      }
      final err = '接收端返回 HTTP ${resp.statusCode}';
      _emitStatus(
        _status.copyWith(
          lastEventType: eventType,
          lastStatusCode: resp.statusCode,
          lastSentAt: now,
          lastError: err,
        ),
      );
      return LocalWebhookSendResult(
        ok: false,
        statusCode: resp.statusCode,
        message: err,
      );
    } on TimeoutException {
      const err = '推送超时（超过 3 秒）';
      _emitStatus(
        _status.copyWith(
          lastEventType: eventType,
          lastSentAt: _clock().toUtc(),
          lastError: err,
        ),
      );
      return const LocalWebhookSendResult(ok: false, message: err);
    } catch (e) {
      final err = '推送失败：$e';
      _emitStatus(
        _status.copyWith(
          lastEventType: eventType,
          lastSentAt: _clock().toUtc(),
          lastError: err,
        ),
      );
      return LocalWebhookSendResult(ok: false, message: err);
    }
  }

  /// 等待队列中正在发送的推送任务结束（主要供单元测试使用）。
  Future<void> flush() => _sendChain;

  @override
  Future<void> dispose() async {
    _disposed = true;
    _debounceTimer?.cancel();
    await _statusController.close();
    if (_ownsClient) {
      _client.close();
    }
  }
}
