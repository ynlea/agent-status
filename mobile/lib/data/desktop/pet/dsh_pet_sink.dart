import 'dart:async';

import '../../../domain/models.dart';
import '../island_models.dart';
import '../presenter/presenter_models.dart';
import 'dsh_pet_client.dart';
import 'dsh_pet_runtime.dart';

/// `dsh-pet` 展示插件适配器：
///
/// 通过本机鉴权 HTTP 契约，以三件套能力替代灵动岛：
/// 1. 持续工作状态联动（`POST / DELETE /dsh-pet-7340/work-status`，40 码点截断，`done` 10 秒后自动回空闲）
/// 2. 强提醒完整播报气泡（`POST /dsh-pet-7340/broadcast`，不加锁以免打断用户拖拽交互）
/// 3. 右键快捷菜单（`POST /menu/item` + 长轮询 `GET /menu/events`：打开主窗 / 实时摘要 / 活跃会话 / 今日用量）
class DshPetSink implements DesktopPresenterSink {
  DshPetSink({
    required AppSettings Function() getSettings,
    required Future<void> Function() onOpenMainWindow,
    Future<({int? tokens, double? costUsd})?> Function()? onFetchTodayUsage,
    Future<DshPetConnection?> Function(AppSettings settings)? ensureConnection,
    Future<void> Function()? stopRuntime,
    DshPetClient Function(DshPetConnection connection)? clientFactory,
    this.doneAutoClearDuration = const Duration(seconds: 10),
    this.menuPollWaitMs = 5000,
    this.enableMenuPolling = true,
  })  : _getSettings = getSettings,
        _onOpenMainWindow = onOpenMainWindow,
        _onFetchTodayUsage = onFetchTodayUsage,
        _ensureConnection = ensureConnection ??
            ((s) => DshPetRuntimeManager.instance.ensureStarted(s)),
        _stopRuntime = stopRuntime ?? (() => DshPetRuntimeManager.instance.stop()),
        _clientFactory = clientFactory ?? ((c) => DshPetClient(connection: c));

  static const String menuOwner = '轻芽';
  static const String menuOpenMainLabel = '打开轻芽主窗口';
  static const String menuSummaryLabel = '查看实时摘要';
  static const String menuSessionsLabel = '查看活跃会话';
  static const String menuUsageLabel = '查询今日用量';

  static const List<String> menuLabels = <String>[
    menuOpenMainLabel,
    menuSummaryLabel,
    menuSessionsLabel,
    menuUsageLabel,
  ];

  final AppSettings Function() _getSettings;
  final Future<void> Function() _onOpenMainWindow;
  final Future<({int? tokens, double? costUsd})?> Function()?
      _onFetchTodayUsage;
  final Future<DshPetConnection?> Function(AppSettings settings)
      _ensureConnection;
  final Future<void> Function() _stopRuntime;
  final DshPetClient Function(DshPetConnection connection) _clientFactory;
  final Duration doneAutoClearDuration;
  final int menuPollWaitMs;
  final bool enableMenuPolling;

  DshPetClient? _client;
  DshPetConnection? _activeConn;
  DesktopPresentationSnapshot? _latestSnapshot;
  bool _active = false;
  bool _disposed = false;
  int _menuLoopGen = 0;

  // 工作状态去重缓存：避免无变化重复发 HTTP 请求。
  DshPetWorkState? _lastWorkState;
  String? _lastWorkTask;
  bool _workCleared = true;
  Timer? _doneClearTimer;
  Future<void> _opChain = Future<void>.value();

  @override
  String get id => 'dsh_pet';

  /// 将轻芽当前快照映射为 `dsh-pet` 外部工作状态与短文案（纯逻辑，便于单测）。
  static ({DshPetWorkState? state, String? task}) mapSnapshotToWorkStatus(
    DesktopPresentationSnapshot snapshot,
  ) {
    final primary = snapshot.primarySession;
    if (primary == null || primary.state == SessionState.idle) {
      return (state: null, task: null);
    }
    final ann = IslandAnnouncement.fromSession(primary);
    final proj = ann.projectLabel.isNotEmpty ? ann.projectLabel : ann.agentLabel;

    switch (primary.state) {
      case SessionState.confirm:
        final prefix = snapshot.confirmSessions > 1
            ? '${snapshot.confirmSessions}个待确认 · '
            : '';
        final text = prefix.isEmpty ? '$proj · 待确认' : '$prefix$proj';
        return (
          state: DshPetWorkState.waiting,
          task: DshPetClient.truncateTask(text),
        );
      case SessionState.working:
        final prefix = snapshot.workingSessions > 1
            ? '${snapshot.workingSessions}个进行中 · '
            : '';
        final text = prefix.isEmpty ? '$proj · 工作中' : '$prefix$proj';
        return (
          state: DshPetWorkState.working,
          task: DshPetClient.truncateTask(text),
        );
      case SessionState.done:
        return (
          state: DshPetWorkState.success,
          task: DshPetClient.truncateTask('$proj · 已完成'),
        );
      case SessionState.idle:
        return (state: null, task: null);
    }
  }

  /// 将强提醒事件格式化为桌宠播报气泡文本。
  static String formatAnnouncementBubble(DesktopAnnouncementEvent event) {
    final a = event.announcement;
    final header = [
      if (a.machineName.trim().isNotEmpty && a.machineName != '未知机器')
        a.machineName,
      if (a.agentLabel.trim().isNotEmpty) a.agentLabel,
    ].join(' · ');
    final body = '${a.projectLabel}：${a.prompt}（${a.state.labelZh}）';
    return header.isEmpty ? body : '$header\n$body';
  }

  String _targetPetId() {
    final id = _getSettings().dshPetTargetId.trim();
    return id.isEmpty ? 'main' : id;
  }

  Future<DshPetClient?> _ensureClient() async {
    if (_disposed || !_active) return null;
    final settings = _getSettings();
    final conn = await _ensureConnection(settings);
    if (conn == null || _disposed || !_active) {
      _disposeClient();
      return null;
    }
    if (_client != null &&
        _activeConn?.normalizedBaseUrl == conn.normalizedBaseUrl &&
        _activeConn?.token == conn.token) {
      return _client;
    }
    _disposeClient();
    _activeConn = conn;
    _client = _clientFactory(conn);
    await _registerMenus(_client!);
    if (enableMenuPolling) {
      _startMenuPollLoop();
    }
    return _client;
  }

  /// 格式化当前活跃会话列表为桌宠气泡文本（最多 4 条，超出显示余数）。
  static String formatActiveSessionsBubble(
    DesktopPresentationSnapshot? snapshot,
  ) {
    if (snapshot == null || snapshot.filteredSessions.isEmpty) {
      return '当前暂无活跃会话';
    }
    final list = snapshot.filteredSessions;
    const limit = 4;
    final lines = <String>['当前活跃会话（${list.length}）'];
    for (final s in list.take(limit)) {
      final ann = IslandAnnouncement.fromSession(s);
      final proj =
          ann.projectLabel.isNotEmpty ? ann.projectLabel : ann.agentLabel;
      final hint = ann.prompt == '（无提示词）' ? '' : ' · ${ann.prompt}';
      final rawLine = '[${s.state.labelZh}] $proj$hint';
      lines.add(DshPetClient.truncateTask(rawLine, maxCodePoints: 34));
    }
    if (list.length > limit) {
      lines.add('…另有 ${list.length - limit} 个会话');
    }
    return lines.join('\n');
  }

  /// 格式化今日用量气泡文本。
  static String formatTodayUsageBubble({
    required int? tokens,
    required double? costUsd,
    required int onlineMachines,
    required int workingSessions,
  }) {
    final tokenText = IslandViewModel.formatLiveTokens(tokens);
    final costLine = costUsd != null && costUsd > 0
        ? '预估费用：\$${costUsd.toStringAsFixed(2)}'
        : null;
    final lines = <String>[
      '今日真实用量：$tokenText',
      if (costLine != null) costLine,
      '$onlineMachines 台在线 · $workingSessions 个进行中任务',
    ];
    return lines.join('\n');
  }

  Future<void> _registerMenus(DshPetClient client) async {
    await client.registerMenuItems(
      owner: menuOwner,
      labels: menuLabels,
    );
  }

  void _disposeClient() {
    // 递增代次，确保旧连接上的长轮询立即终止，新连接总能启动新的轮询循环。
    _menuLoopGen++;
    _client?.close();
    _client = null;
    _activeConn = null;
    _lastWorkState = null;
    _lastWorkTask = null;
    _workCleared = true;
  }

  @override
  Future<void> onActivate() async {
    if (_disposed) return;
    _active = true;
    await _enqueue(() async {
      final client = await _ensureClient();
      if (client != null && _latestSnapshot != null) {
        await _syncWorkStatus(client, _latestSnapshot!);
      }
    });
  }

  @override
  Future<void> onDeactivate() async {
    _active = false;
    _menuLoopGen++;
    _doneClearTimer?.cancel();
    _doneClearTimer = null;
    await _enqueue(() async {
      final client = _client;
      if (client != null) {
        await client.clearWorkStatus();
        await client.deleteMenuItems(owner: menuOwner);
      }
      _disposeClient();
      await _stopRuntime();
    });
  }

  @override
  Future<void> onSnapshot(DesktopPresentationSnapshot snapshot) async {
    _latestSnapshot = snapshot;
    if (_disposed || !_active) return;
    await _enqueue(() async {
      final client = await _ensureClient();
      if (client == null) return;
      await _syncWorkStatus(client, snapshot);
    });
  }

  Future<void> _syncWorkStatus(
    DshPetClient client,
    DesktopPresentationSnapshot snapshot,
  ) async {
    final mapped = mapSnapshotToWorkStatus(snapshot);
    if (mapped.state == null) {
      _doneClearTimer?.cancel();
      if (!_workCleared) {
        final ok = await client.clearWorkStatus();
        if (ok) {
          _workCleared = true;
          _lastWorkState = null;
          _lastWorkTask = null;
        }
      }
      return;
    }

    if (!_workCleared &&
        _lastWorkState == mapped.state &&
        _lastWorkTask == mapped.task) {
      return;
    }

    _doneClearTimer?.cancel();
    final ok = await client.setWorkStatus(
      state: mapped.state!,
      task: mapped.task,
    );
    if (!ok) return;
    _workCleared = false;
    _lastWorkState = mapped.state;
    _lastWorkTask = mapped.task;

    // 上游 success 气泡 10 秒自动收起但状态槽不会自动清空，这里到期后显式释放回空闲。
    if (mapped.state == DshPetWorkState.success &&
        doneAutoClearDuration > Duration.zero) {
      final expectedTask = mapped.task;
      _doneClearTimer = Timer(doneAutoClearDuration, () {
        if (_disposed || !_active) return;
        unawaited(_enqueue(() async {
          if (_lastWorkState != DshPetWorkState.success ||
              _lastWorkTask != expectedTask) {
            return;
          }
          final c = _client;
          if (c == null) return;
          if (await c.clearWorkStatus()) {
            _workCleared = true;
            _lastWorkState = null;
            _lastWorkTask = null;
          }
        }));
      });
    }
  }

  @override
  Future<void> onAnnouncement(DesktopAnnouncementEvent event) async {
    if (_disposed || !_active) return;
    await _enqueue(() async {
      final client = await _ensureClient();
      if (client == null) return;
      await client.broadcast(
        petId: _targetPetId(),
        text: formatAnnouncementBubble(event),
        durationMs: 10000,
        anim: true,
      );
    });
  }

  /// 发送一条测试气泡（供设置页「测试气泡」按钮使用）。
  Future<bool> sendTestBubble() async {
    if (_disposed) return false;
    final summary = _latestSnapshot?.liveSummaryLine ?? '轻芽桌宠连接正常';
    if (_active) {
      final client = await _ensureClient();
      if (client == null) return false;
      return client.broadcast(
        petId: _targetPetId(),
        text: '轻芽已连接桌宠\n$summary',
        durationMs: 8000,
        anim: true,
      );
    }
    final conn = await _ensureConnection(_getSettings());
    if (conn == null) return false;
    final temp = _clientFactory(conn);
    try {
      return await temp.broadcast(
        petId: _targetPetId(),
        text: '轻芽已连接桌宠\n$summary',
        durationMs: 8000,
        anim: true,
      );
    } finally {
      temp.close();
    }
  }

  /// 处理单次菜单点击回调（拆分出来便于直接单测）。
  Future<void> handleMenuClick(String label, {String? petId}) async {
    if (label == menuOpenMainLabel) {
      await _onOpenMainWindow();
      return;
    }
    final client = _client;
    if (client == null) return;
    final targetPet = (petId != null && petId.trim().isNotEmpty)
        ? petId.trim()
        : _targetPetId();

    // 若当前停在 success/error 终态工作气泡，先清掉终态槽，避免上游气泡优先级挡住用户主动查询。
    if (_lastWorkState == DshPetWorkState.success ||
        _lastWorkState == DshPetWorkState.error) {
      _doneClearTimer?.cancel();
      if (await client.clearWorkStatus()) {
        _workCleared = true;
        _lastWorkState = null;
        _lastWorkTask = null;
      }
    }

    if (label == menuSummaryLabel) {
      final snap = _latestSnapshot;
      final base = snap?.liveSummaryLine ?? '暂无在线会话数据';
      final cost = snap?.todayCostUsd;
      final text = (cost != null && cost > 0)
          ? '$base\n今日预估：\$${cost.toStringAsFixed(2)}'
          : base;
      await client.broadcast(
        petId: targetPet,
        text: text,
        durationMs: 8000,
        anim: false,
      );
      return;
    }

    if (label == menuSessionsLabel) {
      await client.broadcast(
        petId: targetPet,
        text: formatActiveSessionsBubble(_latestSnapshot),
        durationMs: 10000,
        anim: false,
      );
      return;
    }

    if (label == menuUsageLabel) {
      final fetch = _onFetchTodayUsage;
      final fresh = fetch == null
          ? null
          : await fetch().catchError((_) => null);
      final snap = _latestSnapshot;
      final text = formatTodayUsageBubble(
        tokens: fresh?.tokens ?? snap?.todayTokens,
        costUsd: fresh?.costUsd ?? snap?.todayCostUsd,
        onlineMachines: snap?.onlineMachines ?? 0,
        workingSessions: snap?.workingSessions ?? 0,
      );
      await client.broadcast(
        petId: targetPet,
        text: text,
        durationMs: 9000,
        anim: false,
      );
    }
  }

  void _startMenuPollLoop() {
    final gen = ++_menuLoopGen;
    unawaited(() async {
      var failStreak = 0;
      while (!_disposed && _active && gen == _menuLoopGen) {
        final client = _client;
        if (client == null) break;
        final res = await client.pollMenuEvents(
          owner: menuOwner,
          waitMs: menuPollWaitMs,
        );
        if (_disposed || !_active || gen != _menuLoopGen) break;
        if (res.needsReregister) {
          await _registerMenus(client);
          failStreak = 0;
          continue;
        }
        if (!res.ok) {
          failStreak++;
          final backoffSec = failStreak.clamp(1, 5);
          await Future<void>.delayed(Duration(seconds: backoffSec));
          continue;
        }
        failStreak = 0;
        for (final item in res.clicked) {
          await handleMenuClick(item.label, petId: item.petId);
        }
      }
    }());
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final next = _opChain.then((_) async {
      if (_disposed) return;
      try {
        await action();
      } catch (_) {
        // 桌宠通信异常绝不外溢影响轻芽主逻辑。
      }
    });
    _opChain = next;
    return next;
  }

  /// 等待队列任务全部完成（主要供单元测试使用）。
  Future<void> flush() => _opChain;

  @override
  Future<void> dispose() async {
    _disposed = true;
    _active = false;
    _menuLoopGen++;
    _doneClearTimer?.cancel();
    _disposeClient();
  }
}
