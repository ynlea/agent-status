import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';
import 'release_provider.dart';
import 'status_repository.dart';

/// 全局远程升级进度状态（由后端持久化和实时推送驱动，切走页面或重开后自动恢复）。
class UpgradeState {
  const UpgradeState({
    this.byMachine = const {},
    this.dismissedIds = const {},
    this.loading = false,
  });

  final Map<String, MachineCommand> byMachine;
  final Set<String> dismissedIds;
  final bool loading;

  /// 当前仍在进行中的升级任务。
  List<MachineCommand> get activeCommands {
    final list = byMachine.values.where((c) => c.isActive).toList();
    list.sort(_compareUpgradeCommands);
    return list;
  }

  /// 面板可见的升级任务（所有进行中任务 + 未被手动关闭的近期结果）。
  List<MachineCommand> get visibleCommands {
    final list = byMachine.values
        .where((c) => c.isActive || !dismissedIds.contains(c.id))
        .toList();
    list.sort(_compareUpgradeCommands);
    return list;
  }

  bool get hasActive => byMachine.values.any((c) => c.isActive);

  MachineCommand? forMachine(String machineId) => byMachine[machineId];

  MachineCommand? visibleForMachine(String machineId) {
    final cmd = byMachine[machineId];
    if (cmd == null) return null;
    if (cmd.isActive || !dismissedIds.contains(cmd.id)) return cmd;
    return null;
  }

  UpgradeState copyWith({
    Map<String, MachineCommand>? byMachine,
    Set<String>? dismissedIds,
    bool? loading,
  }) {
    return UpgradeState(
      byMachine: byMachine ?? this.byMachine,
      dismissedIds: dismissedIds ?? this.dismissedIds,
      loading: loading ?? this.loading,
    );
  }
}

int _compareUpgradeCommands(MachineCommand a, MachineCommand b) {
  if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
  final at = a.updatedAt ?? a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
  final bt = b.updatedAt ?? b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
  return bt.compareTo(at);
}

class UpgradeRepository extends StateNotifier<UpgradeState> {
  UpgradeRepository(
    this._ref, {
    RestClient Function(String baseUrl, String apiKey)? clientFactory,
    Duration pollInterval = const Duration(seconds: 3),
    Duration statusSyncDelay = const Duration(milliseconds: 800),
  })  : _clientFactory = clientFactory ?? _defaultRestClient,
        _pollInterval = pollInterval,
        _statusSyncDelay = statusSyncDelay,
        super(const UpgradeState()) {
    _ref.listen<AppSettings>(settingsProvider, (prev, next) {
      if (prev?.baseUrl != next.baseUrl ||
          prev?.apiKey != next.apiKey ||
          prev?.demoMode != next.demoMode) {
        _epoch++;
        _mutationSeq++;
        _lastLocalTouchSeq.clear();
        _deletedMachinesSeq.clear();
        _activePoll?.cancel();
        _activePoll = null;
        _refreshStatusDebounce?.cancel();
        _refreshStatusDebounce = null;
        state = const UpgradeState();
        unawaited(syncFromServer());
      }
    });
    unawaited(syncFromServer());
  }

  static RestClient _defaultRestClient(String baseUrl, String apiKey) =>
      RestClient(baseUrl: baseUrl, apiKey: apiKey);

  final Ref _ref;
  final RestClient Function(String baseUrl, String apiKey) _clientFactory;
  final Duration _pollInterval;
  final Duration _statusSyncDelay;
  int _epoch = 0;
  int _mutationSeq = 0;
  final Map<String, int> _lastLocalTouchSeq = <String, int>{};
  final Map<String, int> _deletedMachinesSeq = <String, int>{};
  Timer? _activePoll;
  Timer? _refreshStatusDebounce;

  AppSettings get _settings => _ref.read(settingsProvider);

  RestClient? _client() {
    final s = _settings;
    if (!s.isConfigured || s.demoMode) return null;
    return _clientFactory(s.baseUrl, s.apiKey);
  }

  /// 从后端同步所有进行中及最近 15 分钟内的升级任务，确保页面离开后状态不丢失。
  Future<void> syncFromServer() async {
    final client = _client();
    if (client == null) {
      _syncPollTimer();
      return;
    }
    final gen = _epoch;
    final startMutationSeq = _mutationSeq;
    state = state.copyWith(loading: true);
    try {
      final list = await client.fetchCommands(
        type: 'self_update',
        recentSec: 900,
        limit: 100,
      );
      if (!mounted || gen != _epoch) return;

      final serverByMachine = <String, MachineCommand>{};
      for (final cmd in list) {
        if (!cmd.isSelfUpdate || cmd.machineId.isEmpty) continue;
        final existing = serverByMachine[cmd.machineId];
        if (existing == null || _shouldReplace(existing, cmd)) {
          serverByMachine[cmd.machineId] = cmd;
        }
      }

      final prevByMachine = state.byMachine;
      final merged = <String, MachineCommand>{};
      final nextDismissed = Set<String>.from(state.dismissedIds);
      var observedTerminalTransition = false;

      for (final entry in serverByMachine.entries) {
        final mid = entry.key;
        final serverCmd = entry.value;
        if ((_deletedMachinesSeq[mid] ?? 0) > startMutationSeq) {
          continue;
        }
        final prev = prevByMachine[mid];
        final chosen =
            (prev == null || _shouldReplace(prev, serverCmd)) ? serverCmd : prev;
        merged[mid] = chosen;
        if (chosen.isActive) {
          nextDismissed.remove(chosen.id);
        }
        if ((chosen.isSuccess || chosen.isRolledBack) &&
            prev != null &&
            (prev.isActive || prev.id != chosen.id)) {
          observedTerminalTransition = true;
        }
      }

      // 保留在本次拉取期间通过实时推送/本地入队写入的新设备指令，避免被旧快照抹掉。
      for (final entry in prevByMachine.entries) {
        final mid = entry.key;
        if (merged.containsKey(mid)) continue;
        final touched = _lastLocalTouchSeq[mid] ?? 0;
        final deleted = _deletedMachinesSeq[mid] ?? 0;
        if (touched > startMutationSeq && deleted <= touched) {
          merged[mid] = entry.value;
        }
      }

      state = state.copyWith(
        byMachine: merged,
        dismissedIds: nextDismissed,
        loading: false,
      );
      _syncPollTimer();
      if (observedTerminalTransition) {
        _scheduleStatusSync();
      }
    } catch (_) {
      if (!mounted || gen != _epoch) return;
      state = state.copyWith(loading: false);
    }
  }

  /// 接收 WebSocket 实时推送的 `command_updated` 事件。
  void onCommandUpdated(MachineCommand cmd) {
    if (!mounted) return;
    if (!cmd.isSelfUpdate || cmd.machineId.isEmpty) return;
    final prev = state.byMachine[cmd.machineId];
    if (prev != null && !_shouldReplace(prev, cmd)) {
      return;
    }
    _mutationSeq++;
    _lastLocalTouchSeq[cmd.machineId] = _mutationSeq;
    final nextMap = Map<String, MachineCommand>.from(state.byMachine)
      ..[cmd.machineId] = cmd;
    final nextDismissed = Set<String>.from(state.dismissedIds);
    if (cmd.isActive) {
      nextDismissed.remove(cmd.id);
    }
    state = state.copyWith(
      byMachine: nextMap,
      dismissedIds: nextDismissed,
    );
    _syncPollTimer();

    // 升级进入终态（成功或已回滚）时，延迟轻刷新设备版本号与发行信息。
    if (cmd.isTerminal && (prev == null || prev.isActive)) {
      _scheduleStatusSync();
    }
  }

  /// 发起单台设备的后端托管升级。
  Future<MachineCommand> startSingleUpgrade({
    required Machine machine,
    String targetVersion = '',
    String sha256 = '',
  }) async {
    final client = _client();
    if (client == null) {
      throw Exception('当前无法执行远程升级');
    }
    final gen = _epoch;
    final cmd = await client.enqueueCommandFull(
      machineId: machine.machineId,
      app: 'monitor',
      type: 'self_update',
      payload: {
        if (targetVersion.trim().isNotEmpty)
          'target_version': targetVersion.trim(),
        if (sha256.trim().isNotEmpty) 'sha256': sha256.trim(),
      },
    );
    if (mounted && gen == _epoch) {
      onCommandUpdated(cmd);
    }
    return cmd;
  }

  /// 一次性提交多台设备给后端托管升级，离开页面或关闭客户端后仍由后端持续推进。
  Future<BatchUpgradeResult> startBatchUpgrade({
    required List<Machine> targets,
    required ReleaseInfo latest,
  }) async {
    final client = _client();
    if (client == null) {
      throw Exception('当前无法执行远程升级');
    }
    final gen = _epoch;
    final defaultTag = latest.tag.isNotEmpty ? latest.tag : latest.version;
    final items = <Map<String, dynamic>>[];
    for (final m in targets) {
      final eval = evaluateMonitorUpgrade(m, latest);
      items.add({
        'machine_id': m.machineId,
        if (eval.targetTag.isNotEmpty)
          'target_version': eval.targetTag
        else if (defaultTag.isNotEmpty)
          'target_version': defaultTag,
        if (eval.remoteSha256.isNotEmpty) 'sha256': eval.remoteSha256,
      });
    }
    final res = await client.startBatchUpgrade(
      targets: items,
      targetVersion: defaultTag,
    );
    if (mounted && gen == _epoch) {
      for (final cmd in res.commands) {
        onCommandUpdated(cmd);
      }
    }
    return res;
  }

  void dismissCommand(String commandId) {
    if (commandId.isEmpty) return;
    final nextDismissed = Set<String>.from(state.dismissedIds)..add(commandId);
    state = state.copyWith(dismissedIds: nextDismissed);
  }

  void dismissFinished() {
    final nextDismissed = Set<String>.from(state.dismissedIds);
    for (final c in state.byMachine.values) {
      if (c.isTerminal) {
        nextDismissed.add(c.id);
      }
    }
    state = state.copyWith(dismissedIds: nextDismissed);
  }

  void onMachineDeleted(String machineId) {
    if (!mounted) return;
    _mutationSeq++;
    _deletedMachinesSeq[machineId] = _mutationSeq;
    if (!state.byMachine.containsKey(machineId)) return;
    final nextMap = Map<String, MachineCommand>.from(state.byMachine)
      ..remove(machineId);
    state = state.copyWith(byMachine: nextMap);
    _syncPollTimer();
  }

  bool _shouldReplace(MachineCommand prev, MachineCommand next) {
    if (prev.id == next.id) {
      // 同一条指令：终态不被迟到的进行中事件覆盖；其余按更新时间或阶段/进度前进覆盖。
      if (prev.isTerminal && next.isActive) return false;
      if (prev.isActive && next.isTerminal) return true;
      final pu = prev.updatedAt;
      final nu = next.updatedAt;
      if (pu != null && nu != null) {
        if (nu.isBefore(pu)) return false;
        if (nu.isAfter(pu)) return true;
      } else if (pu != null && nu == null) {
        return false;
      }
      if (prev.isActive && next.isActive) {
        final ps = prev.upgradeStepIndex;
        final ns = next.upgradeStepIndex;
        if (ns < ps) return false;
        if (ns == ps && next.progress < prev.progress) return false;
      }
      return true;
    }
    // 不同指令：创建时间严格更早的旧指令不能覆盖新指令；否则活跃指令优先。
    final pc = prev.createdAt;
    final nc = next.createdAt;
    if (pc != null && nc != null) {
      if (nc.isBefore(pc)) return false;
      if (nc.isAfter(pc)) return true;
    }
    if (prev.isActive != next.isActive) {
      return next.isActive;
    }
    final pt = pc ?? DateTime.fromMillisecondsSinceEpoch(0);
    final nt = nc ?? DateTime.fromMillisecondsSinceEpoch(0);
    return !nt.isBefore(pt);
  }

  void _syncPollTimer() {
    if (!mounted) return;
    if (state.hasActive && _client() != null) {
      _activePoll ??= Timer.periodic(
        _pollInterval,
        (_) {
          if (!mounted) return;
          unawaited(syncFromServer());
        },
      );
    } else {
      _activePoll?.cancel();
      _activePoll = null;
    }
  }

  void _scheduleStatusSync() {
    final gen = _epoch;
    _refreshStatusDebounce?.cancel();
    _refreshStatusDebounce = Timer(_statusSyncDelay, () {
      if (!mounted || gen != _epoch) return;
      unawaited(_ref.read(statusRepositoryProvider.notifier).softRefresh());
      _ref.invalidate(latestReleaseProvider);
    });
  }

  @override
  void dispose() {
    _epoch++;
    _activePoll?.cancel();
    _refreshStatusDebounce?.cancel();
    super.dispose();
  }
}

final upgradeRepositoryProvider =
    StateNotifierProvider<UpgradeRepository, UpgradeState>(
  (ref) => UpgradeRepository(ref),
);
