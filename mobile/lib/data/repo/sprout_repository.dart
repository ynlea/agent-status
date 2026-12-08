import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models.dart';
import '../../domain/sprout_garden.dart';
import '../../domain/sprout_growth.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';
import 'status_repository.dart';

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
    final connChanged = prev?.baseUrl != next.baseUrl ||
        prev?.apiKey != next.apiKey ||
        prev?.demoMode != next.demoMode;
    if (connChanged) {
      unawaited(notifier.refresh(silent: false));
    }
  });
  ref.listen<StatusSnapshot>(statusRepositoryProvider, (prev, next) {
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
  static const _kWatermarkDay = 'sprout_celebrated_day_v1';
  static const _kWatermarkStage = 'sprout_celebrated_stage_v1';
  static const _kKnownVarieties = 'sprout_known_varieties_v1';
  static const _kKnownBadges = 'sprout_known_badges_v1';
  static const _kInitialized = 'sprout_celebration_seeded_v1';

  bool _fetching = false;
  SproutGardenSnapshot? _demoCache;

  Future<void> refresh({bool silent = false}) async {
    if (_fetching) return;
    final settings = _ref.read(settingsProvider);
    if (settings.demoMode) {
      _demoCache ??= buildDemoSproutGarden();
      state = AsyncValue.data(_demoCache!);
      return;
    }
    if (!settings.isConfigured) {
      state = AsyncValue.data(buildDemoSproutGarden());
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
      final snap = await client.fetchSproutGarden(days: 90);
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
      state = AsyncValue.data(
        cur.withDayUpdated(
          saved.day,
          note: saved.note,
          harvestedAt: saved.harvestedAt,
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
      state = AsyncValue.data(
        cur.withDayUpdated(
          saved.day,
          note: saved.note,
          harvestedAt: saved.harvestedAt,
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
