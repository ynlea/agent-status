import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';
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
      return;
    }
    final connChanged = prev?.baseUrl != next.baseUrl ||
        prev?.apiKey != next.apiKey ||
        prev?.demoMode != next.demoMode;
    if (connChanged && next.islandSproutEnabled) {
      unawaited(notifier.refresh(silent: false));
    }
  });
  ref.listen<StatusSnapshot>(statusRepositoryProvider, (prev, next) {
    if (!ref.read(settingsProvider).islandSproutEnabled) return;
    if (prev?.usageUpdateSignal.seq != next.usageUpdateSignal.seq &&
        next.usageUpdateSignal.seq > 0) {
      unawaited(notifier.refresh(silent: true));
    }
  });
  return notifier;
});

class SproutGardenNotifier
    extends StateNotifier<AsyncValue<SproutGardenSnapshot>> {
  SproutGardenNotifier(this._ref) : super(const AsyncValue.loading()) {
    unawaited(refresh(silent: false));
  }

  final Ref _ref;
  static const _kWatermarkDay = 'sprout_celebrated_day_v2';
  static const _kWatermarkStage = 'sprout_celebrated_stage_v2';
  static const _kKnownVarieties = 'sprout_known_varieties_v2';
  static const _kKnownBadges = 'sprout_known_badges_v2';
  static const _kInitialized = 'sprout_celebration_seeded_v2';
  static const _kLocalSinceDayV2 = 'sprout_local_since_day_v2';
  static const _kLocalDrawsV2 = 'sprout_local_draws_v2';

  bool _fetching = false;
  SproutGardenSnapshot? _demoCache;
  SproutGardenSnapshot? _rawV1Base;
  final Map<String, SproutDayDraw> _demoDraws = {};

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
    final draws = _decodeDraws(prefs.getString(_kLocalDrawsV2));
    final evaluated = evaluateLocalLotteryEpoch(
      raw,
      sinceDay: sinceDay,
      existingDraws: draws,
      liveTodayScore: _currentLiveTodayScore(),
    );
    if (evaluated.autoSettled.isNotEmpty) {
      for (final d in evaluated.autoSettled) {
        draws[d.day] = d;
      }
      await prefs.setString(_kLocalDrawsV2, _encodeDraws(draws));
    }
    return evaluated.garden;
  }

  Map<String, SproutDayDraw> _decodeDraws(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) return {};
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is Map<String, dynamic>) {
        final out = <String, SproutDayDraw>{};
        decoded.forEach((k, v) {
          if (v is Map<String, dynamic>) {
            out[k] = SproutDayDraw.fromJson(v);
          } else if (v is Map) {
            out[k] = SproutDayDraw.fromJson(v.cast<String, dynamic>());
          }
        });
        return out;
      }
    } catch (_) {}
    return {};
  }

  String _encodeDraws(Map<String, SproutDayDraw> draws) {
    return jsonEncode({
      for (final e in draws.entries) e.key: e.value.toJson(),
    });
  }

  Future<void> refresh({bool silent = false}) async {
    if (_fetching) return;
    final settings = _ref.read(settingsProvider);
    if (settings.demoMode || !settings.isConfigured) {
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

    _fetching = true;
    if (!silent && !state.hasValue) {
      state = const AsyncValue.loading();
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
      );
      var snap = await client.fetchSproutGarden(days: 90);
      if (snap.lottery.version < 2) {
        snap = await _adaptLegacyServerSnapshot(snap);
      } else {
        _rawV1Base = null;
      }
      if (!mounted) return;
      state = AsyncValue.data(snap);
      if (settings.islandSproutEnabled) {
        unawaited(_detectCelebrations(snap));
      }
    } catch (e, st) {
      if (!mounted) return;
      if (!state.hasValue) {
        state = AsyncValue.error(e, st);
      }
    } finally {
      _fetching = false;
    }
  }

  /// 抽取今日花朵（满 260 分可抽 1 次，10 抽典藏保底必出鎏金繁花）。
  Future<SproutDrawResult> drawToday() async {
    final cur = state.valueOrNull;
    if (cur == null) {
      throw StateError('温室数据尚未就绪');
    }
    final settings = _ref.read(settingsProvider);
    if (settings.demoMode || !settings.isConfigured) {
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
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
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
      // 兼容尚未升级至 v2 接口的远端服务端：本地持久化抽花与 10 抽保底
      if (e.statusCode != 404 && e.statusCode != 405) rethrow;
      final prefs = await SharedPreferences.getInstance();
      var sinceDay = (prefs.getString(_kLocalSinceDayV2) ?? '').trim();
      if (sinceDay.isEmpty) {
        sinceDay = cur.today;
        await prefs.setString(_kLocalSinceDayV2, sinceDay);
      }
      final draws = _decodeDraws(prefs.getString(_kLocalDrawsV2));
      final res = _drawInMemory(
        base: _rawV1Base ?? cur,
        sinceDay: sinceDay,
        draws: draws,
        liveTodayScore: _currentLiveTodayScore(),
      );
      await prefs.setString(_kLocalDrawsV2, _encodeDraws(draws));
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
    required Map<String, SproutDayDraw> draws,
    int? liveTodayScore,
  }) {
    final before = evaluateLocalLotteryEpoch(
      base,
      sinceDay: sinceDay,
      existingDraws: draws,
      liveTodayScore: liveTodayScore,
    );
    for (final d in before.autoSettled) {
      draws[d.day] = d;
    }
    final existing = draws[base.today];
    if (existing != null) {
      return SproutDrawResult(
        day: existing.day,
        variety: existing.variety,
        isNewVariety: false,
        isPity: existing.isPity,
        pityCount: before.garden.lottery.pityCount,
        pityTarget: before.garden.lottery.pityTarget,
        garden: before.garden,
      );
    }
    final todayScore = before.garden.todaySpecimen?.score ?? 0;
    if (todayScore < 260) {
      throw StateError('今日成长分尚未达到 260 分（当前 $todayScore 分）');
    }
    final rng = math.Random();
    final picked = drawLotteryVariety(
      pityCount: before.pityBeforeToday,
      unlocked: before.unlockedBeforeToday,
      recentVarieties: before.recentBeforeToday,
      affinityTraits: before.garden.todaySpecimen?.traits ?? const [],
      nextUnitRandom: rng.nextDouble,
    );
    final isNew = !before.unlockedBeforeToday.contains(picked.variety);
    draws[base.today] = SproutDayDraw(
      day: base.today,
      variety: picked.variety,
      isPity: picked.isPity,
      drawnAt: DateTime.now().toUtc().toIso8601String(),
    );
    final after = evaluateLocalLotteryEpoch(
      base,
      sinceDay: sinceDay,
      existingDraws: draws,
      liveTodayScore: liveTodayScore,
    );
    return SproutDrawResult(
      day: base.today,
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
    final settings = _ref.read(settingsProvider);
    final optimistic = cur.withProfile(
      cur.profile.copyWith(equippedPot: pot, updatedAt: DateTime.now()),
    );
    state = AsyncValue.data(optimistic);
    if (settings.demoMode || !settings.isConfigured) {
      _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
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
    final settings = _ref.read(settingsProvider);
    final optimistic = cur.withProfile(
      badge == null
          ? cur.profile.copyWith(clearBadge: true, updatedAt: DateTime.now())
          : cur.profile.copyWith(
              featuredBadge: badge,
              updatedAt: DateTime.now(),
            ),
    );
    state = AsyncValue.data(optimistic);
    if (settings.demoMode || !settings.isConfigured) {
      _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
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

  /// 保存某一天的开发手记（双端同步）。
  Future<void> saveDayNote(String day, String note) async {
    final cur = state.valueOrNull;
    if (cur == null) return;
    final trimmed = note.trim();
    final settings = _ref.read(settingsProvider);
    final optimistic = cur.withDayUpdated(day, note: trimmed);
    state = AsyncValue.data(optimistic);
    if (settings.demoMode || !settings.isConfigured) {
      _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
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
    final settings = _ref.read(settingsProvider);
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final optimistic = cur.withDayUpdated(day, harvestedAt: nowIso);
    state = AsyncValue.data(optimistic);
    if (settings.demoMode || !settings.isConfigured) {
      _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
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
    final settings = _ref.read(settingsProvider);
    final optimistic = cur.withDayUpdated(day, pinned: pinned);
    state = AsyncValue.data(optimistic);
    if (settings.demoMode || !settings.isConfigured) {
      _demoCache = optimistic;
      return;
    }
    try {
      final client = RestClient(
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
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

      await prefs.setString(_kWatermarkDay, snap.today);
      await prefs.setInt(_kWatermarkStage, todayStageIdx);
      await prefs.setStringList(_kKnownVarieties, unlockedVarieties.toList());
      await prefs.setStringList(_kKnownBadges, unlockedBadges.toList());

      if (event != null && mounted) {
        _ref.read(sproutCelebrationProvider.notifier).state = event;
      }
    } catch (_) {
      // 忽略本地水位读取异常，不影响核心温室展示。
    }
  }
}
