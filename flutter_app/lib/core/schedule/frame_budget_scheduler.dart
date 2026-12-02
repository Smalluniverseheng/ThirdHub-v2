// file: lib/core/schedule/frame_budget_scheduler.dart
import 'dart:async';
import 'dart:collection';

import 'scheduled_task.dart';

/// 不可变统计快照；每次读取 stats 都是当下的一份拷贝。
class SchedulerStats {
  const SchedulerStats({
    this.frames = 0,
    this.steps = 0,
    this.overrunFrames = 0,
    this.starvedFrames = 0,
  });

  /// 真正开始处理过待办任务的帧数（空队列 onFrame 不计数）。
  final int frames;
  final int steps;
  final int overrunFrames;

  /// 累计的「任务 × 帧」饥饿次数。
  final int starvedFrames;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SchedulerStats &&
          other.frames == frames &&
          other.steps == steps &&
          other.overrunFrames == overrunFrames &&
          other.starvedFrames == starvedFrames;

  @override
  int get hashCode => frames.hashCode ^
      steps.hashCode ^
      overrunFrames.hashCode ^
      starvedFrames.hashCode;

  @override
  String toString() =>
      'SchedulerStats(frames: $frames, steps: $steps, '
      'overrunFrames: $overrunFrames, starvedFrames: $starvedFrames)';
}

class _MutableStats {
  int frames = 0;
  int steps = 0;
  int overrunFrames = 0;
  int starvedFrames = 0;
}

class _SchedulerState {
  bool disposed = false;
}

class _Entry {
  _Entry(this.task, this.handle, this.completer);

  final ScheduledTask task;
  final TaskHandle handle;
  final Completer<void> completer;

  int starvedFrames = 0;
  bool boosted = false;
  bool servedThisFrame = false;
}

/// 与宿主解耦的帧预算调度器：宿主只需每帧调用 [onFrame]。
class FrameBudgetScheduler {
  FrameBudgetScheduler({
    required this.nowMicros,
    this.frameBudgetMicros = 8000,
    this.maxStepsPerFrame = 64,
    this.minStepMicros = 0,
    this.starvationFrames = 3,
  })  : assert(maxStepsPerFrame > 0, 'maxStepsPerFrame must be positive'),
        assert(starvationFrames > 0, 'starvationFrames must be positive');

  final int Function() nowMicros;
  final int frameBudgetMicros;
  final int maxStepsPerFrame;
  final int minStepMicros;
  final int starvationFrames;

  final ListQueue<_Entry> _pending = ListQueue<_Entry>();
  final Map<String, _Entry> _byKey = <String, _Entry>{};
  final _MutableStats _stats = _MutableStats();
  final _SchedulerState _state = _SchedulerState();

  /// 一个远超正常优先级的固定档位；只用于临时提权。
  static const int _boostPriority = 1 << 62;

  bool get hasPending => _pending.isNotEmpty;
  int get pendingCount => _pending.length;

  SchedulerStats get stats => SchedulerStats(
        frames: _stats.frames,
        steps: _stats.steps,
        overrunFrames: _stats.overrunFrames,
        starvedFrames: _stats.starvedFrames,
      );

  /// 同 key 重复入队直接返回原 handle，第二个任务根本不会被排队。
  TaskHandle schedule(ScheduledTask task) {
    if (_state.disposed) {
      throw StateError('FrameBudgetScheduler has been disposed.');
    }
    final existing = _byKey[task.key];
    if (existing != null) return existing.handle;

    final completer = Completer<void>();
    late final _Entry entry;
    final handle = TaskHandle(task, completer, () => _cancelEntry(entry));
    entry = _Entry(task, handle, completer);
    _byKey[task.key] = entry;
    _pending.add(entry);
    return handle;
  }

  /// 宿主在每帧回调里调用；[budgetMicros] 是这一帧可用的微秒数。
  void onFrame(int budgetMicros) {
    if (_state.disposed || _pending.isEmpty) return;

    final startMicros = nowMicros();
    _stats.frames += 1;
    final frameEntries = _pending.toList();
    for (final entry in frameEntries) {
      if (entry.task.isCanceled) {
        _cancelEntry(entry);
        continue;
      }
      entry.servedThisFrame = false;
    }

    var stepsThisFrame = 0;
    while (stepsThisFrame < maxStepsPerFrame && _pending.isNotEmpty) {
      // 关键：先算剩余预算，再决定要不要迈出下一步。
      final remaining = budgetMicros - (nowMicros() - startMicros);
      if (remaining <= 0 || remaining < minStepMicros) break;

      final entry = _pickNext();
      if (entry == null) break;

      entry.servedThisFrame = true;
      entry.starvedFrames = 0;
      entry.boosted = false; // 提权只覆盖一步，随后恢复原优先级。
      stepsThisFrame += 1;
      _stats.steps += 1;

      bool finished;
      try {
        finished = entry.task.step();
      } catch (error, stackTrace) {
        _failEntry(entry, error, stackTrace);
        continue; // 只淘汰出错的任务，本帧继续跑别的。
      }

      if (entry.task.isCanceled) {
        _cancelEntry(entry);
      } else if (finished) {
        _finishEntry(entry);
      }
    }

    final elapsedMicros = nowMicros() - startMicros;
    if (stepsThisFrame > 0 && elapsedMicros > budgetMicros) {
      _stats.overrunFrames += 1;
    }

    for (final entry in frameEntries) {
      if (!_pending.contains(entry)) continue;
      if (!entry.servedThisFrame) {
        entry.starvedFrames += 1;
        _stats.starvedFrames += 1;
        if (entry.starvedFrames >= starvationFrames) entry.boosted = true;
      }
    }
  }

  /// 取消当前所有待办任务；已完成的任务不受影响。
  void cancelAll() {
    for (final entry in _pending.toList()) {
      _cancelEntry(entry);
    }
  }

  /// 释放调度器：之后 schedule 抛 StateError，onFrame 静默 no-op。
  void dispose() {
    if (_state.disposed) return;
    _state.disposed = true;
    cancelAll();
  }

  _Entry? _pickNext() {
    _Entry? best;
    for (final entry in _pending) {
      if (entry.task.isCanceled) continue;
      final bestPriority = best == null ? null : _priorityOf(best);
      final priority = _priorityOf(entry);
      if (bestPriority == null || priority > bestPriority) best = entry;
    }
    return best;
  }

  static int _priorityOf(_Entry entry) =>
      entry.boosted ? _boostPriority : entry.task.priority;

  void _finishEntry(_Entry entry) {
    _byKey.remove(entry.task.key);
    _pending.remove(entry);
    if (!entry.completer.isCompleted) entry.completer.complete();
  }

  void _cancelEntry(_Entry entry) {
    if (!_byKey.containsKey(entry.task.key)) {
      if (!entry.completer.isCompleted) entry.completer.complete();
      return;
    }
    _byKey.remove(entry.task.key);
    _pending.remove(entry);
    _safeCancel(entry.task);
    if (!entry.completer.isCompleted) entry.completer.complete();
  }

  void _failEntry(_Entry entry, Object error, StackTrace stackTrace) {
    _byKey.remove(entry.task.key);
    _pending.remove(entry);
    _safeCancel(entry.task);
    if (!entry.completer.isCompleted) {
      entry.completer.completeError(error, stackTrace);
    }
  }

  static void _safeCancel(ScheduledTask task) {
    if (task.isCanceled) return;
    try {
      task.cancel();
    } catch (_) {
      // 取消阶段再次抛错也不能覆盖原本的 succeed/failed 结果。
      return;
    }
  }
}
