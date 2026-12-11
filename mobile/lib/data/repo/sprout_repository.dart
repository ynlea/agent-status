import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
import '../prefs/settings_store.dart';
import 'live_refresh_coordinator.dart';
import 'status_repository.dart';
import 'usage_repository.dart';

/// 轻芽进阶 / 新品种 / 新徽章轻播报事件。
enum SproutCelebrationKind {
  stageUp,
  varietyUnlocked,
  badgeUnlocked,
}

class SproutCelebrationEvent {
  const SproutCelebrationEvent({
    required this.id,
    required this.kind,
    required this.title,
    required this.subtitle,
    this.stage,
    this.variety,
    this.badge,
  });

  final String id;
  final SproutCelebrationKind kind;
  final String title;
  final String subtitle;
  final SproutStage? stage;
  final SproutVariety? variety;
  final SproutBadgeKind? badge;
}

/// 全局轻播报流：由总览页与桌面灵动岛订阅展示，同一里程碑仅播报一次。
final sproutCelebrationProvider =
    StateProvider<SproutCelebrationEvent?>((ref) => null);

final sproutGardenProvider = StateNotifierProvider<SproutGardenNotifier,
    AsyncValue<SproutGardenSnapshot>>((ref) {
  final notifier = SproutGardenNotifier(ref);
  ref.listen<AppSettings>(settingsProvider, (prev, next) {
    if (prev?.islandSproutEnabled != next.islandSproutEnabled) {
      if (!next.islandSproutEnabled) {
        ref.read(sproutCelebrationProvider.notifier).state = null;
        return;
      }
      unawaited(notifier.refresh(silent: true));
    }
  });
  ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
    if (prev?.endpointKey != next.endpointKey) {
      notifier.onConnectionChanged();
      if (ref.read(settingsProvider).islandSproutEnabled) {
        unawaited(notifier.refresh(silent: false));
      }
    }
  });
  ref.listen<UsageUpdateSignal>(usageUpdateSignalProvider, (prev, next) {
    if (!ref.read(settingsProvider).islandSproutEnabled) return;
    if (prev?.seq != next.seq && next.seq > 0) {
      notifier.onUsageUpdated();
    }
  });
  return notifier;
});

class SproutGardenNotifier
    extends StateNotifier<AsyncValue<SproutGardenSnapshot>> {
  SproutGardenNotifier(
    this._ref, {
    RestClient Function(String baseUrl, String apiKey)? clientFactory,
    Duration liveDebounce = const Duration(milliseconds: 2500),
    Duration? visibleMinInterval,
    Duration? hiddenMinInterval,
  })  : _clientFactory = clientFactory ?? _defaultRestClient,
        _visibleMinInterval = visibleMinInterval ??
            (liveDebounce < const Duration(milliseconds: 250)
                ? liveDebounce
                : const Duration(seconds: 20)),
        _hiddenMinInterval = hiddenMinInterval ??
            (liveDebounce < const Duration(milliseconds: 250)
                ? liveDebounce
                : const Duration(seconds: 45)),
        _liveGate = LiveRefreshGate(
          debounce: liveDebounce,
          minInterval: visibleMinInterval ??
              (liveDebounce < const Duration(milliseconds: 250)
                  ? liveDebounce
                  : const Duration(seconds: 20)),
        ),
        super(const AsyncValue.loading()) {
    unawaited(refresh(silent: false));
  }

  static RestClient _defaultRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  final Ref _ref;
  final RestClient Function(String baseUrl, String apiKey) _clientFactory;
  final Duration _visibleMinInterval;
  final Duration _hiddenMinInterval;
  final LiveRefreshGate _liveGate;

  static const _kWatermarkDay = 'sprout_celebrated_day_v2';
  static const _kWatermarkStage = 'sprout_celebrated_stage_v2';
  static const _kKnownVarieties = 'sprout_known_varieties_v2';
  static const _kKnownBadges = 'sprout_known_badges_v2';
  static const _kInitialized = 'sprout_celebration_seeded_v2';
  static const _kLocalSinceDayV2 = 'sprout_local_since_day_v2';
  static const _kLocalDrawsV2 = 'sprout_local_draws_v2';
  static const _kLocalDrawsV3 = 'sprout_local_draws_v3';

  int _reqSeq = 0;
  bool _fetching = false;
  bool _pageVisible = false;
  bool _dirtyWhileHidden = false;
  SproutGardenSnapshot? _demoCache;
  SproutGardenSnapshot? _rawV1Base;
  final Map<String, List<SproutDayDraw>> _demoDraws = {};

  Duration get _currentCooldown =>
      _pageVisible ? _visibleMinInterval : _hiddenMinInterval;

  @override
  void dispose() {
    _liveGate.dispose();
    UiInteractionGate.instance.cancelPending('sprout_silent');
    super.dispose();
  }

  /// 同步温室页可见状态：仅进入温室页且期间有新用量时按需补刷一次，平时不因实时推送频繁重拉 90 天快照。
  void setPageVisible(bool visible) {
    if (_pageVisible == visible) return;
    _pageVisible = visible;
    if (!visible) {
      _liveGate.cancelPending();
      return;
    }
    if (_dirtyWhileHidden && !_fetching) {
      _dirtyWhileHidden = false;
      _liveGate.cancelPending();
      unawaited(refresh(silent: true));
    }
  }

  /// 连接模式或端点切换时重置温室内存缓存并递增序号，避免旧连接在途响应覆盖新模式。
  void onConnectionChanged() {
    _reqSeq++;
    _fetching = false;
    _liveGate.cancelPending();
    UiInteractionGate.instance.cancelPending('sprout_silent');
    _dirtyWhileHidden = false;
    _rawV1Base = null;
    state = const AsyncValue.loading();
  }

  /// 接收用量推送：仅记脏待进入温室或手动刷新时同步，避免高频用量推送在后台持续拉取 90 天温室数据。
  void onUsageUpdated() {
    final settings = _ref.read(settingsProvider);
    final conn = _ref.read(activeConnectionProvider);
    if (!settings.islandSproutEnabled || !conn.canRequestApi) {
      return;
    }
    _dirtyWhileHidden = true;
  }

  int? _currentLiveTodayScore() {
    final status = _ref.read(statusRepositoryProvider);
    final todayMetrics =
        _ref.read(todayOverviewUsageProvider).valueOrNull?.summary.metrics;
    if (todayMetrics == null && status.sessions.isEmpty) return null;
    final active = status.activeSessions;
    final confirmCount =
        active.where((s) => s.state == SessionState.confirm).length;
    final workingCount =
        active.where((s) => s.state == SessionState.working).length;
    final doneCount = active.where((s) => s.state == SessionState.done).length;
    final tokens = todayMetrics?.realUsage ??
        status.sessions.fold<int>(0, (sum, s) => sum + (s.realUsage ?? 0));
    final g = SproutGrowthState.compute(
      connected: status.connected,
      confirmCount: confirmCount,
      workingCount: workingCount,
      doneCount: doneCount,
      todayTokens: tokens,
      todayEvents: todayMetrics?.eventCount ?? 0,
      todayMetrics: todayMetrics,
    );
    return g.score;
  }

  Future<SproutGardenSnapshot> _adaptLegacyServerSnapshot(
    SproutGardenSnapshot raw,
  ) async {
    _rawV1Base = raw;
    final prefs = await SharedPreferences.getInstance();
    var sinceDay = (prefs.getString(_kLocalSinceDayV2) ?? '').trim();
    if (sinceDay.isEmpty) {
      sinceDay = raw.today;
      await prefs.setString(_kLocalSinceDayV2, sinceDay);
    }
    final draws = _decodeDraws(
      prefs.getString(_kLocalDrawsV3) ?? prefs.getString(_kLocalDrawsV2),
    );
    final evaluated = evaluateLocalLotteryEpoch(
      raw,
      sinceDay: sinceDay,
      existingDraws: draws,
      liveTodayScore: _currentLiveTodayScore(),
    );
    if (evaluated.autoSettled.isNotEmpty) {
      for (final d in evaluated.autoSettled) {
        (draws[d.day] ??= <SproutDayDraw>[]).add(d);
      }
      await prefs.setString(_kLocalDrawsV3, _encodeDraws(draws));
    }
    return evaluated.garden;
  }

  Map<String, List<SproutDayDraw>> _decodeDraws(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) return {};
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is Map<String, dynamic>) {
        final out = <String, List<SproutDayDraw>>{};
        decoded.forEach((k, v) {
          if (v is List) {
            final list = <SproutDayDraw>[];
            for (final item in v) {
              if (item is Map<String, dynamic>) {
                list.add(SproutDayDraw.fromJson(item));
              } else if (item is Map) {
                list.add(SproutDayDraw.fromJson(item.cast<String, dynamic>()));
              }
            }
            if (list.isNotEmpty) out[k] = list;
          } else if (v is Map<String, dynamic>) {
            out[k] = [SproutDayDraw.fromJson(v)];
          } else if (v is Map) {
            out[k] = [SproutDayDraw.fromJson(v.cast<String, dynamic>())];
          }
        });
        return out;
      }
    } catch (_) {}
    return {};
  }

  String _encodeDraws(Map<String, List<SproutDayDraw>> draws) {
    return jsonEncode({
      for (final e in draws.entries)
        e.key: [for (final d in e.value) d.toJson()],
    });
  }

  Future<void> refresh({bool silent = false}) async {
    final settings = _ref.read(settingsProvider);
    final conn = _ref.read(activeConnectionProvider);
    final endpointKey = conn.endpointKey;
    if (conn.isLocalMode && !conn.canRequestApi) {
      _reqSeq++;
      _fetching = false;
      if (conn.isStarting) {
        state = const AsyncValue.loading();
      } else if ((conn.error ?? '').trim().isNotEmpty) {
        state = AsyncValue.error(StateError(conn.error!), StackTrace.current);
      }
      return;
    }
    if (conn.demoMode || !conn.canRequestApi) {
      _reqSeq++;
      _fetching = false;
      final base = _demoCache ?? buildDemoSproutGarden();
      final evaluated = evaluateLocalLotteryEpoch(
        base,
        sinceDay: base.profile.sinceDay.isNotEmpty
            ? base.profile.sinceDay
            : base.today,
        existingDraws: _demoDraws,
      );
      _demoCache = evaluated.garden;
      state = AsyncValue.data(_demoCache!);
      return;
    }

    var acquiredSilentGate = false;
    if (silent) {
      if (_fetching || !_liveGate.tryBegin()) {
        return;
      }
      acquiredSilentGate = true;
    } else {
      if (_fetching) return;
      _liveGate.cancelPending();
      UiInteractionGate.instance.cancelPending('sprout_silent');
    }

    final seq = ++_reqSeq;
    _fetching = true;
    _dirtyWhileHidden = false;
    if (!silent && !state.hasValue) {
      state = const AsyncValue.loading();
    }
    try {
      final client = _clientFactory(conn.baseUrl, conn.apiKey);
      var snap = await client.fetchSproutGarden(days: 90);
      if (!mounted ||
          seq != _reqSeq ||
          _ref.read(activeConnectionProvider).endpointKey != endpointKey) {
        return;
      }
      if (snap.lottery.version < 2) {
        snap = await _adaptLegacyServerSnapshot(snap);
      } else {
        _rawV1Base = null;
      }
      if (!mounted ||
          seq != _reqSeq ||
          _ref.read(activeConnectionProvider).endpointKey != endpointKey) {
        return;
      }
      if (silent) {
        if (!_sameSproutGardenSnapshot(state.valueOrNull, snap)) {
          UiInteractionGate.instance.runWhenIdle('sprout_silent', () {
            if (!mounted || seq != _reqSeq) return;
            state = AsyncValue.data(snap);
          });
        }
      } else {
        state = AsyncValue.data(snap);
      }
      if (settings.islandSproutEnabled) {
        unawaited(_detectCelebrations(snap));
      }
    } catch (e, st) {
      if (!mounted || seq != _reqSeq) return;
      if (!state.hasValue) {
        state = AsyncValue.error(e, st);
      }
    } finally {
      if (seq == _reqSeq) {
        _fetching = false;
      }
      if (acquiredSilentGate) {
        _liveGate.markCompleted(
          onPending: () {
            if (!mounted || seq != _reqSeq) return;
            unawaited(refresh(silent: true));
          },
          minIntervalOverride: _currentCooldown,
        );
      } else if (seq == _reqSeq) {
        _liveGate.markExternalRefreshCompleted();
      }
    }
  }

  /// 抽取今日花朵（满 150 / 500 / 1200 分每日最多 3 抽，15 抽典藏保底必出传说）。
  Future<SproutDrawResult> drawToday() async {
    final cur = state.valueOrNull;
    if (cur == null) {
      throw StateError('温室数据尚未就绪');
    }
    final settings = _ref.read(settingsProvider);
    final conn = _ref.read(activeConnectionProvider);
    if (conn.isLocalMode && !conn.canRequestApi) {
      throw StateError('本地服务尚未就绪');
    }
    if (conn.demoMode || !conn.canRequestApi) {
      final res = _drawInMemory(
        base: _demoCache ?? cur,
        sinceDay: cur.profile.sinceDay.isNotEmpty
            ? cur.profile.sinceDay
            : cur.today,
        draws: _demoDraws,
      );
      _demoCache = res.garden;
      state = AsyncValue.data(res.garden);
      if (settings.islandSproutEnabled) {
        unawaited(_detectCelebrations(res.garden));
      }
      return res;
    }

    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
      );
      final res = await client.drawTodaySprout();
      if (mounted) {
        state = AsyncValue.data(res.garden);
        if (settings.islandSproutEnabled) {
          unawaited(_detectCelebrations(res.garden));
        }
      }
      return res;
    } on RestException catch (e) {
      // 兼容尚未升级至 v3 接口的远端服务端：本地持久化多抽与 15 抽保底
      if (e.statusCode != 404 && e.statusCode != 405) rethrow;
      final prefs = await SharedPreferences.getInstance();
      var sinceDay = (prefs.getString(_kLocalSinceDayV2) ?? '').trim();
      if (sinceDay.isEmpty) {
        sinceDay = cur.today;
        await prefs.setString(_kLocalSinceDayV2, sinceDay);
      }
      final draws = _decodeDraws(
        prefs.getString(_kLocalDrawsV3) ?? prefs.getString(_kLocalDrawsV2),
      );
      final res = _drawInMemory(
        base: _rawV1Base ?? cur,
        sinceDay: sinceDay,
        draws: draws,
        liveTodayScore: _currentLiveTodayScore(),
      );
      await prefs.setString(_kLocalDrawsV3, _encodeDraws(draws));
      if (mounted) {
        state = AsyncValue.data(res.garden);
        if (settings.islandSproutEnabled) {
          unawaited(_detectCelebrations(res.garden));
        }
      }
      return res;
    }
  }

  SproutDrawResult _drawInMemory({
    required SproutGardenSnapshot base,
    required String sinceDay,
    required Map<String, List<SproutDayDraw>> draws,
    int? liveTodayScore,
  }) {
    final before = evaluateLocalLotteryEpoch(
      base,
      sinceDay: sinceDay,
      existingDraws: draws,
      liveTodayScore: liveTodayScore,
    );
    for (final d in before.autoSettled) {
      (draws[d.day] ??= <SproutDayDraw>[]).add(d);
    }
    final lot = before.garden.lottery;
    final todayScore = before.garden.todaySpecimen?.score ?? 0;
    if (lot.todayDrawsRemaining <= 0) {
      if (lot.todayDrawsUsed >= lot.maxDrawsPerDay) {
        throw StateError('今日 ${lot.maxDrawsPerDay} 次抽花机会已全部用完');
      }
      final nextSlot = lot.todayDrawsUsed + 1;
      final needScore = sproutThresholdForSlot(nextSlot);
      throw StateError('今日成长分尚未达到第 $nextSlot 抽门槛 $needScore 分（当前 $todayScore 分）');
    }
    final nextSlot = lot.todayDrawsUsed + 1;
    final rng = math.Random();
    final picked = drawLotteryVariety(
      pityCount: before.pityBeforeNext,
      unlocked: before.unlockedBeforeNext,
      recentVarieties: before.recentBeforeNext,
      sameDayUsed: before.sameDayBeforeNext,
      affinityTraits: before.garden.todaySpecimen?.traits ?? const [],
      drawSlot: nextSlot,
      nextUnitRandom: rng.nextDouble,
    );
    final isNew = !before.unlockedBeforeNext.contains(picked.variety);
    (draws[base.today] ??= <SproutDayDraw>[]).add(
      SproutDayDraw(
        day: base.today,
        slot: nextSlot,
        variety: picked.variety,
        isPity: picked.isPity,
        drawnAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    final after = evaluateLocalLotteryEpoch(
      base,
      sinceDay: sinceDay,
      existingDraws: draws,
      liveTodayScore: liveTodayScore,
    );
    return SproutDrawResult(
      day: base.today,
      drawSlot: nextSlot,
      bonusMultiplier: sproutDrawBonusMultiplier(nextSlot),
      drawsUsedToday: after.garden.lottery.todayDrawsUsed,
      drawsUnlockedToday: after.garden.lottery.todayDrawsUnlocked,
      maxDrawsPerDay: after.garden.lottery.maxDrawsPerDay,
      variety: picked.variety,
      isNewVariety: isNew,
      isPity: picked.isPity,
      pityCount: after.garden.lottery.pityCount,
      pityTarget: after.garden.lottery.pityTarget,
      garden: after.garden,
    );
  }

  /// 切换装备花盆（乐观更新 + 双端同步服务端，失败自动回滚）。
  Future<void> equipPot(SproutPot pot) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final conn = _ref.read(activeConnectionProvider);
    final optimistic = cur.withProfile(
      cur.profile.copyWith(equippedPot: pot, updatedAt: DateTime.now()),
    );
    state = AsyncValue.data(optimistic);
    if (conn.demoMode || !conn.canRequestApi) {
      if (!conn.isLocalMode) _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
      );
      final saved = await client.updateSproutProfile(equippedPot: pot.slug);
      if (!mounted) return;
      _rawV1Base = _rawV1Base?.withProfile(saved);
      state = AsyncValue.data(cur.withProfile(saved));
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(cur);
      rethrow;
    }
  }

  /// 设置或取消个人展示角标徽章（双端同步）。
  Future<void> setFeaturedBadge(SproutBadgeKind? badge) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final conn = _ref.read(activeConnectionProvider);
    final optimistic = cur.withProfile(
      badge == null
          ? cur.profile.copyWith(clearBadge: true, updatedAt: DateTime.now())
          : cur.profile.copyWith(
              featuredBadge: badge,
              updatedAt: DateTime.now(),
            ),
    );
    state = AsyncValue.data(optimistic);
    if (conn.demoMode || !conn.canRequestApi) {
      if (!conn.isLocalMode) _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
      );
      final saved = await client.updateSproutProfile(
        featuredBadge: badge?.slug ?? '',
      );
      if (!mounted) return;
      _rawV1Base = _rawV1Base?.withProfile(saved);
      state = AsyncValue.data(cur.withProfile(saved));
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(cur);
      rethrow;
    }
  }

  /// 更新精选陈列架槽位配置（自由排序 + 每盆独立花器，支持乐观更新与双端同步）。
  Future<void> updateShowcaseSlots(List<SproutShowcaseSlot> slots) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final clamped = List<SproutShowcaseSlot>.unmodifiable(
      slots.take(kSproutMaxShowcaseSlots),
    );
    final conn = _ref.read(activeConnectionProvider);
    final optimistic = cur.withProfile(
      cur.profile.copyWith(
        showcaseSlots: clamped,
        updatedAt: DateTime.now(),
      ),
    );
    state = AsyncValue.data(optimistic);
    if (conn.demoMode || !conn.canRequestApi) {
      if (!conn.isLocalMode) _demoCache = optimistic;
      return;
    }
    try {
      final client = _clientFactory(conn.baseUrl, conn.apiKey);
      final saved = await client.updateSproutProfile(showcaseSlots: clamped);
      if (!mounted) return;
      _rawV1Base = _rawV1Base?.withProfile(saved);
      state = AsyncValue.data(cur.withProfile(saved));
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(cur);
      rethrow;
    }
  }

  /// 保存某一天的开发手记（双端同步）。
  Future<void> saveDayNote(String day, String note) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final trimmed = note.trim();
    final conn = _ref.read(activeConnectionProvider);
    final optimistic = cur.withDayUpdated(day, note: trimmed);
    state = AsyncValue.data(optimistic);
    if (conn.demoMode || !conn.canRequestApi) {
      if (!conn.isLocalMode) _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
      );
      final saved = await client.upsertSproutDayNote(day, note: trimmed);
      if (!mounted) return;
      _rawV1Base = _rawV1Base?.withDayUpdated(
        saved.day,
        note: saved.note,
        harvestedAt: saved.harvestedAt,
        pinned: saved.pinned,
      );
      state = AsyncValue.data(
        cur.withDayUpdated(
          saved.day,
          note: saved.note,
          harvestedAt: saved.harvestedAt,
          pinned: saved.pinned,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(cur);
      rethrow;
    }
  }

  /// 采撷当日满级标本入册（写入采撷时间，支持双端同步）。
  Future<void> harvestDay(String day) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final conn = _ref.read(activeConnectionProvider);
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final optimistic = cur.withDayUpdated(day, harvestedAt: nowIso);
    state = AsyncValue.data(optimistic);
    if (conn.demoMode || !conn.canRequestApi) {
      if (!conn.isLocalMode) _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
      );
      final saved = await client.upsertSproutDayNote(day, harvest: true);
      if (!mounted) return;
      _rawV1Base = _rawV1Base?.withDayUpdated(
        saved.day,
        note: saved.note,
        harvestedAt: saved.harvestedAt,
        pinned: saved.pinned,
      );
      state = AsyncValue.data(
        cur.withDayUpdated(
          saved.day,
          note: saved.note,
          harvestedAt: saved.harvestedAt,
          pinned: saved.pinned,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(cur);
      rethrow;
    }
  }

  /// 切换某株开花标本在精选花架上的置顶状态（双端同步）。
  Future<void> togglePinDay(String day, bool pinned) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final conn = _ref.read(activeConnectionProvider);
    final optimistic = cur.withDayUpdated(day, pinned: pinned);
    state = AsyncValue.data(optimistic);
    if (conn.demoMode || !conn.canRequestApi) {
      if (!conn.isLocalMode) _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: conn.baseUrl,
        apiKey: conn.apiKey,
      );
      final saved = await client.upsertSproutDayNote(day, pinned: pinned);
      if (!mounted) return;
      _rawV1Base = _rawV1Base?.withDayUpdated(
        saved.day,
        note: saved.note,
        harvestedAt: saved.harvestedAt,
        pinned: saved.pinned,
      );
      state = AsyncValue.data(
        cur.withDayUpdated(
          saved.day,
          note: saved.note,
          harvestedAt: saved.harvestedAt,
          pinned: saved.pinned,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      state = AsyncValue.data(cur);
      rethrow;
    }
  }

  /// 对比本地水位线，仅对真实新达成的进阶/新品种/新徽章触发一次轻播报，避免重启刷屏。
  Future<void> _detectCelebrations(SproutGardenSnapshot snap) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final seeded = prefs.getBool(_kInitialized) ?? false;
      final unlockedVarieties = snap.almanac
          .where((v) => v.unlocked)
          .map((v) => v.variety.slug)
          .toSet();
      final unlockedBadges = snap.badges
          .where((b) => b.unlocked)
          .map((b) => b.badge.slug)
          .toSet();
      final todaySpec = snap.todaySpecimen;
      final todayStageIdx = todaySpec?.stage.index ?? 0;

      if (!seeded) {
        await prefs.setBool(_kInitialized, true);
        await prefs.setString(_kWatermarkDay, snap.today);
        await prefs.setInt(_kWatermarkStage, todayStageIdx);
        await prefs.setStringList(_kKnownVarieties, unlockedVarieties.toList());
        await prefs.setStringList(_kKnownBadges, unlockedBadges.toList());
        return;
      }

      final prevDay = prefs.getString(_kWatermarkDay) ?? '';
      final prevStage =
          prevDay == snap.today ? (prefs.getInt(_kWatermarkStage) ?? 0) : 0;
      final prevVarieties =
          (prefs.getStringList(_kKnownVarieties) ?? const []).toSet();
      final prevBadges =
          (prefs.getStringList(_kKnownBadges) ?? const []).toSet();

      SproutCelebrationEvent? event;

      final newVarieties = unlockedVarieties.difference(prevVarieties);
      if (newVarieties.isNotEmpty) {
        final v = SproutVariety.fromSlug(newVarieties.first);
        if (v != null) {
          event = SproutCelebrationEvent(
            id: 'variety:${snap.today}:${v.slug}',
            kind: SproutCelebrationKind.varietyUnlocked,
            title: '解锁新品种 · ${v.labelZh}',
            subtitle: v.poemZh,
            stage: SproutStage.bloom,
            variety: v,
          );
        }
      }

      if (event == null) {
        final newBadges = unlockedBadges.difference(prevBadges);
        if (newBadges.isNotEmpty) {
          final b = SproutBadgeKind.fromSlug(newBadges.first);
          if (b != null) {
            event = SproutCelebrationEvent(
              id: 'badge:${snap.today}:${b.slug}',
              kind: SproutCelebrationKind.badgeUnlocked,
              title: '达成里程碑 · ${b.labelZh}',
              subtitle: b.conditionZh,
              badge: b,
            );
          }
        }
      }

      if (event == null && todayStageIdx > prevStage && todaySpec != null) {
        final st = todaySpec.stage;
        if (st == SproutStage.germinate || st == SproutStage.bloom) {
          event = SproutCelebrationEvent(
            id: 'stage:${snap.today}:${st.slug}',
            kind: SproutCelebrationKind.stageUp,
            title: st == SproutStage.bloom
                ? '今日绽放 · ${todaySpec.displayName}'
                : '今日破土 · ${st.labelZh}',
            subtitle: st == SproutStage.bloom
                ? (todaySpec.variety?.poemZh ?? st.descriptionZh)
                : st.descriptionZh,
            stage: st,
            variety: todaySpec.variety,
          );
        }
      }

      // 仅在水位线或已解锁集合实际变化时落盘，避免每次静默刷新重复写入 4 条本地偏好。
      if (prevDay != snap.today) {
        await prefs.setString(_kWatermarkDay, snap.today);
      }
      if (prevStage != todayStageIdx || prevDay != snap.today) {
        await prefs.setInt(_kWatermarkStage, todayStageIdx);
      }
      if (unlockedVarieties.length != prevVarieties.length ||
          !unlockedVarieties.containsAll(prevVarieties)) {
        await prefs.setStringList(_kKnownVarieties, unlockedVarieties.toList());
      }
      if (unlockedBadges.length != prevBadges.length ||
          !unlockedBadges.containsAll(prevBadges)) {
        await prefs.setStringList(_kKnownBadges, unlockedBadges.toList());
      }

      if (event != null && mounted) {
        _ref.read(sproutCelebrationProvider.notifier).state = event;
      }
    } catch (_) {
      // 忽略本地水位读取异常，不影响核心温室展示。
    }
  }
}

bool _sameSproutGardenSnapshot(
  SproutGardenSnapshot? a,
  SproutGardenSnapshot? b,
) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (a.today != b.today ||
      a.windowDays != b.windowDays ||
      a.summary.totalBlooms != b.summary.totalBlooms ||
      a.summary.totalActiveDays != b.summary.totalActiveDays ||
      a.summary.totalScore != b.summary.totalScore ||
      a.summary.currentStreak != b.summary.currentStreak ||
      a.summary.longestStreak != b.summary.longestStreak ||
      a.summary.bestDayScore != b.summary.bestDayScore ||
      a.summary.treeLevel != b.summary.treeLevel ||
      a.profile.equippedPot != b.profile.equippedPot ||
      a.profile.featuredBadge != b.profile.featuredBadge ||
      a.profile.sinceDay != b.profile.sinceDay ||
      a.profile.showcaseSlots.length != b.profile.showcaseSlots.length ||
      a.lottery.pityCount != b.lottery.pityCount ||
      a.lottery.pityTarget != b.lottery.pityTarget ||
      a.lottery.todayDrawsUnlocked != b.lottery.todayDrawsUnlocked ||
      a.lottery.todayDrawsUsed != b.lottery.todayDrawsUsed ||
      a.lottery.todayDrawsRemaining != b.lottery.todayDrawsRemaining ||
      a.lottery.canDrawToday != b.lottery.canDrawToday ||
      a.lottery.drawnToday != b.lottery.drawnToday ||
      a.lottery.todayVariety != b.lottery.todayVariety ||
      a.unlockedVarietyCount != b.unlockedVarietyCount ||
      a.unlockedBadgeCount != b.unlockedBadgeCount ||
      a.days.length != b.days.length) {
    return false;
  }
  for (var i = 0; i < a.profile.showcaseSlots.length; i++) {
    if (a.profile.showcaseSlots[i] != b.profile.showcaseSlots[i]) {
      return false;
    }
  }
  final ta = a.todaySpecimen;
  final tb = b.todaySpecimen;
  if (ta?.day != tb?.day ||
      ta?.score != tb?.score ||
      ta?.stage != tb?.stage ||
      ta?.variety != tb?.variety ||
      ta?.effectiveDrawCount != tb?.effectiveDrawCount ||
      ta?.drawsRemaining != tb?.drawsRemaining ||
      ta?.realUsage != tb?.realUsage ||
      ta?.eventCount != tb?.eventCount ||
      ta?.note != tb?.note ||
      ta?.harvestedAt != tb?.harvestedAt ||
      ta?.isPinned != tb?.isPinned) {
    return false;
  }
  return true;
}
