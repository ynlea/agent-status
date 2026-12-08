import 'dart:async';
import 'dart:collection';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 统计类页面可选定时自动刷新周期（默认关闭，离开当前页面后自动失效重置）。
enum PageAutoRefreshInterval {
  off(null, '关闭自动刷新', '自动'),
  sec30(Duration(seconds: 30), '每 30 秒', '30s'),
  min1(Duration(minutes: 1), '每 1 分钟', '1m'),
  min5(Duration(minutes: 5), '每 5 分钟', '5m');

  const PageAutoRefreshInterval(
    this.duration,
    this.labelZh,
    this.shortLabel,
  );

  final Duration? duration;
  final String labelZh;
  final String shortLabel;

  bool get isEnabled => duration != null;
}

/// 全局交互让路闸门：
/// - 滚动、拖拽、页签切换等交互进行中时，暂缓静默刷新对状态树的写入
/// - 同一业务键在交互期间多次到达的静默更新自动覆盖合并，仅保留最新一份
/// - 交互停稳并经过短暂稳定窗口后，按帧空闲时机无感落盘到界面
class UiInteractionGate {
  UiInteractionGate({
    this.settleDelay = const Duration(milliseconds: 120),
    this.scrollWatchdog = const Duration(milliseconds: 220),
    this.safetyReleaseDelay = const Duration(milliseconds: 2500),
  });

  static final UiInteractionGate instance = UiInteractionGate();

  final Duration settleDelay;
  final Duration scrollWatchdog;
  final Duration safetyReleaseDelay;

  final LinkedHashMap<String, VoidCallback> _pendingCommits =
      LinkedHashMap<String, VoidCallback>();

  bool _scrolling = false;
  int _interactionDepth = 0;
  Timer? _scrollWatchdogTimer;
  Timer? _settleTimer;
  Timer? _safetyTimer;
  bool _flushing = false;

  /// 当前是否正处于滚动、转场或刚结束的稳定缓冲期。
  bool get isBusy =>
      _scrolling || _interactionDepth > 0 || _settleTimer != null;

  int get pendingCount => _pendingCommits.length;

  /// 标记非滚动类交互（如页签转场动画）开始。
  void beginInteraction() {
    _interactionDepth++;
    _settleTimer?.cancel();
    _settleTimer = null;
    _armSafetyTimer();
  }

  /// 标记非滚动类交互结束。
  void endInteraction() {
    if (_interactionDepth > 0) {
      _interactionDepth--;
    }
    if (_interactionDepth == 0 && !_scrolling) {
      _safetyTimer?.cancel();
      _safetyTimer = null;
      _scheduleSettleFlush();
    }
  }

  /// 监听子树滚动通知，滚动期间暂缓静默状态提交，停稳后自动释放。
  void onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification) {
      _markScrollingActive();
    } else if (notification is ScrollUpdateNotification) {
      if ((notification.scrollDelta ?? 0).abs() > 0.01) {
        _markScrollingActive();
      }
    } else if (notification is ScrollEndNotification) {
      _markScrollingEnded();
    }
  }

  void _markScrollingActive() {
    _scrolling = true;
    _settleTimer?.cancel();
    _settleTimer = null;
    _scrollWatchdogTimer?.cancel();
    _scrollWatchdogTimer = Timer(scrollWatchdog, _markScrollingEnded);
    _armSafetyTimer();
  }

  void _markScrollingEnded() {
    _scrollWatchdogTimer?.cancel();
    _scrollWatchdogTimer = null;
    if (!_scrolling) return;
    _scrolling = false;
    if (_interactionDepth == 0) {
      _safetyTimer?.cancel();
      _safetyTimer = null;
      _scheduleSettleFlush();
    }
  }

  void _armSafetyTimer() {
    _safetyTimer?.cancel();
    _safetyTimer = Timer(safetyReleaseDelay, () {
      _safetyTimer = null;
      _scrollWatchdogTimer?.cancel();
      _scrollWatchdogTimer = null;
      _scrolling = false;
      _interactionDepth = 0;
      _scheduleSettleFlush();
    });
  }

  void _scheduleSettleFlush() {
    if (_pendingCommits.isEmpty) {
      _settleTimer?.cancel();
      _settleTimer = null;
      return;
    }
    _settleTimer?.cancel();
    if (settleDelay <= Duration.zero) {
      _settleTimer = null;
      _flushPending();
      return;
    }
    _settleTimer = Timer(settleDelay, () {
      _settleTimer = null;
      if (_scrolling || _interactionDepth > 0) return;
      _flushPending();
    });
  }

  /// 在空闲时立即提交，在交互期间按 key 合并暂存、待停稳后提交。
  void runWhenIdle(String key, VoidCallback commit) {
    if (!isBusy) {
      commit();
      return;
    }
    // 同 key 仅保留最新一次提交，避免停稳后连续触发多次重绘。
    _pendingCommits.remove(key);
    _pendingCommits[key] = commit;
  }

  /// 丢弃尚未落地的暂存提交（如页面切换筛选、销毁或主动刷新覆盖时调用）。
  void cancelPending(String key) {
    _pendingCommits.remove(key);
  }

  void _flushPending() {
    if (_flushing || _pendingCommits.isEmpty) return;
    _flushing = true;
    try {
      while (_pendingCommits.isNotEmpty) {
        if (_scrolling || _interactionDepth > 0) {
          return;
        }
        final firstKey = _pendingCommits.keys.first;
        final task = _pendingCommits.remove(firstKey);
        if (task == null) continue;
        // 若当前已绑定 Flutter 调度器且不在持久帧期间，直接提交；
        // 若正在构建/绘制帧内，延迟到帧尾再提交，避免触发 setState-during-build。
        if (_isInTransientOrBuildPhase()) {
          SchedulerBinding.instance.addPostFrameCallback((_) {
            if (_scrolling || _interactionDepth > 0) {
              _pendingCommits.remove(firstKey);
              _pendingCommits[firstKey] = task;
              return;
            }
            task();
          });
        } else {
          task();
        }
      }
    } finally {
      _flushing = false;
    }
  }

  bool _isInTransientOrBuildPhase() {
    try {
      final phase = SchedulerBinding.instance.schedulerPhase;
      return phase == SchedulerPhase.persistentCallbacks ||
          phase == SchedulerPhase.midFrameMicrotasks;
    } catch (_) {
      return false;
    }
  }

  /// 供单元测试隔离清理全局状态。
  void resetForTest() {
    _scrollWatchdogTimer?.cancel();
    _scrollWatchdogTimer = null;
    _settleTimer?.cancel();
    _settleTimer = null;
    _safetyTimer?.cancel();
    _safetyTimer = null;
    _scrolling = false;
    _interactionDepth = 0;
    _flushing = false;
    _pendingCommits.clear();
  }
}

/// 实时静默刷新限频与防重叠控制器：
/// - 合并短时间内的连续推送（防抖）
/// - 限制两次自动静默刷新的最小冷却间隔，防止高频上报拖垮客户端与服务端
/// - 保证同一时间最多只有一轮静默刷新在途，期间到达的新信号自动合并为收尾补刷一次
class LiveRefreshGate {
  LiveRefreshGate({
    required Duration debounce,
    Duration? minInterval,
    DateTime Function()? now,
  })  : _debounce = debounce,
        _minInterval = minInterval ??
            (debounce < const Duration(milliseconds: 250)
                ? debounce
                : const Duration(seconds: 6)),
        _now = now ?? DateTime.now;

  final Duration _debounce;
  final Duration _minInterval;
  final DateTime Function() _now;

  Timer? _timer;
  bool _inFlight = false;
  bool _pendingAfterFlight = false;
  DateTime? _lastCompletedAt;
  bool _disposed = false;

  bool get isInFlight => _inFlight;
  bool get hasPending => _pendingAfterFlight || (_timer?.isActive ?? false);

  /// 预约一次静默刷新；若已在途则仅记脏，待本次完成后按冷却自动补刷。
  void schedule(
    VoidCallback trigger, {
    Duration? minIntervalOverride,
  }) {
    if (_disposed) return;
    if (_inFlight) {
      _pendingAfterFlight = true;
      return;
    }
    final cooldown = minIntervalOverride ?? _minInterval;
    var delay = _debounce;
    if (_lastCompletedAt != null && cooldown > Duration.zero) {
      final elapsed = _now().difference(_lastCompletedAt!);
      final remaining = cooldown - elapsed;
      if (remaining > delay) {
        delay = remaining;
      }
    }
    _timer?.cancel();
    _timer = Timer(delay, () {
      _timer = null;
      if (_disposed) return;
      trigger();
    });
  }

  /// 尝试进入在途态；若已有刷新在途则返回 false 并记待补刷。
  bool tryBegin() {
    if (_disposed) return false;
    if (_inFlight) {
      _pendingAfterFlight = true;
      return false;
    }
    _timer?.cancel();
    _timer = null;
    _inFlight = true;
    _pendingAfterFlight = false;
    return true;
  }

  /// 结束本次在途刷新；若在途期间收到新事件，按冷却自动预约一次收尾补刷。
  void markCompleted({
    required VoidCallback onPending,
    bool updateCooldown = true,
    Duration? minIntervalOverride,
  }) {
    _inFlight = false;
    if (updateCooldown) {
      _lastCompletedAt = _now();
    }
    if (!_disposed && _pendingAfterFlight) {
      _pendingAfterFlight = false;
      schedule(onPending, minIntervalOverride: minIntervalOverride);
    }
  }

  /// 记录外部主动刷新完成时间，避免刚手动刷新完紧接着又触发自动冷却刷新。
  void markExternalRefreshCompleted() {
    _lastCompletedAt = _now();
  }

  /// 取消预约中的定时器和待补刷标记（如页面隐藏、切换筛选或手动刷新接管时）。
  void cancelPending() {
    _timer?.cancel();
    _timer = null;
    _pendingAfterFlight = false;
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _pendingAfterFlight = false;
  }
}
