// file: lib/core/sched/jitter_schedule.dart
//
// TH-126：周期任务错峰与漏跑补偿（纯逻辑，无 flutter / dart:io / 真实时钟依赖）。
//
// 四条不变量（贯穿全文件）：
//   1. 桶号用**向下取整**算（Dart 的 ~/ 是截断，负数会错一桶）。
//   2. 抖动必须严格落在 [0, period) 内，否则任务会被推进下一个桶、表现为"永不触发"。
//   3. 一个桶只派发一次（lastBucket 幂等键），bucket < lastBucket 视为时钟回拨、一律不重跑。
//   4. 跨多个周期的漏跑只补一次，并把 lastBucket 直接追到当前桶。

/// 32 位无符号掩码：把哈希中间值压在 32 位内，保证 VM 与 dart2js 结果一致。
const int _kMask32 = 0xFFFFFFFF;

/// FNV-1a 的 32 位质数 0x01000193。
const int _kFnvPrime = 0x01000193;

/// FNV-1a 的 32 位偏移基 0x811C9DC5。
const int _kFnvOffset = 0x811C9DC5;

/// 32 位乘法：拆成 16 位半字相乘后拼回。
///
/// 直接 `a * b` 在 VM 上没问题，但 dart2js 的 int 是 double，两个 32 位数相乘会超过
/// 2^53 丢精度，导致同一份 key 在 H5 与小程序的抖动不一致。这里用半字拆分做精确裁剪。
int _mul32(int a, int b) {
  final aLo = a & 0xFFFF;
  final aHi = (a >> 16) & 0xFFFF;
  final bLo = b & 0xFFFF;
  final bHi = (b >> 16) & 0xFFFF;
  final lo = aLo * bLo; // < 2^32，double 精确
  final mid = (aLo * bHi + aHi * bLo) & 0xFFFF; // 只保留低 16 位（高 16 位溢出 32 位被裁掉）
  return (lo + (mid << 16)) & _kMask32; // < 2^33，double 精确
}

/// 对 key 做 FNV-1a 32 位哈希：按 UTF-16 code unit 逐 2 字节（小端）喂入。
///
/// 刻意不用 [String.hashCode]：它在不同 Dart 版本 / 平台上不保证一致，
/// 一旦不一致，同一任务的抖动就会随版本漂移，日志对不上账。
int _fnv1a32(String key) {
  var h = _kFnvOffset;
  for (var i = 0; i < key.length; i++) {
    final unit = key.codeUnitAt(i);
    h = _mul32(h ^ (unit & 0xFF), _kFnvPrime);
    h = _mul32(h ^ ((unit >> 8) & 0xFF), _kFnvPrime);
  }
  return h & _kMask32;
}

/// 把 (key, bucket) 混成稳定的 32 位无符号数，末尾做一次 murmur3 fmix32 雪崩。
///
/// 混入 bucket 是必需的：否则同一 key 每个周期的抖动都是同一个值，
/// 那些"整点撞车"的任务会在每个整点继续撞车。
int _hashOf(String key, int bucket) {
  var h = _fnv1a32(key);
  var b = bucket;
  // 取 bucket 的低 4 字节（负数按补码，>> 是算术右移，-1 >> 8 仍为 -1，& 0xFF 稳定取字节）。
  for (var i = 0; i < 4; i++) {
    h = _mul32(h ^ (b & 0xFF), _kFnvPrime);
    b = b >> 8;
  }
  h ^= h >> 16;
  h = _mul32(h, 0x85EBCA6B);
  h ^= h >> 13;
  h = _mul32(h, 0xC2B2AE35);
  h ^= h >> 16;
  return h & _kMask32;
}

/// 向下取整除法（b > 0）。Dart 的 `~/` 是截断除法，-1 ~/ 5 == 0，会丢一个桶。
int _floorDiv(int a, int b) => (a - (a % b)) ~/ b;

/// 一个周期任务的定义。
class PeriodTask {
  const PeriodTask({
    required this.key,
    required this.periodMs,
    this.jitterMs = 0,
    this.priority = 0,
  });

  /// 业务唯一键，抖动与幂等都基于它。
  final String key;

  final int periodMs;

  /// 错峰抖动上限；0 表示不错峰。
  final int jitterMs;

  /// 数值小的先派发（同 due 时用）。
  final int priority;
}

/// 一次派发的信息。
class Dispatch {
  const Dispatch({
    required this.key,
    required this.bucket,
    required this.dueAtMs,
    required this.lateByMs,
  });

  final String key;

  /// 该次派发对应的窗口桶号（幂等键）。
  final int bucket;

  /// 本次实际计划触发时间（含抖动）。
  final int dueAtMs;

  /// 派发时刻相对 dueAtMs 晚了多少（补偿场景会很大）。
  final int lateByMs;

  @override
  String toString() =>
      'Dispatch($key, bucket=$bucket, due=$dueAtMs, late=$lateByMs)';
}

/// 一轮 tick 的结果。
class TickResult {
  const TickResult({
    required this.dispatches,
    required this.skippedNotDue,
    required this.skippedSameBucket,
    required this.skippedOverLimit,
  });

  final List<Dispatch> dispatches;

  /// 因为还没到点（含抖动未到）而没派发的任务数。
  final int skippedNotDue;

  /// 因为本桶已派发过而跳过（或者时钟回拨落在旧桶）的数量。
  final int skippedSameBucket;

  /// 因为单轮上限被压住、留到下一轮的数量。
  final int skippedOverLimit;

  /// 参与本轮判定的任务总数（恒等于 dispatches + 三个 skip 计数）。
  int get judged =>
      dispatches.length + skippedNotDue + skippedSameBucket + skippedOverLimit;

  @override
  String toString() => 'TickResult(n=${dispatches.length}, notDue=$skippedNotDue, '
      'same=$skippedSameBucket, over=$skippedOverLimit)';
}

/// 单个任务的可变运行态。
class _TaskState {
  _TaskState({
    required this.key,
    required this.periodMs,
    required this.jitterMs,
    required this.priority,
    required this.origin,
  });

  final String key;
  final int periodMs;
  final int jitterMs;
  final int priority;

  /// 桶号原点。构造时等于 startMs，[JitterScheduler.resetFrom] 会把它重锚到 nowMs。
  int origin;

  /// 已消费（派发过）的最大桶号；null 表示还没派发过任何桶。
  int? lastBucket;

  int dispatchCount = 0;
}

/// 派发候选（携带 priority 用于确定性排序）。
class _Candidate {
  _Candidate(this.state, this.dispatch);

  final _TaskState state;
  final Dispatch dispatch;
}

/// 周期任务错峰调度器（纯逻辑，时间全部外部注入）。
class JitterScheduler {
  JitterScheduler({
    required List<PeriodTask> tasks,
    required int startMs,
    int maxPerTick = 8,
    int minPeriodMs = 1000,
  })  : _maxPerTick = maxPerTick <= 0 ? 1 : maxPerTick,
        _minPeriodMs = minPeriodMs <= 0 ? 1 : minPeriodMs,
        _lastTickMs = startMs {
    _load(tasks, startMs);
  }

  final int _maxPerTick;
  final int _minPeriodMs;

  final List<_TaskState> _tasks = <_TaskState>[];
  final Map<String, _TaskState> _byKey = <String, _TaskState>{};

  int _lastTickMs;
  bool _hasTicked = false;
  int _badTasks = 0;
  int _catchUpCollapsed = 0;

  /// 诊断用：累计参与过判定的任务次数。正常一轮 = 任务数，O(n²) 实现会远大于此。
  int _evaluations = 0;

  /// 构造期归一化：空 key 丢、重复 key 只认第一条、周期夹到 minPeriodMs。
  void _load(List<PeriodTask> tasks, int startMs) {
    for (final task in tasks) {
      final key = task.key;
      if (key.isEmpty) {
        _badTasks++;
        continue;
      }
      if (_byKey.containsKey(key)) {
        // 只认第一条：后面同 key 的定义整条丢弃，避免同一 key 出现两个 lastBucket。
        _badTasks++;
        continue;
      }
      var period = task.periodMs;
      if (period <= 0) {
        // 非正周期无法归一化（夹到 minPeriodMs 也只是兜底），记脏并兜底。
        _badTasks++;
        period = _minPeriodMs;
      } else if (period < _minPeriodMs) {
        // period 太小会让该任务每轮都 due，吃光 maxPerTick 把其它任务饿死。
        period = _minPeriodMs;
      }
      final state = _TaskState(
        key: key,
        periodMs: period,
        jitterMs: task.jitterMs <= 0 ? 0 : task.jitterMs,
        priority: task.priority,
        origin: startMs,
      );
      _tasks.add(state);
      _byKey[key] = state;
    }
  }

  /// 全部任务 key（输入序，去重后）。
  List<String> get keys =>
      List<String>.unmodifiable(_tasks.map((t) => t.key).toList(growable: false));

  /// 该任务已经派发过多少次。
  int dispatchedCount(String key) => _byKey[key]?.dispatchCount ?? 0;

  /// 因漏跑只补了一次（而不是补 N 次）的次数。
  int get catchUpCollapsed => _catchUpCollapsed;

  /// 脏任务数（空 key / 重复 key / 非法周期）。
  int get badTasks => _badTasks;

  /// 诊断用：累计判定次数（用于验证单轮工作量有界，不参与任何调度决策）。
  int get evaluatedTasks => _evaluations;

  /// 当前时刻 `t` 落在该任务的第几个桶（向下取整，t 可能为负）。
  int _bucketOf(_TaskState s, int t) => _floorDiv(t - s.origin, s.periodMs);

  /// 该桶内的确定性抖动：hash(key, bucket) 映射到 [0, jitterMs]，再夹进 [0, period)。
  int _jitterOf(_TaskState s, int bucket) {
    if (s.jitterMs <= 0) return 0;
    final h = _hashOf(s.key, bucket);
    var j = h % (s.jitterMs + 1);
    // jitterMs 配得比 period 还大时不夹，就会把 due 推进下一个桶 —— 任务永远差一桶、
    // 表现为"这个任务从来不跑"，所以这里必须夹到 period - 1。
    if (j >= s.periodMs) j = s.periodMs - 1;
    if (j < 0) j = 0;
    return j;
  }

  /// 桶 `bucket` 的实际触发时间（桶起点 + 抖动），并保证严格落在桶内。
  int _dueOf(_TaskState s, int bucket) {
    final base = s.origin + bucket * s.periodMs;
    final due = base + _jitterOf(s, bucket);
    final limit = base + s.periodMs - 1;
    return due > limit ? limit : due;
  }

  /// 下一次该任务的理论触发时间（含抖动）；未知 key 返 -1。
  int nextDueAt(String key) {
    final s = _byKey[key];
    if (s == null) return -1;
    final b = _bucketOf(s, _lastTickMs);
    final last = s.lastBucket;
    // 当前桶已经消费过 → 看下一个桶；否则当前桶的 due（可能已过去，说明欠着一轮）。
    if (last != null && b <= last) return _dueOf(s, last + 1);
    return _dueOf(s, b);
  }

  /// 把某任务重置到"从现在起一个完整周期之后"（用户手动"立即同步"之后用）。
  void resetFrom(String key, int nowMs) {
    final s = _byKey[key];
    if (s == null) return;
    // 新原点 = nowMs，此刻所在桶为 0；把 0 号桶标记为已消费，于是下一次是 1 号桶的
    // due = nowMs + period（再叠抖动），不会立刻又派发一次。
    s.origin = nowMs;
    s.lastBucket = 0;
  }

  /// 跑一轮。`nowMs` 单调递增（回拨由实现兜底）。
  ///
  /// 单轮成本 = 一次 O(n) 判定 + 对 due 候选做一次 O(d log d) 排序（d ≤ n），
  /// 没有任何 n×n 嵌套；500 任务时单轮约 500 次整数比较。
  TickResult tick(int nowMs) {
    if (_tasks.isEmpty) {
      _lastTickMs = nowMs;
      _hasTicked = true;
      return const TickResult(
        dispatches: <Dispatch>[],
        skippedNotDue: 0,
        skippedSameBucket: 0,
        skippedOverLimit: 0,
      );
    }
    if (_hasTicked && nowMs < _lastTickMs) {
      // 时钟回拨：只把水位退回去，绝不重跑，也不动任何 lastBucket。
      // 等时间重新追上来，桶号自然续上，行为与回拨前一致。
      // 首轮不判回拨：构造时若 nowMs 早于 startMs（负时间 / origin 在未来），
      // 那是"还没开始"而不是"倒退"，按规则 2 的 floor 桶号正常判定。
      _lastTickMs = nowMs;
      return TickResult(
        dispatches: const <Dispatch>[],
        skippedNotDue: 0,
        skippedSameBucket: _tasks.length,
        skippedOverLimit: 0,
      );
    }
    _lastTickMs = nowMs;
    _hasTicked = true;

    final candidates = <_Candidate>[];
    var skippedSameBucket = 0;
    var skippedNotDue = 0;

    for (final s in _tasks) {
      _evaluations++;
      final bucket = _bucketOf(s, nowMs);
      final last = s.lastBucket;
      // 规则 5：等于（本桶已派发）和小于（回拨落在旧桶）都挡。
      if (last != null && bucket <= last) {
        skippedSameBucket++;
        continue;
      }
      final dueAt = _dueOf(s, bucket);
      // 规则 4：闭区间，nowMs >= dueAt 才算到点（抖动未到也会落到这里）。
      if (nowMs < dueAt) {
        skippedNotDue++;
        continue;
      }
      candidates.add(_Candidate(
        s,
        Dispatch(
          key: s.key,
          bucket: bucket,
          dueAtMs: dueAt,
          lateByMs: nowMs - dueAt,
        ),
      ));
    }

    // 规则 9：due 升序 → priority 升序 → key 字典序。key 唯一，故是全序，
    // 不依赖 List.sort 的稳定性（Dart 的 sort 是非稳定排序）。
    candidates.sort((a, b) {
      final byDue = a.dispatch.dueAtMs.compareTo(b.dispatch.dueAtMs);
      if (byDue != 0) return byDue;
      final byPriority = a.state.priority.compareTo(b.state.priority);
      if (byPriority != 0) return byPriority;
      return a.state.key.compareTo(b.state.key);
    });

    final takeCount =
        candidates.length <= _maxPerTick ? candidates.length : _maxPerTick;
    final dispatches = <Dispatch>[];
    for (var i = 0; i < takeCount; i++) {
      final c = candidates[i];
      final s = c.state;
      final bucket = c.dispatch.bucket;
      final last = s.lastBucket;
      // 规则 6：跨了多个周期（挂起醒来）只补当前这一个桶，并直接追到当前桶。
      final collapsed = last == null ? bucket > 0 : bucket > last + 1;
      if (collapsed) _catchUpCollapsed++;
      s.lastBucket = bucket;
      s.dispatchCount++;
      dispatches.add(c.dispatch);
    }

    // 规则 7：超上限的候选不消费桶（lastBucket 未动），下一轮原样再来，绝不丢弃。
    final skippedOverLimit = candidates.length - takeCount;

    return TickResult(
      dispatches: dispatches,
      skippedNotDue: skippedNotDue,
      skippedSameBucket: skippedSameBucket,
      skippedOverLimit: skippedOverLimit,
    );
  }
}
