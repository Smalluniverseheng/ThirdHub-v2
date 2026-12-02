// file: lib/core/schedule/scheduled_task.dart
import 'dart:async';

/// 可被帧预算调度器分步执行的最小工作单元。
abstract class ScheduledTask {
  const ScheduledTask();

  /// 任务唯一标识；调度器按 key 合并重复入队。
  String get key;

  /// 优先级，越大越先执行。
  int get priority;

  /// 执行一小步，返回 true 表示整件事已经做完。
  bool step();

  /// 请求取消；实现方需保证之后 step() 不再产生副作用。
  void cancel();

  bool get isCanceled;
}

/// 可变进度收在一个私有对象里，使对外字段与持有引用全部 final。
class _CallbackTaskState {
  int index = 0;
  bool canceled = false;
}

/// 把一个 Iterable 的闭包序列包装成分步任务（单测与轻量场景用）。
class CallbackTask extends ScheduledTask {
  CallbackTask({
    required this.key,
    this.priority = 0,
    required Iterable<void Function()> steps,
  })  : _steps = List<void Function()>.unmodifiable(steps),
        _state = _CallbackTaskState();

  @override
  final String key;
  @override
  final int priority;
  final List<void Function()> _steps;
  final _CallbackTaskState _state;

  @override
  bool get isCanceled => _state.canceled;

  @override
  void cancel() {
    _state.canceled = true;
  }

  @override
  bool step() {
    if (_state.canceled) return true;
    if (_state.index >= _steps.length) return true;
    _steps[_state.index]();
    _state.index += 1;
    return _state.index >= _steps.length;
  }

  // 调度器按 key 合并，相等判定必须与 key 一致，hashCode 也必须同源。
  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is CallbackTask && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// 调用方持有的任务句柄；由调度器构造并完成。
class TaskHandle {
  TaskHandle(this._task, this._completer, this._onCancel) {
    // 失败态即使暂时无人 await 也不应被当作未处理异常；
    // catchError 只挂一个空监听，不影响其它监听者继续收到 error。
    _completer.future.catchError((Object _) {});
  }

  final ScheduledTask _task;
  final Completer<void> _completer;
  final void Function() _onCancel;

  ScheduledTask get task => _task;
  String get key => _task.key;
  Future<void> get done => _completer.future;
  bool get isDone => _completer.isCompleted;

  void cancel() => _onCancel();

  // 同 key 只会存在一个 handle，按 key 比较让调用方也能安全去重。
  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is TaskHandle && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'TaskHandle($key, isDone: $isDone)';
}
