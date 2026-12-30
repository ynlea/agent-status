import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models.dart';
import '../desktop/desktop_monitor.dart';
import '../desktop/desktop_platform.dart';
import '../monitor/monitor_bridge.dart';

class SettingsStore extends StateNotifier<AppSettings> {
  SettingsStore(
    this._prefs, {
    bool? localModeSupported,
    Future<void> Function(AppSettings settings)? applyDesktopMonitor,
    Future<void> Function(AppSettings settings)? applyMobileMonitor,
  })  : _localModeSupportedOverride = localModeSupported,
        _applyDesktopMonitor =
            applyDesktopMonitor ?? DesktopMonitorController.instance.apply,
        _applyMobileMonitor = applyMobileMonitor ?? MonitorBridge.apply,
        super(const AppSettings()) {
    _load();
  }

  final SharedPreferences _prefs;
  final bool? _localModeSupportedOverride;
  final Future<void> Function(AppSettings settings) _applyDesktopMonitor;
  final Future<void> Function(AppSettings settings) _applyMobileMonitor;

  bool get _localModeSupported =>
      _localModeSupportedOverride ?? isLocalModeSupported;

  static const _kUrl = 'base_url';
  static const _kKey = 'api_key';
  static const _kConnectionMode = 'connection_mode';
  static const _kNotifyEnabled = 'notify_enabled';
  static const _kConfirm = 'notify_confirm';
  static const _kWorking = 'notify_working';
  static const _kDone = 'notify_done';
  static const _kConfirmLevel = 'notify_confirm_level';
  static const _kWorkingLevel = 'notify_working_level';
  static const _kDoneLevel = 'notify_done_level';
  static const _kMutedMachines = 'notify_muted_machines';
  static const _kMutedAgents = 'notify_muted_agents';
  static const _kQuotaHiddenAgents = 'quota_hidden_agents';
  static const _kMuteInForeground = 'notify_mute_in_foreground';
  static const _kDndEnabled = 'notify_dnd_enabled';
  static const _kDndStart = 'notify_dnd_start_minute';
  static const _kDndEnd = 'notify_dnd_end_minute';
  static const _kDndAllowConfirm = 'notify_dnd_allow_confirm';
  static const _kDemo = 'demo_mode';
  static const _kThemeMode = 'theme_mode';
  static const _kColorPreset = 'color_preset';
  static const _kIsland = 'island_enabled';
  static const _kIslandSprout = 'island_sprout_enabled';
  static const _kReducedMotion = 'reduced_motion';
  static const _kDesktopNotifyChannel = 'desktop_notify_channel';
  static const _kDesktopMonitor = 'desktop_monitor_enabled';
  static const _kAutoCheckUpdates = 'auto_check_updates';
  static const _kIgnoredUpdateTag = 'ignored_update_tag';

  NotificationLevel _readLevel(
    String levelKey,
    String legacyBoolKey,
    NotificationLevel defaultOn,
  ) {
    final stored = _prefs.getString(levelKey);
    if (stored != null && stored.trim().isNotEmpty) {
      return NotificationLevel.fromStorage(stored, fallback: defaultOn);
    }
    final legacy = _prefs.getBool(legacyBoolKey);
    if (legacy == null) return defaultOn;
    return legacy ? defaultOn : NotificationLevel.off;
  }

  ConnectionMode _coerceConnectionMode(ConnectionMode mode) {
    // 非桌面平台（Android / Web / macOS 等）禁止激活本地模式，强制收敛为在线模式。
    if (mode == ConnectionMode.local && !_localModeSupported) {
      return ConnectionMode.online;
    }
    return mode;
  }

  void _load() {
    final confirmLevel = _readLevel(
      _kConfirmLevel,
      _kConfirm,
      NotificationLevel.alert,
    );
    final workingLevel = _readLevel(
      _kWorkingLevel,
      _kWorking,
      NotificationLevel.silent,
    );
    final doneLevel = _readLevel(
      _kDoneLevel,
      _kDone,
      NotificationLevel.alert,
    );
    final hasMaster = _prefs.containsKey(_kNotifyEnabled);
    final notifyEnabled = hasMaster
        ? (_prefs.getBool(_kNotifyEnabled) ?? true)
        : (confirmLevel.isEnabled ||
            workingLevel.isEnabled ||
            doneLevel.isEnabled);

    final mutedMachines = (_prefs.getStringList(_kMutedMachines) ?? const [])
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    final mutedAgents = (_prefs.getStringList(_kMutedAgents) ?? const [])
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    final quotaHiddenAgents =
        (_prefs.getStringList(_kQuotaHiddenAgents) ?? const [])
            .map((e) => e.trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toSet()
            .toList();

    final islandEnabled = _prefs.getBool(_kIsland) ?? true;
    final storedChannel = _prefs.getString(_kDesktopNotifyChannel);
    // 兼容旧配置：曾显式关闭灵动岛且未选过桌面通知方式的用户，迁移为系统原生通知。
    final desktopNotifyChannel =
        (storedChannel != null && storedChannel.trim().isNotEmpty)
            ? DesktopNotifyChannel.fromStorage(
                storedChannel,
                fallback: DesktopNotifyChannel.island,
              )
            : (islandEnabled
                ? DesktopNotifyChannel.island
                : DesktopNotifyChannel.native);

    final connectionMode = _coerceConnectionMode(
      ConnectionMode.fromStorage(_prefs.getString(_kConnectionMode)),
    );

    state = AppSettings(
      baseUrl: _prefs.getString(_kUrl) ?? '',
      apiKey: _prefs.getString(_kKey) ?? '',
      connectionMode: connectionMode,
      notifyEnabled: notifyEnabled,
      notifyConfirmLevel: confirmLevel,
      notifyWorkingLevel: workingLevel,
      notifyDoneLevel: doneLevel,
      notifyMutedMachines: mutedMachines,
      notifyMutedAgents: mutedAgents,
      quotaHiddenAgents: quotaHiddenAgents,
      notifyMuteInForeground: _prefs.getBool(_kMuteInForeground) ?? true,
      notifyDndEnabled: _prefs.getBool(_kDndEnabled) ?? false,
      notifyDndStartMinute:
          (_prefs.getInt(_kDndStart) ?? 23 * 60).clamp(0, 1439),
      notifyDndEndMinute: (_prefs.getInt(_kDndEnd) ?? 8 * 60).clamp(0, 1439),
      notifyDndAllowConfirm: _prefs.getBool(_kDndAllowConfirm) ?? true,
      demoMode: _prefs.getBool(_kDemo) ?? false,
      themeMode: AppThemeMode.fromStorage(_prefs.getString(_kThemeMode)),
      colorPreset: AppColorPreset.fromStorage(_prefs.getString(_kColorPreset)),
      islandEnabled: islandEnabled,
      islandSproutEnabled: _prefs.getBool(_kIslandSprout) ?? true,
      reducedMotion: _prefs.getBool(_kReducedMotion) ?? false,
      desktopNotifyChannel: desktopNotifyChannel,
      desktopMonitorEnabled: _prefs.getBool(_kDesktopMonitor) ?? true,
      autoCheckUpdates: _prefs.getBool(_kAutoCheckUpdates) ?? true,
      ignoredUpdateTag: (_prefs.getString(_kIgnoredUpdateTag) ?? '').trim(),
    );
    unawaited(_applyMobileMonitor(state));
    unawaited(_applyDesktopMonitor(state));
  }

  Future<void> save(AppSettings next) async {
    final prev = state;
    final cleanedMachines = next.notifyMutedMachines
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    final cleanedAgents = next.notifyMutedAgents
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    final cleanedQuotaHiddenAgents = next.quotaHiddenAgents
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();

    final sanitized = next.copyWith(
      baseUrl: next.baseUrl.trim(),
      apiKey: next.apiKey.trim(),
      connectionMode: _coerceConnectionMode(next.connectionMode),
      notifyMutedMachines: cleanedMachines,
      notifyMutedAgents: cleanedAgents,
      quotaHiddenAgents: cleanedQuotaHiddenAgents,
      notifyDndStartMinute: next.notifyDndStartMinute.clamp(0, 1439),
      notifyDndEndMinute: next.notifyDndEndMinute.clamp(0, 1439),
    );

    // 优先即时更新内存状态，让开关动画首帧响应无卡顿，再按差异增量落盘。
    state = sanitized;

    final writes = <Future<bool>>[];
    if (prev.baseUrl != sanitized.baseUrl) {
      writes.add(_prefs.setString(_kUrl, sanitized.baseUrl));
    }
    if (prev.apiKey != sanitized.apiKey) {
      writes.add(_prefs.setString(_kKey, sanitized.apiKey));
    }
    if (prev.connectionMode != sanitized.connectionMode) {
      writes.add(
        _prefs.setString(
          _kConnectionMode,
          sanitized.connectionMode.storageValue,
        ),
      );
    }
    if (prev.notifyEnabled != sanitized.notifyEnabled) {
      writes.add(_prefs.setBool(_kNotifyEnabled, sanitized.notifyEnabled));
    }
    if (prev.notifyConfirm != sanitized.notifyConfirm) {
      writes.add(_prefs.setBool(_kConfirm, sanitized.notifyConfirm));
    }
    if (prev.notifyWorking != sanitized.notifyWorking) {
      writes.add(_prefs.setBool(_kWorking, sanitized.notifyWorking));
    }
    if (prev.notifyDone != sanitized.notifyDone) {
      writes.add(_prefs.setBool(_kDone, sanitized.notifyDone));
    }
    if (prev.notifyConfirmLevel != sanitized.notifyConfirmLevel) {
      writes.add(
        _prefs.setString(_kConfirmLevel, sanitized.notifyConfirmLevel.storageValue),
      );
    }
    if (prev.notifyWorkingLevel != sanitized.notifyWorkingLevel) {
      writes.add(
        _prefs.setString(_kWorkingLevel, sanitized.notifyWorkingLevel.storageValue),
      );
    }
    if (prev.notifyDoneLevel != sanitized.notifyDoneLevel) {
      writes.add(
        _prefs.setString(_kDoneLevel, sanitized.notifyDoneLevel.storageValue),
      );
    }
    if (!_listEquals(prev.notifyMutedMachines, sanitized.notifyMutedMachines)) {
      writes.add(_prefs.setStringList(_kMutedMachines, sanitized.notifyMutedMachines));
    }
    if (!_listEquals(prev.notifyMutedAgents, sanitized.notifyMutedAgents)) {
      writes.add(_prefs.setStringList(_kMutedAgents, sanitized.notifyMutedAgents));
    }
    if (!_listEquals(prev.quotaHiddenAgents, sanitized.quotaHiddenAgents)) {
      writes.add(
        _prefs.setStringList(_kQuotaHiddenAgents, sanitized.quotaHiddenAgents),
      );
    }
    if (prev.notifyMuteInForeground != sanitized.notifyMuteInForeground) {
      writes.add(
        _prefs.setBool(_kMuteInForeground, sanitized.notifyMuteInForeground),
      );
    }
    if (prev.notifyDndEnabled != sanitized.notifyDndEnabled) {
      writes.add(_prefs.setBool(_kDndEnabled, sanitized.notifyDndEnabled));
    }
    if (prev.notifyDndStartMinute != sanitized.notifyDndStartMinute) {
      writes.add(_prefs.setInt(_kDndStart, sanitized.notifyDndStartMinute));
    }
    if (prev.notifyDndEndMinute != sanitized.notifyDndEndMinute) {
      writes.add(_prefs.setInt(_kDndEnd, sanitized.notifyDndEndMinute));
    }
    if (prev.notifyDndAllowConfirm != sanitized.notifyDndAllowConfirm) {
      writes.add(
        _prefs.setBool(_kDndAllowConfirm, sanitized.notifyDndAllowConfirm),
      );
    }
    if (prev.demoMode != sanitized.demoMode) {
      writes.add(_prefs.setBool(_kDemo, sanitized.demoMode));
    }
    if (prev.themeMode != sanitized.themeMode) {
      writes.add(_prefs.setString(_kThemeMode, sanitized.themeMode.storageValue));
    }
    if (prev.colorPreset != sanitized.colorPreset) {
      writes.add(
        _prefs.setString(_kColorPreset, sanitized.colorPreset.storageValue),
      );
    }
    if (prev.islandEnabled != sanitized.islandEnabled) {
      writes.add(_prefs.setBool(_kIsland, sanitized.islandEnabled));
    }
    if (prev.islandSproutEnabled != sanitized.islandSproutEnabled) {
      writes.add(_prefs.setBool(_kIslandSprout, sanitized.islandSproutEnabled));
    }
    if (prev.reducedMotion != sanitized.reducedMotion) {
      writes.add(_prefs.setBool(_kReducedMotion, sanitized.reducedMotion));
    }
    if (prev.desktopNotifyChannel != sanitized.desktopNotifyChannel) {
      writes.add(
        _prefs.setString(
          _kDesktopNotifyChannel,
          sanitized.desktopNotifyChannel.storageValue,
        ),
      );
    }
    if (prev.desktopMonitorEnabled != sanitized.desktopMonitorEnabled) {
      writes.add(
        _prefs.setBool(_kDesktopMonitor, sanitized.desktopMonitorEnabled),
      );
    }
    if (prev.autoCheckUpdates != sanitized.autoCheckUpdates) {
      writes.add(_prefs.setBool(_kAutoCheckUpdates, sanitized.autoCheckUpdates));
    }
    if (prev.ignoredUpdateTag != sanitized.ignoredUpdateTag) {
      writes.add(
        _prefs.setString(_kIgnoredUpdateTag, sanitized.ignoredUpdateTag),
      );
    }
    if (writes.isNotEmpty) {
      await Future.wait(writes);
    }

    final connectionChanged = prev.baseUrl != sanitized.baseUrl ||
        prev.apiKey != sanitized.apiKey ||
        prev.demoMode != sanitized.demoMode ||
        prev.connectionMode != sanitized.connectionMode;
    final notifyChanged = prev.notifyEnabled != sanitized.notifyEnabled ||
        prev.notifyConfirm != sanitized.notifyConfirm ||
        prev.notifyWorking != sanitized.notifyWorking ||
        prev.notifyDone != sanitized.notifyDone ||
        prev.notifyConfirmLevel != sanitized.notifyConfirmLevel ||
        prev.notifyWorkingLevel != sanitized.notifyWorkingLevel ||
        prev.notifyDoneLevel != sanitized.notifyDoneLevel ||
        prev.notifyMuteInForeground != sanitized.notifyMuteInForeground ||
        prev.notifyDndEnabled != sanitized.notifyDndEnabled ||
        prev.notifyDndStartMinute != sanitized.notifyDndStartMinute ||
        prev.notifyDndEndMinute != sanitized.notifyDndEndMinute ||
        prev.notifyDndAllowConfirm != sanitized.notifyDndAllowConfirm ||
        !_listEquals(prev.notifyMutedMachines, sanitized.notifyMutedMachines) ||
        !_listEquals(prev.notifyMutedAgents, sanitized.notifyMutedAgents);
    final desktopMonitorChanged =
        connectionChanged || prev.desktopMonitorEnabled != sanitized.desktopMonitorEnabled;

    if (connectionChanged || notifyChanged) {
      await _applyMobileMonitor(sanitized);
    }
    if (desktopMonitorChanged) {
      await _applyDesktopMonitor(sanitized);
    }
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 切换到桌面单进程本地模式（完整保留已保存的在线服务器地址与密钥）。
  Future<void> enableLocalMode() async {
    if (!_localModeSupported) return;
    await save(
      state.copyWith(
        connectionMode: ConnectionMode.local,
        demoMode: false,
      ),
    );
  }

  /// 切换到在线模式；未传入地址或密钥时沿用此前保存的在线凭据。
  Future<void> switchToOnlineMode({
    String? baseUrl,
    String? apiKey,
  }) async {
    await save(
      state.copyWith(
        connectionMode: ConnectionMode.online,
        demoMode: false,
        baseUrl: baseUrl,
        apiKey: apiKey,
      ),
    );
  }

  Future<void> enableDemo() async {
    await save(state.copyWith(demoMode: true));
  }

  Future<void> updateFlags({
    bool? notifyConfirm,
    bool? notifyWorking,
    bool? notifyDone,
  }) async {
    await save(state.copyWith(
      notifyConfirm: notifyConfirm,
      notifyWorking: notifyWorking,
      notifyDone: notifyDone,
    ));
  }

  /// 设置某个代理在订阅额度视图中的隐藏状态。
  Future<void> setQuotaAgentHidden(String agent, bool hidden) async {
    final norm = agent.trim().toLowerCase();
    if (norm.isEmpty) return;
    final next = state.quotaHiddenAgents
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();
    if (hidden) {
      next.add(norm);
    } else {
      next.remove(norm);
    }
    await save(state.copyWith(quotaHiddenAgents: next.toList()..sort()));
  }

  /// 清空隐藏列表，恢复展示全部订阅代理。
  Future<void> clearQuotaHiddenAgents() async {
    if (state.quotaHiddenAgents.isEmpty) return;
    await save(state.copyWith(quotaHiddenAgents: const []));
  }
}

final sharedPrefsProvider = Provider<SharedPreferences>((ref) {
  throw UnimplementedError('override in main');
});

final settingsProvider =
    StateNotifierProvider<SettingsStore, AppSettings>((ref) {
  return SettingsStore(ref.watch(sharedPrefsProvider));
});
