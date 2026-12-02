// file: lib/core/upload/chunk_scheduler.dart

// 只用 dart:core：Future / Duration 都由 dart:core 导出，不必额外 import dart:async。
import 'chunk_plan.dart';

/// 单片的"上传函数"：返回 true 表示这片这次传成功了。
/// 第 [offset] 字节到 [offset] + [size] - 1 字节（左闭右开）。
typedef ChunkUploader = Future<bool> Function(int index, int offset, int size);

/// 一片的最终结果（重试全部用尽后的结论）。
class ChunkResult {
  final int index;

  /// 最终是否成功。只有最后一次尝试成功才是 true。
  final bool ok;

  /// 实际尝试次数，**恒 >= 1**（只要这片被派发过）。
  final int attempts;

  /// 最后一次失败原因；[ok] 为 true 时是 null。
  final String? error;

  const ChunkResult({
    required this.index,
    required this.ok,
    required this.attempts,
    this.error,
  });

  @override
  String toString() => 'ChunkResult(index: $index, ok: $ok, '
      'attempts: $attempts, error: $error)';
}

/// 整次上传的结论。
class UploadOutcome {
  /// 计划内的每一片都成功才为 true（`count == 0` 也算成功：没有活儿要干）。
  final bool ok;

  /// 已派发片的最终结果，**按 index 升序**，与完成先后无关。
  /// 快速失败后未被派发的片**不会出现在这里**（它们连一次尝试都没有，
  /// 无法满足 `attempts >= 1`）。
  final List<ChunkResult> results;

  /// 成功的片数。
  final int finishedChunks;

  /// 第一个彻底失败片的描述（取 index 最小的失败片，保证并发下可复现）；[ok] 为 true 时为 null。
  final String? firstFailedAt;

  UploadOutcome({
    required this.ok,
    required List<ChunkResult> results,
    required this.finishedChunks,
    this.firstFailedAt,
  }) : results = List<ChunkResult>.unmodifiable(results);

  @override
  String toString() => 'UploadOutcome(ok: $ok, finishedChunks: $finishedChunks, '
      'results: $results, firstFailedAt: $firstFailedAt)';
}

/// 纯调度器：只管"谁先发、谁重试、什么时候算成功"，不认识 HTTP、不读系统时钟。
///
/// 并发模型是固定大小的 worker 池（`min(maxConcurrent, count)` 个），
/// 每个 worker 同一时刻只持有一片，因此"在途调用数"天然 <= maxConcurrent；
/// `maxConcurrent == 1` 时只有一个 worker，严格串行。
class ChunkScheduler {
  final ChunkPlan plan;

  /// 注入的上传实现。网络/IO 全在外部，调度器只 await 它的 bool。
  final ChunkUploader upload;

  /// 并发上限，**必须 >= 1**，否则构造抛 [ArgumentError]。
  final int maxConcurrent;

  /// 每片总尝试次数（含首次），**必须 >= 1**，否则构造抛 [ArgumentError]。
  final int maxAttempts;

  /// 退避基数：第 k 次重试前等 `min(maxBackoffMs, baseBackoffMs * 2^(k-1))`。
  final int baseBackoffMs;

  /// 退避上限，防止指数爆炸。
  final int maxBackoffMs;

  final Future<void> Function(int ms)? _sleep;
  final int Function()? _nowMs;

  int _cursor = 0;
  bool _aborted = false;
  bool _started = false;
  int? _startedAtMs;
  int? _endedAtMs;

  ChunkScheduler({
    required this.plan,
    required this.upload,
    this.maxConcurrent = 3,
    this.maxAttempts = 3,
    this.baseBackoffMs = 400,
    this.maxBackoffMs = 8000,
    Future<void> Function(int ms)? sleep,
    int Function()? nowMsFn,
  })  : _sleep = sleep,
        _nowMs = nowMsFn {
    if (maxConcurrent < 1) {
      throw ArgumentError.value(maxConcurrent, 'maxConcurrent', 'must be >= 1');
    }
    if (maxAttempts < 1) {
      throw ArgumentError.value(maxAttempts, 'maxAttempts', 'must be >= 1');
    }
  }

  /// 跑完整个上传。**只允许调用一次**，第二次同步抛 [StateError]
  /// （同步抛，而不是返回一个已经完成的 Future —— 否则调用方会误以为是同一次运行）。
  Future<UploadOutcome> run() {
    if (_started) {
      throw StateError('ChunkScheduler.run() may only be called once');
    }
    _started = true;
    return _runAll();
  }

  /// 注入了时钟才有值（从 run() 开始到全部 worker 结束的毫秒数）。
  int? get elapsedMs {
    final int? from = _startedAtMs;
    final int? to = _endedAtMs;
    if (from == null || to == null) return null;
    return to - from;
  }

  Future<UploadOutcome> _runAll() async {
    _markStart();

    final int total = plan.count;
    // slots 用 index 直接定位，天然消掉"完成顺序"这件事。
    final List<ChunkResult?> slots = List<ChunkResult?>.filled(total, null);

    if (total > 0) {
      final int workers = maxConcurrent < total ? maxConcurrent : total;
      final List<Future<void>> running = <Future<void>>[];
      for (int i = 0; i < workers; i++) {
        running.add(_worker(slots));
      }
      await Future.wait(running);
    }

    _markEnd();

    final List<ChunkResult> results = <ChunkResult>[];
    for (int i = 0; i < slots.length; i++) {
      final ChunkResult? r = slots[i];
      if (r != null) results.add(r); // i 递增 => results 必然按 index 升序
    }

    int finished = 0;
    ChunkResult? failed;
    for (final ChunkResult r in results) {
      if (r.ok) {
        finished += 1;
      } else if (failed == null) {
        failed = r; // results 已按 index 升序 => 这里拿到的是 index 最小的失败片
      }
    }

    String? firstFailedAt;
    if (failed != null) {
      firstFailedAt = '${plan.describe(failed.index)} failed after '
          '${failed.attempts} attempt(s): ${failed.error}';
    }

    return UploadOutcome(
      ok: results.length == total && failed == null,
      results: results,
      finishedChunks: finished,
      firstFailedAt: firstFailedAt,
    );
  }

  /// 一个 worker：不断从 [_cursor] 领下一片，直到取完或整体已失败。
  ///
  /// 从"检查 _aborted"到"登记 _cursor"之间**没有 await**，所以在单 isolate 下
  /// 是原子的：一旦 [_aborted] 置位，不会有 worker 再拿到新片。
  Future<void> _worker(List<ChunkResult?> slots) async {
    while (!_aborted) {
      final int index = _cursor;
      if (index >= slots.length) return;
      _cursor = index + 1;

      final ChunkResult result = await _uploadOne(index);
      slots[index] = result;

      if (!result.ok) {
        _aborted = true; // 彻底失败 => 停止派发；在途的片自然结束
        return;
      }
    }
  }

  /// 单片：最多 [maxAttempts] 次，只有失败才重试，退避走 [_backoffMs]。
  Future<ChunkResult> _uploadOne(int index) async {
    final int offset = plan.offsetOf(index);
    final int size = plan.sizeOf(index);

    int attempt = 0;
    String? lastError;

    while (attempt < maxAttempts) {
      attempt += 1;

      bool ok = false;
      try {
        // 调用本身也在 try 里：uploader 同步抛异常同样被吞掉。
        ok = await upload(index, offset, size);
        if (!ok) lastError = 'uploader returned false';
      } catch (e) {
        ok = false;
        lastError = e.toString(); // 异常文本进 error，绝不外抛
      }

      if (ok) {
        return ChunkResult(index: index, ok: true, attempts: attempt, error: null);
      }
      if (attempt >= maxAttempts) break;

      // 第 k 次重试（k 从 1 起）前等待的毫秒数。
      await _waitBeforeRetry(_backoffMs(attempt));
    }

    return ChunkResult(
      index: index,
      ok: false,
      attempts: attempt, // 走到这里必然 == maxAttempts
      error: lastError,
    );
  }

  /// 第 [retry] 次重试（1 起）的退避毫秒数：base, base*2, base*4 ... 上限 maxBackoffMs。
  /// 用循环 + 早停而不是 `1 << retry`，避免大 retry 时位移溢出。
  int _backoffMs(int retry) {
    int delay = baseBackoffMs < 0 ? 0 : baseBackoffMs;
    for (int i = 1; i < retry; i++) {
      if (delay >= maxBackoffMs) break;
      delay = delay * 2;
    }
    if (maxBackoffMs >= 0 && delay > maxBackoffMs) delay = maxBackoffMs;
    return delay;
  }

  Future<void> _waitBeforeRetry(int delayMs) async {
    if (delayMs <= 0) return; // 0 就不必惊动计时器，测试更好写
    final Future<void> Function(int ms)? sleeper = _sleep;
    try {
      if (sleeper != null) {
        await sleeper(delayMs);
      } else {
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
    } catch (_) {
      // 注入的 sleep 自己炸了不该影响调度，继续重试。
    }
  }

  void _markStart() {
    final int Function()? clock = _nowMs;
    if (clock == null) return;
    try {
      _startedAtMs = clock();
    } catch (_) {
      _startedAtMs = null;
    }
  }

  void _markEnd() {
    final int Function()? clock = _nowMs;
    if (clock == null) return;
    try {
      _endedAtMs = clock();
    } catch (_) {
      _endedAtMs = null;
    }
  }
}
