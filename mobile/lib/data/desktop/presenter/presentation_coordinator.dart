import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../domain/models.dart';
import '../../api/rest_client.dart';
import '../../prefs/settings_store.dart';
import '../../repo/status_repository.dart';
import '../desktop_platform.dart';
import '../island_controller.dart';
import '../island_models.dart';
import '../pet/dsh_pet_sink.dart';
import '../window_controller.dart';
import 'local_webhook_sink.dart';
import 'presenter_models.dart';

/// 桌面展示插件协调器：
///
/// 统一订阅状态快照、设置变更、主窗前后台切换与今日用量，执行一致的过滤、
/// 基线去重、免打扰与前台静默判定，并将结果分发给：
/// 1. 互斥桌面常驻展示插件（灵动岛 / dsh-pet 桌宠 / 仅托盘）
/// 2. 独立可选的标准本地事件推送（LocalWebhookSink）
class DesktopPresentationCoordinator
    extends StateNotifier<DesktopPresentationSnapshot> {
  DesktopPresentationCoordinator(
    this._ref, {
    LocalWebhookSink? webhookSink,
    DesktopPresenterSink? petSink,
  })  : _webhookSink = webhookSink ?? LocalWebhookSink(),
        _petSink = petSink,
        super(const DesktopPresentationSnapshot()) {
    _petSink ??= DshPetSink(
      getSettings: () => _ref.read(settingsProvider),
      onOpenMainWindow: () => QingyaWindowController.instance.showMain(),
      onFetchTodayUsage: _fetchFreshTodayUsage,
    );
    if (!isDesktopPresenterSupported) return;

    _ref.listen<StatusSnapshot>(statusRepositoryProvider, (prev, next) {
      if (_disposed) return;
      _recompute(
        previousSessions: prev?.sessions ?? _lastAllSessions,
        nudge: true,
      );
    });
    _ref.listen<AppSettings>(settingsProvider, (prev, next) {
      if (_disposed) return;
      unawaited(_syncPluginBindings(next));
      _recompute(previousSessions: _lastAllSessions, nudge: false);
      unawaited(_refreshTodayTokens());
    });
    _modeSub = QingyaWindowController.instance.modeStream.listen((mode) {
      if (_disposed) return;
      final settings = _ref.read(settingsProvider);
      if (mode == DesktopWindowMode.normal && settings.notifyMuteInForeground) {
        // 回到前台且启用前台静默时刷新基线，避免再次最小化时回放积压状态。
        _seedBaseline();
      }
      _recompute(previousSessions: _lastAllSessions, nudge: false);
    });

    unawaited(_syncPluginBindings(_ref.read(settingsProvider)));
    _recompute(previousSessions: const [], nudge: false);
    unawaited(_refreshTodayTokens());
    _usageTimer = Timer.periodic(
      const Duration(seconds: 45),
      (_) => unawaited(_refreshTodayTokens()),
    );
  }

  final Ref _ref;
  final LocalWebhookSink _webhookSink;
  DesktopPresenterSink? _petSink;

  List<Session> _lastAllSessions = const [];
  bool _hasSessionBaseline = false;
  bool _petSinkActive = false;
  int? _todayTokens;
  double? _todayCostUsd;
  Timer? _usageTimer;
  StreamSubscription<DesktopWindowMode>? _modeSub;
  bool _disposed = false;

  LocalWebhookSink get webhookSink => _webhookSink;
  DshPetSink? get dshPetSink => _petSink is DshPetSink ? _petSink! as DshPetSink : null;
  DesktopPresentationSnapshot get latestSnapshot => state;

  /// 运行期挂载或替换桌宠插件适配器。
  void attachPetSink(DesktopPresenterSink sink) {
    _petSink = sink;
    unawaited(_syncPluginBindings(_ref.read(settingsProvider)));
  }

  void _seedBaseline() {
    final all = _ref.read(statusRepositoryProvider).sessions;
    _lastAllSessions = List<Session>.of(all);
    _hasSessionBaseline = true;
  }

  Future<void> _syncPluginBindings(AppSettings settings) async {
    if (_disposed || !isDesktopPresenterSupported) return;

    // 1. 独立可选的标准本地事件推送。
    final nextWebhook = LocalWebhookConfig(
      enabled: settings.localWebhookEnabled,
      url: settings.localWebhookUrl,
      token: settings.localWebhookToken,
    );
    _webhookSink.configure(nextWebhook);
    if (nextWebhook.isRunnable) {
      await _webhookSink.onActivate();
      await _webhookSink.onSnapshot(state);
    } else {
      await _webhookSink.onDeactivate();
    }

    // 2. 互斥桌面常驻展示：桌宠模式启停。
    final wantPet = settings.desktopPresenterMode == DesktopPresenterMode.dshPet;
    final petSink = _petSink;
    if (petSink != null) {
      if (wantPet && !_petSinkActive) {
        _petSinkActive = true;
        await petSink.onActivate();
        await petSink.onSnapshot(state);
      } else if (!wantPet && _petSinkActive) {
        _petSinkActive = false;
        await petSink.onDeactivate();
      }
    }
  }

  Future<({int? tokens, double? costUsd})?> _fetchFreshTodayUsage() async {
    await _refreshTodayTokens();
    return (tokens: state.todayTokens, costUsd: state.todayCostUsd);
  }

  Future<void> _refreshTodayTokens() async {
    if (_disposed || !isDesktopPresenterSupported) return;
    final s = _ref.read(settingsProvider);
    if (!s.isConfigured || s.demoMode) return;
    try {
      final client = RestClient(baseUrl: s.baseUrl, apiKey: s.apiKey);
      final now = DateTime.now();
      final from = DateTime(now.year, now.month, now.day);
      final summary = await client.fetchUsageSummary(from: from, to: now);
      if (_disposed) return;
      final next = summary.metrics.realUsage;
      final nextCost = summary.metrics.estimatedCostUsd;
      if (_todayTokens == next && _todayCostUsd == nextCost) return;
      _todayTokens = next;
      _todayCostUsd = nextCost;
      _recompute(previousSessions: _lastAllSessions, nudge: false);
    } catch (_) {}
  }

  void _recompute({
    required List<Session> previousSessions,
    required bool nudge,
  }) {
    if (_disposed) return;
    final settings = _ref.read(settingsProvider);
    final status = _ref.read(statusRepositoryProvider);
    final all = status.sessions;
    final prevSnapshot = previousSessions.isEmpty
        ? List<Session>.of(_lastAllSessions)
        : previousSessions;

    final inForeground = !QingyaWindowController.instance.isBackground;
    final snapshot = DesktopPresentationSnapshot.build(
      status: status,
      settings: settings,
      mainWindowInForeground: inForeground,
      todayTokens: _todayTokens,
      todayCostUsd: _todayCostUsd,
    );
    state = snapshot;

    // 1. 持续状态快照始终同步给已启用的插件（主窗在前台时桌宠工作状态照常联动）。
    if (_petSinkActive && _petSink != null) {
      unawaited(_petSink!.onSnapshot(snapshot));
    }
    if (_webhookSink.config.isRunnable) {
      unawaited(_webhookSink.onSnapshot(snapshot));
    }

    // 2. 强提醒播报事件：首屏仅建立基线；之后按通知级别、免打扰与前台静默判定分发。
    if (!_hasSessionBaseline) {
      _lastAllSessions = List<Session>.of(all);
      _hasSessionBaseline = true;
      return;
    }

    final announcements = IslandViewModel.diffAnnouncements(
      previous: prevSnapshot,
      next: all,
      notifyConfirm: settings.notifyConfirm,
      notifyWorking: settings.notifyWorking,
      notifyDone: settings.notifyDone,
      allowSession: (s) =>
          DesktopPresentationSnapshot.allowDesktopAnnouncement(settings, s),
    );
    _lastAllSessions = List<Session>.of(all);

    if (!nudge || announcements.isEmpty) return;

    // 复用前台静默规则：主窗在前台且启用前台静默时，暂停强提醒播报。
    final muteForeground = settings.notifyMuteInForeground && inForeground;
    if (muteForeground) return;

    for (final ann in announcements) {
      final event = DesktopAnnouncementEvent(announcement: ann);
      if (_petSinkActive && _petSink != null) {
        unawaited(_petSink!.onAnnouncement(event));
      }
      if (_webhookSink.config.isRunnable) {
        unawaited(_webhookSink.onAnnouncement(event));
      }
    }
  }

  /// 统一处理点击主窗口关闭按钮：
  /// - 灵动岛模式：委托给 IslandController 变形为屏顶灵动岛；
  /// - 桌宠 / 仅托盘模式：直接隐藏至系统托盘，不再弹出灵动岛。
  Future<void> handleMainCloseRequested() async {
    if (_disposed) return;
    final settings = _ref.read(settingsProvider);
    if (settings.desktopPresenterMode == DesktopPresenterMode.island) {
      await _ref.read(islandControllerProvider.notifier).onMainCloseRequested();
      return;
    }
    await QingyaWindowController.instance.hideToBackground(preferIsland: false);
  }

  /// 当桌宠刚刚安装完成或设置中更改了连接参数时，重新激活并同步当前状态。
  Future<void> refreshPetConnection() async {
    if (_disposed) return;
    final settings = _ref.read(settingsProvider);
    if (settings.desktopPresenterMode != DesktopPresenterMode.dshPet) return;
    final petSink = _petSink;
    if (petSink == null) return;
    _petSinkActive = true;
    await petSink.onActivate();
    await petSink.onSnapshot(state);
  }

  Future<bool> sendPetTestBubble() async {
    final sink = dshPetSink;
    if (sink == null) return false;
    return sink.sendTestBubble();
  }

  Future<LocalWebhookSendResult> sendWebhookTest({
    LocalWebhookConfig? overrideConfig,
  }) {
    return _webhookSink.sendTestEvent(
      overrideConfig: overrideConfig,
      snapshot: state,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _usageTimer?.cancel();
    unawaited(_modeSub?.cancel() ?? Future<void>.value());
    unawaited(_webhookSink.dispose());
    if (_petSink != null) {
      unawaited(_petSink!.dispose());
    }
    super.dispose();
  }
}

final desktopPresentationCoordinatorProvider = StateNotifierProvider<
    DesktopPresentationCoordinator, DesktopPresentationSnapshot>((ref) {
  return DesktopPresentationCoordinator(ref);
});
