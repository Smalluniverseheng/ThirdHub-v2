// file: lib/core/download/download_task.dart
//
// 纯 Dart，无 Flutter / 第三方依赖，可在 `dart test` 下直接跑。

/// 任务状态。终态：done / failed / canceled。
enum TaskState { pending, running, paused, done, failed, canceled }

/// 取消信号专用异常。runner 应当在合适的检查点主动抛出它，
/// 这样 `await` 链上任何一层都能感知"是被取消，而不是业务失败"。
class CanceledException implements Exception {
  const CanceledException([this.message = 'operation canceled']);

  final String message;

  @override
  String toString() => 'CanceledException: $message';
}

/// 可以被多个任务共享的取消令牌。
///
/// 典型用法：一个页面的 scope 持有一个 token，页面销毁时 `cancel()` 一次，
/// 页面内排队/在跑的任务全部失效（不需要逐个取消）。
class CancellationToken {
  bool _canceled = false;

  bool get isCanceled => _canceled;

  void cancel() {
    _canceled = true;
  }

  void throwIfCanceled() {
    if (_canceled) {
      throw const CanceledException();
    }
  }
}

/// 下载任务快照对象，**完全不可变**：所有变更都通过 [copyWith] 产出新实例，
/// 便于直接把旧实例丢给 UI 做 diff，不用担心被后台线程偷偷改掉。
///
/// 注意 [==] 的语义：它比较的是**全字段**（含 state / doneBytes / attempt），
/// 也就是说 `key` 相同**不代表**两个任务相等——同一个 key 的任务从 pending
/// 走到 running 再到 50% 是三个不同的对象。本类刻意不做"只按 key 比较"的
/// 等价实现，因为那样会让 `Set` / `ValueNotifier` / `AnimatedSwitcher`
/// 把状态变化当成"没变化"而丢掉重建。
class DownloadTask {
  const DownloadTask({
    required this.key,
    required this.sourceRef,
    required this.totalBytes,
    this.doneBytes = 0,
    this.priority = 0,
    this.attempt = 0,
    this.state = TaskState.pending,
    this.error,
  });

  /// 任务唯一标识（例如 `episode:1001`）。同一个 key 全队列只会有一份。
  final String key;

  /// 下载源引用（URL / 本地导出标识 / 业务侧 id），runner 自己解释。
  final String sourceRef;

  final int totalBytes;
  final int doneBytes;

  /// 数值越大越优先。插队只影响"下一个被调度谁"，不打断已在跑的。
  final int priority;

  /// 已经失败过的次数（0 表示首次尝试）。
  final int attempt;

  final TaskState state;

  /// 最近一次失败原因，成功/未失败时为 null。
  final Object? error;

  bool get isTerminal =>
      state == TaskState.done ||
      state == TaskState.failed ||
      state == TaskState.canceled;

  /// 进度百分比（0~100 的整数）。total 未知或为 0 时按 0 处理，避免除零。
  int get percent {
    if (totalBytes <= 0) {
      return state == TaskState.done ? 100 : 0;
    }
    final p = doneBytes * 100 ~/ totalBytes;
    if (p < 0) {
      return 0;
    }
    return p > 100 ? 100 : p;
  }

  /// [error] 无法用"传 null 表示清空"来区分，因为 null 是合法值，
  /// 所以显式给了 [clearError] 开关。
  DownloadTask copyWith({
    String? key,
    String? sourceRef,
    int? totalBytes,
    int? doneBytes,
    int? priority,
    int? attempt,
    TaskState? state,
    Object? error,
    bool clearError = false,
  }) {
    return DownloadTask(
      key: key ?? this.key,
      sourceRef: sourceRef ?? this.sourceRef,
      totalBytes: totalBytes ?? this.totalBytes,
      doneBytes: doneBytes ?? this.doneBytes,
      priority: priority ?? this.priority,
      attempt: attempt ?? this.attempt,
      state: state ?? this.state,
      error: clearError ? null : (error ?? this.error),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is DownloadTask &&
        other.key == key &&
        other.sourceRef == sourceRef &&
        other.totalBytes == totalBytes &&
        other.doneBytes == doneBytes &&
        other.priority == priority &&
        other.attempt == attempt &&
        other.state == state &&
        other.error == error;
  }

  @override
  int get hashCode => Object.hash(
        key,
        sourceRef,
        totalBytes,
        doneBytes,
        priority,
        attempt,
        state,
        error,
      );

  @override
  String toString() =>
      'DownloadTask($key, $state, $doneBytes/$totalBytes, p=$priority, '
      'attempt=$attempt${error == null ? '' : ', error=$error'})';
}
