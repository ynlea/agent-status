import 'dart:async';

class _CoalescedSlot<T> {
  _CoalescedSlot({
    required this.confirmed,
    required this.desired,
    required this.applyLocal,
    required this.execute,
    required this.onError,
    this.equals,
  });

  T confirmed;
  T desired;
  void Function(T value) applyLocal;
  Future<void> Function(T value) execute;
  void Function(Object error, T rolledBackValue) onError;
  bool Function(T a, T b)? equals;
  bool running = false;
  final List<Completer<bool>> waiters = <Completer<bool>>[];

  bool isSame(T a, T b) => equals != null ? equals!(a, b) : a == b;
}

/// 按 key 串行化乐观写入并在快速连点时合并为最新目标状态。
///
/// - 不同 key 互不阻塞、独立并发执行；
/// - 同一 key 在前次请求未返回时再次提交，会立即刷新本地乐观态，并在前次结束后仅发送最新目标值；
/// - 若最终目标值提交失败，仅按该 key 的最后一次服务端确认态执行单条回滚，避免误伤其他并发开关；
/// - 暴露 [reapplyAll] 供后台刷新 / WS 推送回写状态后叠加未落盘意图，防止界面短暂弹回旧值。
class OptimisticIntentCoalescer<T> {
  final Map<String, _CoalescedSlot<T>> _slots = <String, _CoalescedSlot<T>>{};
  bool _disposed = false;

  bool hasPending(String key) => _slots.containsKey(key);

  bool get hasAnyPending => _slots.isNotEmpty;

  T? pendingValue(String key) => _slots[key]?.desired;

  /// 将当前所有仍在同步中的期望状态重新叠加到最新状态快照上。
  void reapplyAll() {
    if (_disposed || _slots.isEmpty) return;
    for (final slot in List<_CoalescedSlot<T>>.from(_slots.values)) {
      slot.applyLocal(slot.desired);
    }
  }

  /// 释放队列并结束挂起中的等待者。
  void dispose() {
    _disposed = true;
    for (final slot in _slots.values) {
      for (final c in slot.waiters) {
        if (!c.isCompleted) c.complete(false);
      }
      slot.waiters.clear();
    }
    _slots.clear();
  }

  /// 提交一次乐观变更：同步更新本地 UI，再异步串行落盘最新目标值。
  Future<bool> submit({
    required String key,
    required T currentConfirmed,
    required T desired,
    required void Function(T value) applyLocal,
    required Future<void> Function(T value) execute,
    required void Function(Object error, T rolledBackValue) onError,
    bool Function(T a, T b)? equals,
  }) {
    if (_disposed) return Future<bool>.value(false);

    var slot = _slots[key];
    if (slot == null) {
      slot = _CoalescedSlot<T>(
        confirmed: currentConfirmed,
        desired: desired,
        applyLocal: applyLocal,
        execute: execute,
        onError: onError,
        equals: equals,
      );
      _slots[key] = slot;
    } else {
      slot.desired = desired;
      slot.applyLocal = applyLocal;
      slot.execute = execute;
      slot.onError = onError;
      slot.equals = equals;
    }

    // 同步切换本地状态，确保点击当帧即生效。
    slot.applyLocal(desired);

    final completer = Completer<bool>();
    slot.waiters.add(completer);

    if (!slot.running) {
      unawaited(_drain(key, slot));
    }
    return completer.future;
  }

  Future<void> _drain(String key, _CoalescedSlot<T> slot) async {
    slot.running = true;
    var ok = true;
    try {
      while (!_disposed) {
        final target = slot.desired;
        try {
          await slot.execute(target);
          if (_disposed) {
            ok = false;
            break;
          }
          slot.confirmed = target;
          if (slot.isSame(slot.desired, target)) {
            ok = true;
            break;
          }
        } catch (err) {
          if (_disposed) {
            ok = false;
            break;
          }
          // 若请求失败前用户已改点到新目标：若恰好回到服务端确认态则静默对齐，否则继续尝试最新目标。
          if (!slot.isSame(slot.desired, target)) {
            if (slot.isSame(slot.desired, slot.confirmed)) {
              slot.applyLocal(slot.confirmed);
              ok = true;
              break;
            }
            continue;
          }
          slot.applyLocal(slot.confirmed);
          ok = false;
          slot.onError(err, slot.confirmed);
          break;
        }
      }
    } finally {
      slot.running = false;
      if (identical(_slots[key], slot)) {
        _slots.remove(key);
      }
      final pending = List<Completer<bool>>.from(slot.waiters);
      slot.waiters.clear();
      for (final c in pending) {
        if (!c.isCompleted) c.complete(ok);
      }
    }
  }
}
