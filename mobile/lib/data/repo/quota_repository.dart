import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';
import 'live_refresh_coordinator.dart';

class QuotaState {
  const QuotaState({
    this.quotas = const [],
    this.diagnostics = const {},
    this.loading = false,
    this.error,
    this.initialized = false,
  });

  final List<AgentQuotaSnapshot> quotas;
  final Map<String, List<QuotaDiagnostic>> diagnostics;
  final bool loading;
  final String? error;
  final bool initialized;

  QuotaState copyWith({
    List<AgentQuotaSnapshot>? quotas,
    Map<String, List<QuotaDiagnostic>>? diagnostics,
    bool? loading,
    String? error,
    bool clearError = false,
    bool? initialized,
  }) {
    return QuotaState(
      quotas: quotas ?? this.quotas,
      diagnostics: diagnostics ?? this.diagnostics,
      loading: loading ?? this.loading,
      error: clearError ? null : (error ?? this.error),
      initialized: initialized ?? this.initialized,
    );
  }

  List<AgentQuotaSnapshot> forMachine(String machineId) =>
      quotas.where((q) => q.machineId == machineId).toList();

  List<QuotaDiagnostic> diagnosticsForMachine(String machineId) =>
      diagnostics[machineId] ?? const [];

  /// 筛选低于预警阈值或登录过期的额度项（供总览页轻量提醒）。
  List<AgentQuotaSnapshot> lowOrExpired({double thresholdPct = 20.0}) {
    return quotas.where((q) {
      if (q.isAuthExpired) return true;
      final low = q.lowestRemainingPct;
      return low != null && low < thresholdPct;
    }).toList();
  }
}

class QuotaRepository extends StateNotifier<QuotaState> {
  QuotaRepository(this._ref) : super(const QuotaState()) {
    _ref.listen<AppSettings>(settingsProvider, (prev, next) {
      if (prev?.baseUrl != next.baseUrl ||
          prev?.apiKey != next.apiKey ||
          prev?.demoMode != next.demoMode) {
        unawaited(refresh());
      }
    });
    unawaited(refresh());
  }

  final Ref _ref;
  final LiveRefreshGate _liveGate = LiveRefreshGate(
    debounce: const Duration(milliseconds: 1200),
    minInterval: const Duration(seconds: 5),
  );
  bool _inFlightNonSilent = false;

  AppSettings get _settings => _ref.read(settingsProvider);

  @override
  void dispose() {
    _liveGate.dispose();
    UiInteractionGate.instance.cancelPending('quota_silent');
    super.dispose();
  }

  /// 收到服务端 WebSocket quota_updated 广播后按防抖与冷却静默刷新。
  void onQuotaUpdated() {
    final s = _settings;
    if (!s.isConfigured || s.demoMode) return;
    _liveGate.schedule(() {
      if (!mounted) return;
      unawaited(refresh(silent: true));
    });
  }

  /// 设备被删除后立即清理对应设备的订阅额度与诊断记录。
  void onMachineDeleted(String machineId) {
    final mid = machineId.trim();
    if (mid.isEmpty) return;
    final nextQuotas = state.quotas.where((q) => q.machineId != mid).toList();
    final nextDiags = Map<String, List<QuotaDiagnostic>>.from(state.diagnostics)
      ..remove(mid);
    state = state.copyWith(quotas: nextQuotas, diagnostics: nextDiags);
  }

  Future<void> refresh({bool silent = false}) async {
    final s = _settings;
    if (s.demoMode) {
      state = _demoState();
      return;
    }
    if (!s.isConfigured) {
      state = const QuotaState(initialized: true);
      return;
    }
    if (silent && _inFlightNonSilent) return;
    var acquiredSilentGate = false;
    if (silent) {
      if (!_liveGate.tryBegin()) return;
      acquiredSilentGate = true;
    } else {
      _liveGate.cancelPending();
      UiInteractionGate.instance.cancelPending('quota_silent');
      _inFlightNonSilent = true;
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final client = RestClient(baseUrl: s.baseUrl, apiKey: s.apiKey);
      final data = await client.fetchQuotas();
      if (!mounted) return;
      final nextState = QuotaState(
        quotas: data.quotas,
        diagnostics: data.diagnostics,
        loading: false,
        initialized: true,
      );
      if (silent) {
        UiInteractionGate.instance.runWhenIdle('quota_silent', () {
          if (!mounted) return;
          state = nextState;
        });
      } else {
        state = nextState;
      }
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(
        loading: false,
        error: silent ? state.error : '$e',
        initialized: true,
      );
    } finally {
      if (acquiredSilentGate) {
        _liveGate.markCompleted(
          onPending: () {
            if (!mounted) return;
            unawaited(refresh(silent: true));
          },
        );
      } else if (!silent) {
        _inFlightNonSilent = false;
        _liveGate.markExternalRefreshCompleted();
      }
    }
  }

  /// 远程命令触发指定设备立即重新采集订阅额度，随后刷新列表。
  Future<bool> triggerRemoteRefresh(
    String machineId, {
    String? agent,
  }) async {
    final s = _settings;
    if (s.demoMode) {
      state = _demoState();
      return true;
    }
    if (!s.isConfigured) return false;
    final client = RestClient(baseUrl: s.baseUrl, apiKey: s.apiKey);
    final cmd = await client.refreshMachineQuota(machineId, agent: agent);
    // 给监测端异步上报留出短暂窗口后再拉一次。
    await Future<void>.delayed(const Duration(milliseconds: 900));
    await refresh(silent: true);
    return cmd.isSuccess;
  }

  QuotaState _demoState() {
    final now = DateTime.now();
    return QuotaState(
      initialized: true,
      quotas: [
        AgentQuotaSnapshot(
          machineId: 'demo-linux',
          machineName: 'Dev-Linux',
          machineOnline: true,
          agent: 'antigravity',
          accountKey: 'de***@gmail.com',
          accountLabel: 'de***@gmail.com',
          planTier: 'Pro',
          source: 'cli',
          status: 'ok',
          capturedAt: now.subtract(const Duration(minutes: 2)),
          buckets: [
            QuotaBucket(
              id: 'gemini-5h',
              group: 'Gemini Models',
              label: '5h Limit',
              window: '5h',
              windowMinutes: 300,
              remainingPct: 86,
              usedPct: 14,
              resetsAt: now.add(const Duration(hours: 3, minutes: 42)),
            ),
            QuotaBucket(
              id: 'gemini-weekly',
              group: 'Gemini Models',
              label: 'Weekly Limit',
              window: 'weekly',
              windowMinutes: 10080,
              remainingPct: 74,
              usedPct: 26,
              resetsAt: now.add(const Duration(days: 4, hours: 12)),
            ),
            const QuotaBucket(
              id: '3p-5h',
              group: 'Claude and GPT models',
              label: '5h Limit',
              window: '5h',
              windowMinutes: 300,
              remainingPct: 100,
              usedPct: 0,
              idle: true,
            ),
          ],
        ),
        AgentQuotaSnapshot(
          machineId: 'demo-linux',
          machineName: 'Dev-Linux',
          machineOnline: true,
          agent: 'codex',
          accountKey: 'de***@openai.com',
          accountLabel: 'de***@openai.com',
          planTier: 'Plus',
          source: 'log',
          status: 'ok',
          capturedAt: now.subtract(const Duration(minutes: 4)),
          buckets: [
            QuotaBucket(
              id: 'codex-5h',
              label: '5h Limit',
              window: '5h',
              windowMinutes: 300,
              remainingPct: 62,
              usedPct: 38,
              resetsAt: now.add(const Duration(hours: 2, minutes: 15)),
            ),
            QuotaBucket(
              id: 'codex-weekly',
              label: 'Weekly Limit',
              window: 'weekly',
              windowMinutes: 10080,
              remainingPct: 55,
              usedPct: 45,
              resetsAt: now.add(const Duration(days: 3, hours: 8)),
            ),
          ],
        ),
        AgentQuotaSnapshot(
          machineId: 'demo-linux',
          machineName: 'Dev-Linux',
          machineOnline: true,
          agent: 'claude',
          accountKey: 'default',
          planTier: 'Max',
          source: 'statusline',
          status: 'ok',
          capturedAt: now.subtract(const Duration(minutes: 1)),
          buckets: [
            QuotaBucket(
              id: 'five_hour',
              label: '5h Limit',
              window: '5h',
              windowMinutes: 300,
              remainingPct: 48,
              usedPct: 52,
              resetsAt: now.add(const Duration(hours: 1, minutes: 50)),
            ),
            QuotaBucket(
              id: 'seven_day',
              label: 'Weekly Limit',
              window: 'weekly',
              windowMinutes: 10080,
              remainingPct: 69,
              usedPct: 31,
              resetsAt: now.add(const Duration(days: 5)),
            ),
          ],
        ),
      ],
      diagnostics: const {
        'demo-linux': [
          QuotaDiagnostic(
            agent: 'antigravity',
            installed: true,
            loggedIn: true,
            source: 'cli',
            status: 'ok',
          ),
          QuotaDiagnostic(
            agent: 'codex',
            installed: true,
            loggedIn: true,
            source: 'log',
            status: 'ok',
          ),
          QuotaDiagnostic(
            agent: 'claude',
            installed: true,
            loggedIn: true,
            source: 'statusline',
            status: 'ok',
          ),
          QuotaDiagnostic(
            agent: 'copilot',
            installed: true,
            loggedIn: false,
            status: 'not_logged_in',
            message: '未检测到 GitHub Copilot 登录令牌',
          ),
        ],
      },
    );
  }
}

final quotaRepositoryProvider =
    StateNotifierProvider<QuotaRepository, QuotaState>((ref) {
  return QuotaRepository(ref);
});
