import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models.dart';
import '../desktop/desktop_monitor.dart';
import '../monitor/monitor_bridge.dart';

class SettingsStore extends StateNotifier<AppSettings> {
  SettingsStore(this._prefs) : super(const AppSettings()) {
    _load();
  }

  final SharedPreferences _prefs;

  static const _kUrl = 'base_url';
  static const _kKey = 'api_key';
  static const _kNotifyEnabled = 'notify_enabled';
  static const _kConfirm = 'notify_confirm';
  static const _kWorking = 'notify_working';
  static const _kDone = 'notify_done';
  static const _kConfirmLevel = 'notify_confirm_level';
  static const _kWorkingLevel = 'notify_working_level';
  static const _kDoneLevel = 'notify_done_level';
  static const _kMutedMachines = 'notify_muted_machines';
  static const _kMutedAgents = 'notify_muted_agents';
  static const _kMuteInForeground = 'notify_mute_in_foreground';
  static const _kDndEnabled = 'notify_dnd_enabled';
  static const _kDndStart = 'notify_dnd_start_minute';
  static const _kDndEnd = 'notify_dnd_end_minute';
  static const _kDndAllowConfirm = 'notify_dnd_allow_confirm';
  static const _kDemo = 'demo_mode';
  static const _kThemeMode = 'theme_mode';
  static const _kColorPreset = 'color_preset';
  static const _kIsland = 'island_enabled';
  static const _kPresenterMode = 'desktop_presenter_mode';
  static const _kPetTargetId = 'dsh_pet_target_id';
  static const _kPetCustomEndpoint = 'dsh_pet_custom_endpoint';
  static const _kWebhookEnabled = 'local_webhook_enabled';
  static const _kWebhookUrl = 'local_webhook_url';
  static const _kWebhookToken = 'local_webhook_token';
  static const _kDesktopMonitor = 'desktop_monitor_enabled';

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

    state = AppSettings(
      baseUrl: _prefs.getString(_kUrl) ?? '',
      apiKey: _prefs.getString(_kKey) ?? '',
      notifyEnabled: notifyEnabled,
      notifyConfirmLevel: confirmLevel,
      notifyWorkingLevel: workingLevel,
      notifyDoneLevel: doneLevel,
      notifyMutedMachines: mutedMachines,
      notifyMutedAgents: mutedAgents,
      notifyMuteInForeground: _prefs.getBool(_kMuteInForeground) ?? true,
      notifyDndEnabled: _prefs.getBool(_kDndEnabled) ?? false,
      notifyDndStartMinute:
          (_prefs.getInt(_kDndStart) ?? 23 * 60).clamp(0, 1439),
      notifyDndEndMinute: (_prefs.getInt(_kDndEnd) ?? 8 * 60).clamp(0, 1439),
      notifyDndAllowConfirm: _prefs.getBool(_kDndAllowConfirm) ?? true,
      demoMode: _prefs.getBool(_kDemo) ?? false,
      themeMode: AppThemeMode.fromStorage(_prefs.getString(_kThemeMode)),
      colorPreset: AppColorPreset.fromStorage(_prefs.getString(_kColorPreset)),
      desktopPresenterMode: DesktopPresenterMode.fromStorage(
        _prefs.getString(_kPresenterMode),
        legacyIslandEnabled: _prefs.getBool(_kIsland) ?? true,
      ),
      dshPetTargetId: (_prefs.getString(_kPetTargetId) ?? 'main').trim().isEmpty
          ? 'main'
          : (_prefs.getString(_kPetTargetId) ?? 'main').trim(),
      dshPetCustomEndpoint:
          (_prefs.getString(_kPetCustomEndpoint) ?? '').trim(),
      localWebhookEnabled: _prefs.getBool(_kWebhookEnabled) ?? false,
      localWebhookUrl: (_prefs.getString(_kWebhookUrl) ?? '').trim(),
      localWebhookToken: (_prefs.getString(_kWebhookToken) ?? '').trim(),
      desktopMonitorEnabled: _prefs.getBool(_kDesktopMonitor) ?? true,
    );
    unawaited(MonitorBridge.apply(state));
    unawaited(DesktopMonitorController.instance.apply(state));
  }

  Future<void> save(AppSettings next) async {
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

    await _prefs.setString(_kUrl, next.baseUrl.trim());
    await _prefs.setString(_kKey, next.apiKey.trim());
    await _prefs.setBool(_kNotifyEnabled, next.notifyEnabled);
    await _prefs.setBool(_kConfirm, next.notifyConfirm);
    await _prefs.setBool(_kWorking, next.notifyWorking);
    await _prefs.setBool(_kDone, next.notifyDone);
    await _prefs.setString(_kConfirmLevel, next.notifyConfirmLevel.storageValue);
    await _prefs.setString(_kWorkingLevel, next.notifyWorkingLevel.storageValue);
    await _prefs.setString(_kDoneLevel, next.notifyDoneLevel.storageValue);
    await _prefs.setStringList(_kMutedMachines, cleanedMachines);
    await _prefs.setStringList(_kMutedAgents, cleanedAgents);
    await _prefs.setBool(_kMuteInForeground, next.notifyMuteInForeground);
    await _prefs.setBool(_kDndEnabled, next.notifyDndEnabled);
    await _prefs.setInt(_kDndStart, next.notifyDndStartMinute.clamp(0, 1439));
    await _prefs.setInt(_kDndEnd, next.notifyDndEndMinute.clamp(0, 1439));
    await _prefs.setBool(_kDndAllowConfirm, next.notifyDndAllowConfirm);
    await _prefs.setBool(_kDemo, next.demoMode);
    final cleanedPetId = next.dshPetTargetId.trim().isEmpty
        ? 'main'
        : next.dshPetTargetId.trim();
    final cleanedPetEndpoint = next.dshPetCustomEndpoint.trim();
    final cleanedWebhookUrl = next.localWebhookUrl.trim();
    final cleanedWebhookToken = next.localWebhookToken.trim();

    await _prefs.setString(_kThemeMode, next.themeMode.storageValue);
    await _prefs.setString(_kColorPreset, next.colorPreset.storageValue);
    await _prefs.setBool(_kIsland, next.islandEnabled);
    await _prefs.setString(
      _kPresenterMode,
      next.desktopPresenterMode.storageValue,
    );
    await _prefs.setString(_kPetTargetId, cleanedPetId);
    await _prefs.setString(_kPetCustomEndpoint, cleanedPetEndpoint);
    await _prefs.setBool(_kWebhookEnabled, next.localWebhookEnabled);
    await _prefs.setString(_kWebhookUrl, cleanedWebhookUrl);
    await _prefs.setString(_kWebhookToken, cleanedWebhookToken);
    await _prefs.setBool(_kDesktopMonitor, next.desktopMonitorEnabled);
    state = next.copyWith(
      baseUrl: next.baseUrl.trim(),
      apiKey: next.apiKey.trim(),
      notifyMutedMachines: cleanedMachines,
      notifyMutedAgents: cleanedAgents,
      notifyDndStartMinute: next.notifyDndStartMinute.clamp(0, 1439),
      notifyDndEndMinute: next.notifyDndEndMinute.clamp(0, 1439),
      dshPetTargetId: cleanedPetId,
      dshPetCustomEndpoint: cleanedPetEndpoint,
      localWebhookUrl: cleanedWebhookUrl,
      localWebhookToken: cleanedWebhookToken,
    );
    await MonitorBridge.apply(state);
    await DesktopMonitorController.instance.apply(state);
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
}

final sharedPrefsProvider = Provider<SharedPreferences>((ref) {
  throw UnimplementedError('override in main');
});

final settingsProvider =
    StateNotifierProvider<SettingsStore, AppSettings>((ref) {
  return SettingsStore(ref.watch(sharedPrefsProvider));
});
