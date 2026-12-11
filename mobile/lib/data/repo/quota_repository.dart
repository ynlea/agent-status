import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/active_connection.dart';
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

  /// 筛选低于预警阈值或登录过期的额度项（先排除已隐藏代理，再按同账号合并去重，避免多台设备重复计数）。
  List<AgentQuotaSnapshot> lowOrExpired({
    double thresholdPct = 20.0,
    Iterable<String> hiddenAgents = const [],
  }) {
    final hiddenSet = {
      for (final a in hiddenAgents)
        if (a.trim().isNotEmpty) a.trim().toLowerCase(),
    };
    final visibleQuotas = hiddenSet.isEmpty
        ? quotas
        : quotas
            .where((q) => !hiddenSet.contains(q.agent.trim().toLowerCase()))
            .toList();
    final merged = mergeQuotasForDisplay(visibleQuotas);
    return [
      for (final m in merged)
        if (m.primary.isAuthExpired ||
            (m.primary.lowestRemainingPct != null &&
                m.primary.lowestRemainingPct! < thresholdPct))
          m.primary,
    ];
  }
}

class QuotaRepository extends StateNotifier<QuotaState> {
  QuotaRepository(this._ref) : super(const QuotaState()) {
    _ref.listen<ActiveConnection>(activeConnectionProvider, (prev, next) {
      if (prev?.endpointKey != next.endpointKey) {
        _reqSeq++;
        _inFlightNonSilent = false;
        _liveGate.cancelPending();
        UiInteractionGate.instance.cancelPending('quota_silent');
        state = const QuotaState();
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
  int _reqSeq = 0;

  ActiveConnection get _conn => _ref.read(activeConnectionProvider);

  @override
  void dispose() {
    _liveGate.dispose();
    UiInteractionGate.instance.cancelPending('quota_silent');
    super.dispose();
  }

  /// 收到服务端 WebSocket quota_updated 广播后按防抖与冷却静默刷新。
  void onQuotaUpdated() {
    final c = _conn;
    if (!c.canRequestApi) return;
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
    final c = _conn;
    final endpointKey = c.endpointKey;
    if (c.demoMode) {
      _reqSeq++;
      _inFlightNonSilent = false;
      state = _demoState();
      return;
    }
    if (!c.canRequestApi) {
      _reqSeq++;
      _inFlightNonSilent = false;
      if (c.isLocalMode && c.isStarting) {
        state = const QuotaState(loading: true, initialized: false);
      } else {
        state = QuotaState(
          initialized: true,
          error: c.isLocalMode ? c.error : null,
        );
      }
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
    final seq = ++_reqSeq;
    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      final data = await client.fetchQuotas();
      if (!mounted ||
          seq != _reqSeq ||
          _ref.read(activeConnectionProvider).endpointKey != endpointKey) {
        return;
      }
      final nextState = QuotaState(
        quotas: data.quotas,
        diagnostics: data.diagnostics,
        loading: false,
        initialized: true,
      );
      if (silent) {
        UiInteractionGate.instance.runWhenIdle('quota_silent', () {
          if (!mounted || seq != _reqSeq) return;
          state = nextState;
        });
      } else {
        state = nextState;
      }
    } catch (e) {
      if (!mounted || seq != _reqSeq) return;
      state = state.copyWith(
        loading: false,
        error: silent ? state.error : '$e',
        initialized: true,
      );
    } finally {
      if (acquiredSilentGate) {
        _liveGate.markCompleted(
          onPending: () {
            if (!mounted || seq != _reqSeq) return;
            unawaited(refresh(silent: true));
          },
        );
      } else if (!silent && seq == _reqSeq) {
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
    final c = _conn;
    if (c.demoMode) {
      state = _demoState();
      return true;
    }
    if (!c.canRequestApi) return false;
    final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
    final cmd = await client.refreshMachineQuota(machineId, agent: agent);
    // 给监测端异步上报留出短暂窗口后再拉一次。
    await Future<void>.delayed(const Duration(milliseconds: 900));
    await refresh(silent: true);
    return cmd.isSuccess;
  }

  /// 拉取指定合并账号卡片下各限额桶当前周期对应的本地监测用量与估算金额。
  Future<Map<String, QuotaWindowBucketUsage>> fetchWindowUsage(
    MergedAgentQuota merged,
  ) async {
    final snap = merged.primary;
    if (snap.buckets.isEmpty) return const {};
    final c = _conn;
    if (c.demoMode) {
      return _demoWindowUsage(snap);
    }
    if (!c.canRequestApi) return const {};
    try {
      final client = RestClient(baseUrl: c.baseUrl, apiKey: c.apiKey);
      return await client.fetchQuotaWindowUsage(
        agent: snap.agent,
        accountKey: snap.accountKey,
        machineIds: merged.machineIds,
        buckets: snap.buckets,
      );
    } catch (_) {
      // 兼容旧版服务端或临时网络抖动，不阻断额度明细弹层展示。
      return const {};
    }
  }

  Map<String, QuotaWindowBucketUsage> _demoWindowUsage(AgentQuotaSnapshot snap) {
    final out = <String, QuotaWindowBucketUsage>{};
    for (final b in snap.buckets) {
      if (b.idle) {
        out[b.id] = QuotaWindowBucketUsage(
          bucketId: b.id,
          supported: true,
          estimatedCostUsd: 0,
          priced: true,
        );
        continue;
      }
      final isWeekly = b.window == 'weekly' || b.windowMinutes >= 10000;
      final usedRatio = (b.effectiveUsedPct ?? 25) / 100.0;
      final baseTok = isWeekly ? 140000000 : 18000000;
      final tokens = (baseTok * usedRatio).round();
      final cost = isWeekly ? 48.0 * usedRatio : 6.4 * usedRatio;
      out[b.id] = QuotaWindowBucketUsage(
        bucketId: b.id,
        supported: true,
        realUsage: tokens,
        estimatedCostUsd: cost,
        priced: true,
        eventCount: isWeekly ? 164 : 28,
        accountMatched: true,
      );
    }
    return out;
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
