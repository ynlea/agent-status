import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import '../prefs/settings_store.dart';
import '../repo/live_refresh_coordinator.dart';
import '../repo/sprout_repository.dart';
import '../repo/status_repository.dart';
import 'desktop_platform.dart';
import 'island_models.dart';
import 'window_controller.dart';

/// 原生灵动岛点击某条会话后请求打开的会话定位。
class IslandOpenSessionRequest {
  const IslandOpenSessionRequest({
    required this.machineId,
    required this.agent,
    required this.sessionId,
  });

  final String machineId;
  final String agent;
  final String sessionId;
}

/// 桌面灵动岛状态与原生通道同步控制器。
///
/// 负责会话过滤、通知队列去重、嫩芽成长快照与用量定时同步，并将最新展示状态
/// 推送给独立的 Win32 分层透明原生灵动岛窗口（`qingya/island`），不再干涉主窗
/// 尺寸、样式或组件树挂载。
class IslandController extends StateNotifier<IslandViewModel> {
  IslandController(this._ref) : super(const IslandViewModel()) {
    if (!isQingyaDesktop) return;
    final initialSettings = _ref.read(settingsProvider);
    _lastNotifyChannel = initialSettings.desktopNotifyChannel;
    _reducedMotion = initialSettings.reducedMotion;
    QingyaWindowController.instance
        .setIslandPreferred(initialSettings.islandEnabled);
    _bindNativeChannel();

    _ref.listen<StatusSnapshot>(statusRepositoryProvider, (prev, next) {
      if (_disposed) return;
      _recompute(
        previousSessions: prev?.sessions ?? _lastAllSessions,
        nudge: true,
      );
    });
    _ref.listen<UsageUpdateSignal>(usageUpdateSignalProvider, (prev, next) {
      if (_disposed) return;
      if (prev?.seq != next.seq && next.seq > 0) {
        _scheduleTokensRefresh();
      }
    });
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (_disposed) return;
      if (prev?.endpointKey != next.endpointKey) {
        _todayTokens = 0;
        _todayCostUsd = null;
        _todayEvents = 0;
        _suppressAnnouncements(seedBaseline: true);
        _recompute(previousSessions: const [], nudge: false);
        unawaited(_refreshTodayTokens());
      }
    });
    _ref.listen<AppSettings>(settingsProvider, (prev, next) {
      if (_disposed) return;
      if (prev?.islandEnabled != next.islandEnabled) {
        QingyaWindowController.instance.setIslandPreferred(next.islandEnabled);
      }
      if (_lastNotifyChannel != next.desktopNotifyChannel) {
        _lastNotifyChannel = next.desktopNotifyChannel;
        _suppressAnnouncements(seedBaseline: true);
      }
      if (prev?.reducedMotion != next.reducedMotion) {
        _reducedMotion = next.reducedMotion;
        unawaited(_pushNativeSnapshot());
      }
      final islandToggledOn = prev?.islandEnabled == false && next.islandEnabled;
      final islandRelevant = prev == null ||
          prev.islandEnabled != next.islandEnabled ||
          prev.islandSproutEnabled != next.islandSproutEnabled ||
          prev.desktopNotifyChannel != next.desktopNotifyChannel ||
          prev.notifyEnabled != next.notifyEnabled ||
          prev.notifyConfirm != next.notifyConfirm ||
          prev.notifyWorking != next.notifyWorking ||
          prev.notifyDone != next.notifyDone ||
          prev.notifyConfirmLevel != next.notifyConfirmLevel ||
          prev.notifyWorkingLevel != next.notifyWorkingLevel ||
          prev.notifyDoneLevel != next.notifyDoneLevel ||
          prev.notifyMutedMachines != next.notifyMutedMachines ||
          prev.notifyMutedAgents != next.notifyMutedAgents;
      if (islandRelevant) {
        _recompute(previousSessions: _lastAllSessions, nudge: false);
      }
      if (islandToggledOn) {
        unawaited(_refreshTodayTokens());
      }
    });
    _ref.listen<AsyncValue<SproutGardenSnapshot>>(sproutGardenProvider,
        (_, next) {
      if (_disposed) return;
      final garden = next.valueOrNull;
      if (garden == null) return;
      final nextPot = garden.profile.equippedPot;
      final nextVariety = garden.todaySpecimen?.variety;
      if (_sproutPot != nextPot || _sproutVariety != nextVariety) {
        _sproutPot = nextPot;
        _sproutVariety = nextVariety;
        _recompute(previousSessions: _lastAllSessions, nudge: false);
      }
    });
    _ref.listen<SproutCelebrationEvent?>(sproutCelebrationProvider, (_, next) {
      if (_disposed || next == null) return;
      final settings = _ref.read(settingsProvider);
      if (!settings.islandEnabled ||
          !settings.islandSproutEnabled ||
          settings.desktopNotifyChannel != DesktopNotifyChannel.island) {
        return;
      }
      if (!QingyaWindowController.instance.isBackground) return;
      _announceQueue.add(
        IslandAnnouncement(
          sessionKey: 'sprout:${next.id}',
          state: SessionState.done,
          machineName: '轻芽温室',
          agentLabel: '成长里程碑',
          projectLabel: next.title,
          prompt: next.subtitle,
          line: '${next.title} · ${next.subtitle}',
        ),
      );
      if (!_playingAnnouncement) {
        final snap = _ref.read(statusRepositoryProvider);
        _playNextAnnouncement(_filteredNow(), snap.connected);
      }
    });
    _modeSub = QingyaWindowController.instance.modeStream.listen((mode) {
      if (_disposed) return;
      if (mode == DesktopWindowMode.normal) {
        _suppressAnnouncements(seedBaseline: true);
        unawaited(_pushNativeSnapshot(forceVisible: false));
      } else if (mode == DesktopWindowMode.island) {
        if (_tokensDirtyWhileMainOpen) {
          _tokensDirtyWhileMainOpen = false;
          unawaited(_refreshTodayTokens());
        }
        unawaited(_pushNativeSnapshot(forceVisible: true));
        if (!_playingAnnouncement && _announceQueue.isNotEmpty) {
          final snap = _ref.read(statusRepositoryProvider);
          _playNextAnnouncement(_filteredNow(), snap.connected);
        }
      } else {
        unawaited(_pushNativeSnapshot(forceVisible: false));
      }
    });
    _recompute(previousSessions: const [], nudge: false);
    unawaited(_refreshTodayTokens());
    _usageTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) {
        if (!QingyaWindowController.instance.isBackground) return;
        unawaited(_refreshTodayTokens());
      },
    );
  }

  static const MethodChannel _islandChannel = MethodChannel('qingya/island');

  final Ref _ref;
  List<Session> _lastAllSessions = const [];
  final Queue<IslandAnnouncement> _announceQueue = Queue();
  final LiveRefreshGate _tokensGate = LiveRefreshGate(
    debounce: const Duration(seconds: 2),
    minInterval: const Duration(seconds: 8),
  );
  final _openSessionController =
      StreamController<IslandOpenSessionRequest>.broadcast();

  Timer? _collapseTimer;
  Timer? _usageTimer;
  bool _tokensDirtyWhileMainOpen = false;
  bool _hovering = false;
  bool _playingAnnouncement = false;
  bool _hasSessionBaseline = false;
  bool _reducedMotion = false;
  bool _channelBound = false;
  DesktopNotifyChannel _lastNotifyChannel = DesktopNotifyChannel.island;
  int _announcementSeq = 0;
  String? _activeAnnouncementId;
  int? _todayTokens;
  double? _todayCostUsd;
  int _todayEvents = 0;
  SproutVariety? _sproutVariety;
  SproutPot _sproutPot = SproutPot.terracotta;
  StreamSubscription<DesktopWindowMode>? _modeSub;
  bool _disposed = false;

  Stream<IslandOpenSessionRequest> get openSessionRequests =>
      _openSessionController.stream;

  void setReducedMotion(bool reduced) {
    if (_reducedMotion == reduced) return;
    _reducedMotion = reduced;
    unawaited(_pushNativeSnapshot());
  }

  void _bindNativeChannel() {
    if (_channelBound) return;
    _channelBound = true;
    _islandChannel.setMethodCallHandler(_handleNativeIslandCallback);
  }

  Future<dynamic> _handleNativeIslandCallback(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'onOpenMain':
        unawaited(QingyaWindowController.instance.showMain());
        return true;

      case 'onOpenSession':
        final args = call.arguments as Map<Object?, Object?>?;
        final machineId = '${args?['machineId'] ?? ''}'.trim();
        final agent = '${args?['agent'] ?? ''}'.trim();
        final sessionId = '${args?['sessionId'] ?? ''}'.trim();
        if (machineId.isNotEmpty &&
            agent.isNotEmpty &&
            sessionId.isNotEmpty &&
            !_openSessionController.isClosed) {
          _openSessionController.add(
            IslandOpenSessionRequest(
              machineId: machineId,
              agent: agent,
              sessionId: sessionId,
            ),
          );
        } else {
          unawaited(QingyaWindowController.instance.showMain());
        }
        return true;

      case 'onAnnouncementFinished':
        final args = call.arguments as Map<Object?, Object?>?;
        final dismissed = args?['dismissed'] == true;
        if (dismissed) {
          _dismissAnnouncement();
        } else {
          onAnnouncementFinished();
        }
        return true;

      default:
        return null;
    }
  }

  @visibleForTesting
  Future<dynamic> handleNativeIslandCallbackForTest(MethodCall call) =>
      _handleNativeIslandCallback(call);

  (int, int, int?) _liveStats(StatusSnapshot snapshot) {
    final online = snapshot.machines.where((m) => m.online).length;
    final working = snapshot.sessions
        .where((s) => s.isRoot && s.state == SessionState.working)
        .length;
    final tokens = _todayTokens ??
        snapshot.sessions.fold<int>(
          0,
          (sum, s) => sum + (s.realUsage ?? 0),
        );
    return (online, working, tokens);
  }

  IslandViewModel _vmFrom(
    List<Session> filtered, {
    required IslandPhase phase,
    required bool pinned,
    required bool connected,
    IslandAnnouncement? announcement,
  }) {
    final snapshot = _ref.read(statusRepositoryProvider);
    final settings = _ref.read(settingsProvider);
    final stats = _liveStats(snapshot);
    return IslandViewModel.fromSessions(
      filtered,
      phase: phase,
      pinned: pinned,
      enabled: true,
      announcement: announcement,
      connected: connected,
      onlineMachines: stats.$1,
      workingSessions: stats.$2,
      todayTokens: stats.$3,
      todayCostUsd: _todayCostUsd,
      todayEvents: _todayEvents,
      sproutEnabled: settings.islandSproutEnabled,
      sproutVariety: _sproutVariety,
      sproutPot: _sproutPot,
    );
  }

  bool _allowInIslandList(AppSettings settings, Session s) {
    if (!settings.rawLevelFor(s.state).isEnabled) return false;
    final mid = s.machineId.trim();
    if (mid.isNotEmpty && settings.notifyMutedMachines.contains(mid)) {
      return false;
    }
    final ag = s.agent.trim().toLowerCase();
    if (ag.isNotEmpty &&
        settings.notifyMutedAgents.any((e) => e.trim().toLowerCase() == ag)) {
      return false;
    }
    return true;
  }

  bool _allowIslandAnnouncement(AppSettings settings, Session s) {
    if (settings.desktopNotifyChannel != DesktopNotifyChannel.island) {
      return false;
    }
    final level = settings.effectiveNotificationLevel(
      state: s.state,
      machineId: s.machineId,
      agent: s.agent,
    );
    return level == NotificationLevel.alert;
  }

  List<Session> _filteredNow() {
    final settings = _ref.read(settingsProvider);
    final snapshot = _ref.read(statusRepositoryProvider);
    return IslandViewModel.filterSessions(
      activeSessions: snapshot.activeSessions,
      notifyConfirm: settings.notifyConfirm,
      notifyWorking: settings.notifyWorking,
      notifyDone: settings.notifyDone,
      allowSession: (s) => _allowInIslandList(settings, s),
    );
  }

  void _scheduleTokensRefresh() {
    if (_disposed || !isQingyaDesktop) return;
    _tokensDirtyWhileMainOpen = true;
  }

  Future<void> _refreshTodayTokens() async {
    if (_disposed || !isQingyaDesktop) return;
    final c = _ref.read(activeConnectionProvider);
    if (!c.canRequestApi) return;
    final endpointKey = c.endpointKey;
    if (!_tokensGate.tryBegin()) return;
    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      final now = DateTime.now();
      final from = DateTime(now.year, now.month, now.day);
      final summary = await client.fetchUsageSummary(from: from, to: now);
      if (_disposed ||
          _ref.read(activeConnectionProvider).endpointKey != endpointKey) {
        return;
      }
      final next = summary.metrics.realUsage;
      final nextCost = summary.metrics.estimatedCostUsd;
      final nextEvents = summary.metrics.eventCount;
      if (_todayTokens == next &&
          _todayCostUsd == nextCost &&
          _todayEvents == nextEvents) {
        return;
      }
      _todayTokens = next;
      _todayCostUsd = nextCost;
      _todayEvents = nextEvents;
      if (!_disposed && state.enabled) {
        _recompute(previousSessions: _lastAllSessions, nudge: false);
      }
    } catch (_) {
      // 忽略用量失败，悬停仍可用会话兜底
    } finally {
      _tokensGate.markCompleted(
        onPending: () {
          if (_disposed || !QingyaWindowController.instance.isBackground) {
            return;
          }
          unawaited(_refreshTodayTokens());
        },
      );
    }
  }

  void _recompute({
    required List<Session> previousSessions,
    required bool nudge,
  }) {
    if (_disposed) return;
    final settings = _ref.read(settingsProvider);
    final snapshot = _ref.read(statusRepositoryProvider);
    final enabled = settings.islandEnabled;
    final all = snapshot.sessions;
    final prevSnapshot = previousSessions.isEmpty
        ? List<Session>.of(_lastAllSessions)
        : previousSessions;

    final filtered = IslandViewModel.filterSessions(
      activeSessions: snapshot.activeSessions,
      notifyConfirm: settings.notifyConfirm,
      notifyWorking: settings.notifyWorking,
      notifyDone: settings.notifyDone,
      allowSession: (s) => _allowInIslandList(settings, s),
    );

    if (!enabled) {
      _collapseTimer?.cancel();
      _hovering = false;
      _announceQueue.clear();
      _playingAnnouncement = false;
      _activeAnnouncementId = null;
      _lastAllSessions = all;
      state = const IslandViewModel(enabled: false, phase: IslandPhase.hidden);
      unawaited(_pushNativeSnapshot(forceVisible: false));
      return;
    }

    if (!_hasSessionBaseline) {
      _lastAllSessions = List<Session>.of(all);
      _hasSessionBaseline = true;
      _announceQueue.clear();
      _playingAnnouncement = false;
      _activeAnnouncementId = null;
    } else {
      final announcements = IslandViewModel.diffAnnouncements(
        previous: prevSnapshot,
        next: all,
        notifyConfirm: settings.notifyConfirm,
        notifyWorking: settings.notifyWorking,
        notifyDone: settings.notifyDone,
        allowSession: (s) => _allowIslandAnnouncement(settings, s),
      );

      final inBackground = QingyaWindowController.instance.isBackground;
      if (nudge && inBackground) {
        for (final a in announcements) {
          final exists = _announceQueue.any(
            (e) => e.sessionKey == a.sessionKey && e.state == a.state,
          );
          final samePlaying = state.announcement?.sessionKey == a.sessionKey &&
              state.announcement?.state == a.state;
          if (!exists && !samePlaying) _announceQueue.add(a);
        }
      }
      _lastAllSessions = List<Session>.of(all);
    }

    if (!_playingAnnouncement &&
        _announceQueue.isNotEmpty &&
        QingyaWindowController.instance.isBackground) {
      _playNextAnnouncement(filtered, snapshot.connected);
      return;
    }

    var phase = state.phase;
    if (phase == IslandPhase.hidden) phase = IslandPhase.strip;
    if (_playingAnnouncement && state.announcement != null) {
      phase = IslandPhase.card;
    } else if (state.pinned) {
      phase = IslandPhase.card;
    } else if (_hovering) {
      phase = IslandPhase.hover;
    } else {
      phase = IslandPhase.strip;
    }

    state = _vmFrom(
      filtered,
      phase: phase,
      pinned: state.pinned,
      connected: snapshot.connected,
      announcement: state.announcement,
    );
    unawaited(_pushNativeSnapshot());
  }

  void _playNextAnnouncement(List<Session> filtered, bool connected) {
    if (_disposed || !state.enabled) return;
    if (_announceQueue.isEmpty) {
      _playingAnnouncement = false;
      _activeAnnouncementId = null;
      state = _vmFrom(
        filtered,
        phase: _hovering ? IslandPhase.hover : IslandPhase.strip,
        pinned: false,
        connected: connected,
      );
      unawaited(_pushNativeSnapshot());
      return;
    }
    if (!QingyaWindowController.instance.isBackground) return;

    _playingAnnouncement = true;
    final ann = _announceQueue.removeFirst();
    _announcementSeq++;
    _activeAnnouncementId = '${ann.sessionKey}|${ann.state.name}|$_announcementSeq';

    state = _vmFrom(
      filtered,
      phase: IslandPhase.card,
      pinned: false,
      connected: connected,
      announcement: ann,
    );
    unawaited(_pushNativeSnapshot(forceVisible: true));

    // 兜底计时器：若原生窗口未响应完成事件（如单测环境），超时自动推进队列。
    _collapseTimer?.cancel();
    _collapseTimer = Timer(
      const Duration(seconds: kIslandAnnounceSeconds + 1),
      onAnnouncementFinished,
    );
  }

  void _suppressAnnouncements({required bool seedBaseline}) {
    if (_disposed) return;
    _collapseTimer?.cancel();
    _announceQueue.clear();
    _playingAnnouncement = false;
    _activeAnnouncementId = null;
    if (state.announcement != null || state.phase == IslandPhase.card) {
      if (state.enabled && !state.pinned) {
        state = _vmFrom(
          _filteredNow(),
          phase: IslandPhase.strip,
          pinned: false,
          connected: state.connected,
        );
      } else if (state.enabled) {
        state = state.copyWith(clearAnnouncement: true);
      }
    }
    if (seedBaseline) {
      final all = _ref.read(statusRepositoryProvider).sessions;
      _lastAllSessions = List<Session>.of(all);
      _hasSessionBaseline = true;
    }
  }

  void onAnnouncementFinished() {
    if (_disposed || !state.enabled) return;
    _collapseTimer?.cancel();
    final snapshot = _ref.read(statusRepositoryProvider);
    final filtered = _filteredNow();
    if (_announceQueue.isNotEmpty) {
      _playNextAnnouncement(filtered, snapshot.connected);
      return;
    }
    _playingAnnouncement = false;
    _activeAnnouncementId = null;
    state = _vmFrom(
      filtered,
      phase: _hovering ? IslandPhase.hover : IslandPhase.strip,
      pinned: false,
      connected: snapshot.connected,
    );
    unawaited(_pushNativeSnapshot());
  }

  void _dismissAnnouncement() {
    if (_disposed) return;
    _collapseTimer?.cancel();
    _announceQueue.clear();
    _playingAnnouncement = false;
    _activeAnnouncementId = null;
    state = _vmFrom(
      _filteredNow(),
      phase: _hovering ? IslandPhase.hover : IslandPhase.strip,
      pinned: false,
      connected: state.connected,
    );
    unawaited(_pushNativeSnapshot());
  }

  void _resetIslandPresentation() {
    if (_disposed) return;
    _collapseTimer?.cancel();
    _hovering = false;
    _suppressAnnouncements(seedBaseline: true);
    if (!state.enabled) return;
    state = _vmFrom(
      _filteredNow(),
      phase: IslandPhase.strip,
      pinned: false,
      connected: state.connected,
    );
  }

  void onHoverEnter() {
    if (_disposed || !state.enabled || _playingAnnouncement) return;
    _hovering = true;
    if (state.pinned) return;
    state = _vmFrom(
      _filteredNow(),
      phase: IslandPhase.hover,
      pinned: false,
      connected: state.connected,
    );
  }

  void onHoverExit() {
    if (_disposed || !state.enabled || _playingAnnouncement) return;
    _hovering = false;
    if (state.pinned) return;
    state = _vmFrom(
      _filteredNow(),
      phase: IslandPhase.strip,
      pinned: false,
      connected: state.connected,
    );
  }

  void onTap() {
    if (_disposed || !state.enabled) return;
    if (_playingAnnouncement || state.hasAnnouncement) {
      _dismissAnnouncement();
      return;
    }
    final nextPinned = !state.pinned;
    state = _vmFrom(
      _filteredNow(),
      phase: nextPinned ? IslandPhase.card : IslandPhase.hover,
      pinned: nextPinned,
      connected: state.connected,
    );
  }

  void collapse() {
    if (_disposed) return;
    if (!state.enabled) return;
    if (_playingAnnouncement || state.hasAnnouncement) {
      _dismissAnnouncement();
      return;
    }
    _hovering = false;
    state = _vmFrom(
      _filteredNow(),
      phase: IslandPhase.strip,
      pinned: false,
      connected: state.connected,
    );
  }

  void expand() => onTap();

  /// 主窗点击关闭按钮时：先重置岛形态与基线，再将主窗隐入后台，由原生层淡入独立灵动岛。
  Future<void> onMainCloseRequested({
    int? expectedShowSeq,
    bool keepTaskbar = false,
  }) async {
    if (_disposed) return;
    final wc = QingyaWindowController.instance;
    final closeShowSeq = expectedShowSeq ?? wc.showIntentSeq;
    if (wc.showIntentSeq != closeShowSeq) return;
    final settings = _ref.read(settingsProvider);
    final preferIsland = settings.islandEnabled;
    if (preferIsland) {
      _resetIslandPresentation();
      await _invokeNativeResetPresentation();
      await _pushNativeSnapshot(forceVisible: false);
    }
    await wc.hideToBackground(
      preferIsland: preferIsland,
      expectedShowSeq: closeShowSeq,
      keepTaskbar: keepTaskbar,
    );
    if (_disposed || wc.showIntentSeq != closeShowSeq) return;
    if (preferIsland && wc.mode == DesktopWindowMode.island) {
      await _pushNativeSnapshot(forceVisible: true);
    }
  }

  Map<String, Object?> _buildNativePayload({bool? forceVisible}) {
    final vm = state;
    final wc = QingyaWindowController.instance;
    final growth = vm.sproutGrowth;
    final stageTag = growth.isMaxStage && growth.variety != null
        ? 'Lv.${growth.stage.level} ${growth.variety!.labelZh}'
        : growth.stage.shortTag;
    final costText =
        vm.todayCostUsd == null ? '' : formatUsd(vm.todayCostUsd);
    final visible = forceVisible ??
        (vm.enabled && wc.mode == DesktopWindowMode.island && wc.isBackgroundDesired);

    final ann = vm.announcement;
    Map<String, Object>? annMap;
    if (ann != null && ann.line.trim().isNotEmpty) {
      annMap = <String, Object>{
        'id': _activeAnnouncementId ?? '${ann.sessionKey}|${ann.state.name}',
        'sessionKey': ann.sessionKey,
        'state': ann.state.name,
        'stateLabel': ann.state.labelZh,
        'machineName': ann.machineName,
        'agentSlug': ann.agentSlug,
        'agentShortCode': agentShortCode(ann.agentSlug),
        'agentLabel': ann.agentLabel,
        'projectLabel': ann.projectLabel,
        'prompt': ann.prompt,
        'durationSeconds': kIslandAnnounceSeconds,
      };
    }

    final sessionList = <Map<String, Object>>[
      for (final s in vm.sessions.take(8))
        () {
          final a = IslandAnnouncement.fromSession(s);
          return <String, Object>{
            'machineId': s.machineId,
            'machineName': a.machineName,
            'agent': s.agent,
            'agentShortCode': agentShortCode(s.agent),
            'agentLabel': a.agentLabel,
            'sessionId': s.sessionId,
            'projectLabel': a.projectLabel,
            'state': s.state.name,
            'stateLabel': s.state.labelZh,
            'prompt': a.prompt,
            'durationText': formatDurationShort(s.startedAt),
          };
        }(),
    ];

    final sproutAssetFile = growth.isMaxStage && growth.variety != null
        ? growth.variety!.assetFileName
        : growth.stage.assetFileName;

    return <String, Object?>{
      'enabled': vm.enabled,
      'visible': visible,
      'reducedMotion': _reducedMotion,
      'connected': vm.connected,
      'onlineMachines': vm.onlineMachines,
      'workingSessions': vm.workingSessions,
      'confirmCount': vm.confirmCount,
      'workingCount': vm.workingCount,
      'doneCount': vm.doneCount,
      'todayTokensText': IslandViewModel.formatLiveTokens(vm.todayTokens),
      'todayCostText': costText,
      'sproutEnabled': vm.sproutEnabled,
      'sproutStage': growth.stage.slug,
      'sproutStageLevel': growth.stage.level,
      'sproutStageTag': stageTag,
      'sproutHintText': growth.hintText,
      'sproutProgress': growth.stageProgress,
      'sproutAssetFile': sproutAssetFile,
      'sproutMood': growth.mood.name,
      'sproutPot': growth.equippedPot.name,
      if (annMap != null) 'announcement': annMap,
      'sessions': sessionList,
    };
  }

  Future<void> _pushNativeSnapshot({bool? forceVisible}) async {
    if (_disposed || !isQingyaDesktop) return;
    try {
      await _islandChannel.invokeMethod<bool>(
        'updateState',
        _buildNativePayload(forceVisible: forceVisible),
      );
    } catch (_) {
      // 非原生测试环境静默忽略
    }
  }

  Future<void> _invokeNativeResetPresentation() async {
    if (_disposed || !isQingyaDesktop) return;
    try {
      await _islandChannel.invokeMethod<bool>('resetPresentation');
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _tokensGate.dispose();
    _collapseTimer?.cancel();
    _usageTimer?.cancel();
    _announceQueue.clear();
    _playingAnnouncement = false;
    if (_channelBound) {
      _islandChannel.setMethodCallHandler(null);
      _channelBound = false;
    }
    unawaited(_modeSub?.cancel() ?? Future.value());
    unawaited(_openSessionController.close());
    super.dispose();
  }
}

final islandControllerProvider =
    StateNotifierProvider<IslandController, IslandViewModel>((ref) {
  return IslandController(ref);
});
