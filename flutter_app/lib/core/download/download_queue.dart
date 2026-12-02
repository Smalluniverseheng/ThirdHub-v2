// file: lib/core/download/download_queue.dart
//
// 纯 Dart，无 Flutter / 第三方依赖。

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'download_task.dart';

/// 真正的下载动作，由外部注入。测试里换成"手动放行"的假实现即可，
/// 队列本身永远不碰网络 / 文件系统。
typedef TaskRunner = Future<void> Function(
  DownloadTask task,
  void Function(int done, int total) onProgress,
  CancellationToken token,
);

/// 可取消的定时器（[Timer] 的窄接口，方便测试替换成假实现）。
abstract class DownloadTimer {
  void cancel();
}

/// 时间源。**所有**延时（退避、进度节流）都走它，生产用 [SystemDownloadClock]，
/// 测试注入假时钟即可"时间旅行"，不需要真的 sleep。
abstract class DownloadClock {
  DateTime now();

  DownloadTimer schedule(Duration delay, void Function() callback);
}

class _SystemDownloadTimer implements DownloadTimer {
  _SystemDownloadTimer(this._timer);

  final Timer _timer;

  @override
  void cancel() => _timer.cancel();
}

/// 默认实现：系统时钟 + [Timer]。
class SystemDownloadClock implements DownloadClock {
  const SystemDownloadClock();

  @override
  DateTime now() => DateTime.now();

  @override
  DownloadTimer schedule(Duration delay, void Function() callback) =>
      _SystemDownloadTimer(Timer(delay, callback));
}

class _Entry {
  _Entry({
    required this.key,
    required this.task,
    required this.seq,
  });

  final String key;

  /// 当前快照。每次变更都整体替换，不原地改字段。
  DownloadTask task;

  /// 入队序号，用于同优先级 FIFO。
  final int seq;

  final Completer<void> completer = Completer<void>();

  CancellationToken? token;

  /// 当前这一"轮"执行的 id。runner 的迟到回调靠它判定是否还属于本轮。
  int? runId;

  /// 是否正占着一个并发槽。归还必须幂等，见 [_releaseSlot]。
  bool slotHeld = false;

  /// 退避期结束前为 false，此时不参与调度（自然也就不占槽）。
  bool retryReady = true;

  DownloadTimer? backoff;

  /// 上一次真正发给 UI 的进度时间 / 百分比，用于节流。
  DateTime? lastEmitAt;
  int lastEmitPct = 0;

  /// 上一次通过 stream 发出的快照，用来做"只在状态变化时发"的去重。
  DownloadTask? lastEmitted;
}

/// 下载 / 预缓存任务队列。
///
/// 设计取舍：
/// * 插队不抢占：正在跑的下载如果被打断重来，已消耗的字节全废，插队收益为负；
///   所以 [DownloadTask.priority] 只影响"下一个空出来的槽给谁"。
/// * 进度不走 stream：进度是高频数据（几十次/秒），走 [changes] 会把 UI 拖死，
///   只走 [onProgress] 回调；[changes] 只承载状态/重试次数的变化。
class DownloadQueue {
  DownloadQueue({
    required TaskRunner runner,
    int maxConcurrent = 2,
    int maxAttempts = 3,
    DownloadClock? clock,
    this.onProgress,
    this.progressInterval = const Duration(milliseconds: 200),
    this.progressDeltaPercent = 1,
  })  : assert(maxConcurrent > 0, 'maxConcurrent 必须大于 0'),
        assert(maxAttempts > 0, 'maxAttempts 必须大于 0'),
        _runner = runner,
        _maxConcurrent = maxConcurrent,
        _maxAttempts = maxAttempts,
        _clock = clock ?? const SystemDownloadClock();

  static const int _maxBackoffMs = 8000;
  static const int _backoffBaseMs = 400;

  final TaskRunner _runner;
  final int _maxConcurrent;
  final int _maxAttempts;
  final DownloadClock _clock;

  /// 进度回调（已被节流）。异常在内部吞掉，避免 UI 抛错污染调度。
  final void Function(DownloadTask task)? onProgress;
  final Duration progressInterval;
  final int progressDeltaPercent;

  final LinkedHashMap<String, _Entry> _entries =
      LinkedHashMap<String, _Entry>();
  final StreamController<DownloadTask> _changes =
      StreamController<DownloadTask>.broadcast();

  int _running = 0;
  int _seqSeed = 0;
  int _runIdSeed = 0;
  bool _pumping = false;
  bool _disposed = false;

  /// 当前占用的并发槽数量（自检用）。
  int get runningCount => _running;

  bool get isDisposed => _disposed;

  /// 按调度顺序（优先级降序 → 入队序号升序）排列的任务快照。
  List<DownloadTask> get snapshot {
    final entries = _entries.values.toList()
      ..sort((a, b) {
        final byPriority = b.task.priority.compareTo(a.task.priority);
        if (byPriority != 0) {
          return byPriority;
        }
        return a.seq.compareTo(b.seq);
      });
    return List<DownloadTask>.unmodifiable(entries.map((e) => e.task));
  }

  /// 状态变化流。broadcast：晚订阅者收不到历史（所以 UI 首次进页面要先用
  /// [snapshot] 打底，再订阅增量），好处是没人听的时候不攒内存、也不会卡住建队列。
  Stream<DownloadTask> get changes => _changes.stream;

  /// 入队。返回的 Future 在 done / failed / canceled 时完成，**失败不抛异常**，
  /// 结果看 `task.state`（避免调用方到处 try/catch 把业务失败和代码 bug 混在一起）。
  Future<void> enqueue(DownloadTask task) {
    if (_disposed) {
      // dispose 之后不能再受理；返回已完成的 Future，调用方 await 不会悬挂也不会抛。
      return Future<void>.value();
    }

    final existing = _entries[task.key];
    if (existing != null && !existing.task.isTerminal) {
      // 同 key 只跑一份：正在跑 / 排队中直接复用同一个 Future。
      if (existing.task.state == TaskState.paused) {
        resume(task.key);
      }
      return existing.completer.future;
    }

    final entry = _Entry(
      key: task.key,
      task: task.copyWith(
        state: TaskState.pending,
        attempt: 0,
        doneBytes: 0,
        clearError: true,
      ),
      seq: ++_seqSeed,
    );
    entry.lastEmitted = null;
    _entries[task.key] = entry;
    _emit(entry);
    _pump();
    return entry.completer.future;
  }

  /// 暂停。running 时通过 token 通知 runner，并**立刻归还槽位**让排队任务开跑。
  void pause(String key) {
    if (_disposed) {
      return;
    }
    final entry = _entries[key];
    if (entry == null) {
      return;
    }
    switch (entry.task.state) {
      case TaskState.running:
        entry.token?.cancel();
        entry.token = null;
        // 置空 runId：之后 runner 的任何迟到进度/完成回调都会被丢弃。
        entry.runId = null;
        _releaseSlot(entry);
        entry.task = entry.task.copyWith(state: TaskState.paused);
        _emit(entry);
        _pump();
        break;
      case TaskState.pending:
        entry.backoff?.cancel();
        entry.backoff = null;
        entry.retryReady = false;
        entry.task = entry.task.copyWith(state: TaskState.paused);
        _emit(entry);
        break;
      default:
        break;
    }
  }

  void resume(String key) {
    if (_disposed) {
      return;
    }
    final entry = _entries[key];
    if (entry == null || entry.task.state != TaskState.paused) {
      return;
    }
    entry.retryReady = true;
    entry.task = entry.task.copyWith(state: TaskState.pending);
    _emit(entry);
    _pump();
  }

  /// 取消。取消后不再重试，Future 完成（caller 通过 state 得知结果）。
  void cancel(String key) {
    if (_disposed) {
      return;
    }
    final entry = _entries[key];
    if (entry == null || entry.task.isTerminal) {
      return;
    }
    final wasRunning = entry.task.state == TaskState.running;
    entry.backoff?.cancel();
    entry.backoff = null;
    entry.retryReady = false;
    entry.token?.cancel();
    entry.token = null;
    entry.runId = null;
    if (wasRunning) {
      _releaseSlot(entry);
    }
    entry.task = entry.task.copyWith(state: TaskState.canceled);
    _emit(entry);
    _completeFuture(entry);
    _pump();
  }

  void cancelAll() {
    if (_disposed) {
      return;
    }
    for (final key in _entries.keys.toList(growable: false)) {
      cancel(key);
    }
  }

  /// 释放队列。任务全部取消、Future 全部完成（不会留下悬挂的 await）、流关闭。
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    for (final entry in _entries.values.toList(growable: false)) {
      entry.backoff?.cancel();
      entry.backoff = null;
      entry.retryReady = false;
      entry.token?.cancel();
      entry.token = null;
      entry.runId = null;
      _releaseSlot(entry);
      if (!entry.task.isTerminal) {
        // 关流后不再 emit，直接改状态即可。
        entry.task = entry.task.copyWith(state: TaskState.canceled);
      }
      _completeFuture(entry);
    }
    _entries.clear();
    if (!_changes.isClosed) {
      // 不 close 的 StreamController 不会报错但会一直占着 listener 和调度，
      // 页面反复进出就是内存泄漏。
      _changes.close();
    }
  }

  // ---------------------------------------------------------------- 调度核心

  void _pump() {
    if (_disposed || _pumping) {
      return;
    }
    _pumping = true;
    try {
      while (_running < _maxConcurrent) {
        final next = _pickNext();
        if (next == null) {
          break;
        }
        _start(next);
      }
    } finally {
      _pumping = false;
    }
  }

  _Entry? _pickNext() {
    _Entry? best;
    for (final entry in _entries.values) {
      if (entry.task.state != TaskState.pending || !entry.retryReady) {
        continue;
      }
      if (best == null) {
        best = entry;
        continue;
      }
      if (entry.task.priority > best.task.priority) {
        best = entry;
      } else if (entry.task.priority == best.task.priority &&
          entry.seq < best.seq) {
        best = entry;
      }
    }
    return best;
  }

  void _start(_Entry entry) {
    _running++;
    entry.slotHeld = true;
    final runId = ++_runIdSeed;
    entry.runId = runId;
    final token = CancellationToken();
    entry.token = token;
    entry.retryReady = false;
    entry.lastEmitAt = null;
    entry.lastEmitPct = 0;
    entry.task = entry.task.copyWith(
      state: TaskState.running,
      clearError: true,
    );
    _emit(entry);

    final snapshot = entry.task;
    late final Future<void> future;
    try {
      future = _runner(
        snapshot,
        (int done, int total) => _handleProgress(entry, runId, done, total),
        token,
      );
    } catch (error) {
      // runner 同步抛：走和异步失败完全一样的收敛路径。
      _handleRunCompleted(entry, runId, error);
      return;
    }
    future.then(
      (_) => _handleRunCompleted(entry, runId, null),
      onError: (Object error, StackTrace stackTrace) =>
          _handleRunCompleted(entry, runId, error),
    );
  }

  // ------------------------------------------------------------ 回调收敛路径

  void _handleProgress(_Entry entry, int runId, int done, int total) {
    if (_disposed) {
      return;
    }
    // 迟到回调：pause / cancel / 重试之后 runId 已经变了，一律忽略。
    if (entry.runId != runId || entry.task.state != TaskState.running) {
      return;
    }

    final totalBytes = total > 0 ? total : entry.task.totalBytes;
    var doneBytes = done < 0 ? 0 : done;
    if (totalBytes > 0 && doneBytes > totalBytes) {
      doneBytes = totalBytes;
    }
    entry.task = entry.task.copyWith(
      doneBytes: doneBytes,
      totalBytes: totalBytes,
    );

    final pct = totalBytes > 0 ? doneBytes * 100 ~/ totalBytes : 0;
    final now = _clock.now();
    final lastAt = entry.lastEmitAt;
    final dueByTime = lastAt == null || now.difference(lastAt) >= progressInterval;
    final dueByDelta = pct - entry.lastEmitPct >= progressDeltaPercent;
    if (!dueByTime && !dueByDelta) {
      return;
    }
    entry.lastEmitAt = now;
    entry.lastEmitPct = pct;
    _dispatchProgress(entry.task);
  }

  void _handleRunCompleted(_Entry entry, int runId, Object? error) {
    if (entry.runId != runId) {
      // 本轮已经被 pause / cancel / dispose 接管，这里只做丢弃。
      return;
    }
    entry.runId = null;
    entry.token = null;
    _releaseSlot(entry);
    if (_disposed) {
      return;
    }
    if (error != null) {
      _handleFailure(entry, error);
      return;
    }
    _handleSuccess(entry);
  }

  void _handleSuccess(_Entry entry) {
    final total = entry.task.totalBytes > 0
        ? entry.task.totalBytes
        : entry.task.doneBytes;
    entry.task = entry.task.copyWith(
      doneBytes: total,
      totalBytes: total,
      state: TaskState.done,
      clearError: true,
    );
    // 节流会吞掉最后一次真实进度，完成时必须补发一次 100%，否则 UI 卡在 99%。
    _dispatchProgress(entry.task);
    _emit(entry);
    _completeFuture(entry);
    _pump();
  }

  void _handleFailure(_Entry entry, Object error) {
    final nextAttempt = entry.task.attempt + 1;

    if (nextAttempt >= _maxAttempts) {
      entry.task = entry.task.copyWith(
        state: TaskState.failed,
        attempt: nextAttempt,
        error: error,
      );
      _emit(entry);
      _completeFuture(entry);
      // 失败不占槽：立刻把机会让给后面排队的任务。
      _pump();
      return;
    }

    final delayMs = math.min(
      _maxBackoffMs,
      (_backoffBaseMs * math.pow(2, nextAttempt - 1)).toInt(),
    );
    entry.task = entry.task.copyWith(
      state: TaskState.pending,
      attempt: nextAttempt,
      error: error,
    );
    // 退避期间不进候选池：既不占并发槽，也不会被立刻重新拉起。
    entry.retryReady = false;
    _emit(entry);
    entry.backoff?.cancel();
    entry.backoff = _clock.schedule(Duration(milliseconds: delayMs), () {
      entry.backoff = null;
      if (_disposed) {
        return;
      }
      entry.retryReady = true;
      _pump();
    });
    _pump();
  }

  // -------------------------------------------------------------------- 工具

  /// 幂等：只认 [slotHeld] 这个一次性开关，重复调用不会把 `_running` 减穿。
  void _releaseSlot(_Entry entry) {
    if (!entry.slotHeld) {
      return;
    }
    entry.slotHeld = false;
    if (_running > 0) {
      _running--;
    }
  }

  void _completeFuture(_Entry entry) {
    // 多条路径都可能走到这里（cancel 之后 runner 才失败），重复 complete 会抛
    // StateError，所以必须先判 isCompleted。
    if (entry.completer.isCompleted) {
      return;
    }
    entry.completer.complete();
  }

  void _emit(_Entry entry) {
    final last = entry.lastEmitted;
    final current = entry.task;
    // 只有状态 / 重试次数变化才算"事件"，纯进度变化不发。
    if (last != null &&
        last.state == current.state &&
        last.attempt == current.attempt) {
      return;
    }
    entry.lastEmitted = current;
    if (!_changes.isClosed) {
      _changes.add(current);
    }
  }

  void _dispatchProgress(DownloadTask task) {
    final callback = onProgress;
    if (callback == null) {
      return;
    }
    try {
      callback(task);
    } catch (_) {
      // UI 回调里的异常不该把队列的调度链路打断。
    }
  }
}
