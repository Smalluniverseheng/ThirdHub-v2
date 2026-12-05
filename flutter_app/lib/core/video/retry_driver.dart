// file: lib/core/video/retry_driver.dart

/// 重试决策的**驱动层**：拉模型（pull）。
///
/// 不持有 Timer，也不读系统时钟：节奏完全由外部 `poll(nowMs)` 注入。
/// 好处是切后台回来只推进一次，不会把冻结期间积压的退避一次性补发。
library;

/// 内置分类表的结论。不可变。
class RetryPolicy {
  const RetryPolicy({
    required this.retryable,
    required this.maxAttempts,
    required this.baseMs,
    required this.capMs,
  });

  /// 是否值得再试。
  final bool retryable;

  /// 包含首次在内的最大尝试次数（非可重试为 1）。
  final int maxAttempts;

  /// 指数退避的起始间隔。
  final int baseMs;

  /// 单次间隔上限。
  final int capMs;

  @override
  String toString() =>
      'RetryPolicy(retryable: $retryable, maxAttempts: $maxAttempts, '
      'baseMs: $baseMs, capMs: $capMs)';
}

/// `RetrySettle.decision` 的取值常量。
class RetryDecision {
  const RetryDecision._();

  static const String succeeded = 'succeeded';
  static const String rescheduled = 'rescheduled';
  static const String exhausted = 'exhausted';
  static const String reclassified = 'reclassified';
  static const String dropped = 'dropped';
  static const String ignored = 'ignored';
}

/// `RetrySettle.reason` 的取值常量。
class RetryReason {
  const RetryReason._();

  static const String ok = 'ok';
  static const String retryScheduled = 'retry-scheduled';
  static const String maxAttempts = 'max-attempts';
  static const String codeChanged = 'code-changed';
  static const String nonRetryable = 'non-retryable';
  static const String staleGeneration = 'stale-generation';
  static const String alreadySettled = 'already-settled';
  static const String unknownAttempt = 'unknown-attempt';
  static const String disposed = 'disposed';
}

/// 分类表里一次登记对应的不可变摘要。
class RetryTicket {
  const RetryTicket({
    required this.attemptId,
    required this.generation,
    required this.maxAttempts,
    required this.baseMs,
    required this.capMs,
    required this.retryable,
  });

  /// 单调递增的尝试号，与 [generation] 是两个独立的数。
  final int attemptId;

  /// 发起该次播放请求的代数。
  final int generation;

  final int maxAttempts;
  final int baseMs;
  final int capMs;
  final bool retryable;

  /// 驱动已销毁时 [RetryDriver.register] 返回的墓碑 ticket。
  bool get isAlive => attemptId >= 0;

  @override
  String toString() =>
      'RetryTicket(#$attemptId, gen: $generation, max: $maxAttempts, '
      'base: $baseMs, cap: $capMs, retryable: $retryable)';
}

/// `poll` 认为"到点了，请真发一次请求"。
class RetryDue {
  const RetryDue({
    required this.attemptId,
    required this.generation,
    required this.code,
    required this.attemptsUsed,
    required this.delayMs,
  });

  final int attemptId;
  final int generation;

  /// 本次发送时登记的 code（可能已被 reclassify 改过）。
  final String code;

  /// 此前已经消耗掉的尝试次数。
  final int attemptsUsed;

  /// 这一轮实际等待的毫秒数（即上次退避计划的值）。
  final int delayMs;

  @override
  String toString() =>
      'RetryDue(#$attemptId, gen: $generation, code: $code, '
      'used: $attemptsUsed, delay: $delayMs)';
}

/// `settle` 的判决结果。永不抛，非法输入折叠进 [reason]。
class RetrySettle {
  const RetrySettle({
    required this.decision,
    required this.reason,
    required this.delayMs,
    required this.attemptsUsed,
  });

  /// 'succeeded' / 'rescheduled' / 'exhausted' / 'reclassified' /
  /// 'dropped' / 'ignored'。
  final String decision;

  final String reason;

  /// 下一次该等多久；无下一次则为 0。
  final int delayMs;

  /// 处理后该 attempt 的已用次数。
  final int attemptsUsed;

  bool get isDropped => decision == RetryDecision.dropped;
  bool get isIgnored => decision == RetryDecision.ignored;

  @override
  String toString() =>
      'RetrySettle($decision/$reason, delay: $delayMs, used: $attemptsUsed)';
}

/// 确定性混合：同 (seed, attempt) 必得同值，取值域 `[0, 2^31)`。
int _mix(int seed, int attempt) {
  var x = ((seed & 0xFFFFFFFF) ^ ((attempt & 0xFFFFFFFF) * 0x9E3779B1)) &
      0xFFFFFFFF;
  x ^= x >> 16;
  x = (x * 0x7FEB352D) & 0xFFFFFFFF;
  x ^= x >> 15;
  x = (x * 0x846CA68B) & 0xFFFFFFFF;
  x ^= x >> 16;
  return x & 0x7FFFFFFF;
}

/// 指数退避 + 确定性抖动。
///
/// `base * 2^(attempt-1)`，用循环累乘（**不用**位移运算，左移过 63 位会变负数），
/// 每次乘之前先判是否已越过 `cap`；越过就饱和到 `2 * cap`。
/// 抖动在封顶**之前**乘上去、再 clamp 回 `cap`，所以 `attempt` 很大时结果恒等于
/// `capMs`（`0.5 * 2 * cap == cap`），且必不为负。
int retryBackoffMs({
  required int attempt,
  required int baseMs,
  required int capMs,
  required int seed,
}) {
  final base = baseMs < 0 ? 0 : baseMs;
  final cap = capMs < 0 ? 0 : capMs;
  if (base == 0 || cap == 0) return 0;

  // 抖动前的饱和上界：真值一旦 ≥ 2*cap，乘上 [0.5, 1.5) 后必 ≥ cap，
  // 因此用 2*cap 表示"已远超上限"与真值等价，同时避免溢出。
  final ceiling = cap > 0x3FFFFFFFFFFFFF ? cap : cap * 2;

  final n = attempt < 1 ? 1 : (attempt > 62 ? 62 : attempt);
  var value = base > cap ? cap : base;
  for (var i = 1; i < n; i++) {
    // 乘之前判：已经越过 cap，再乘 2 必 ≥ 2*cap，直接饱和。
    if (value > cap) {
      value = ceiling;
      break;
    }
    value *= 2;
  }
  if (value > ceiling) value = ceiling;

  final factor = 0.5 + (_mix(seed, n) % 1000) / 1000.0;
  var jittered = (value * factor).floor();
  if (jittered < 0) jittered = 0;
  if (jittered > cap) jittered = cap;
  return jittered;
}

/// 内置分类表：不外部注入，保证本文件自包含。
RetryPolicy _classifyCode(String rawCode) {
  final code = rawCode.trim();
  switch (code) {
    case 'NET_TIMEOUT':
    case 'NET_RESET':
      return const RetryPolicy(
          retryable: true, maxAttempts: 4, baseMs: 500, capMs: 8000);
    case 'HTTP_429':
      return const RetryPolicy(
          retryable: true, maxAttempts: 3, baseMs: 2000, capMs: 30000);
    case 'HTTP_401':
    case 'HTTP_403':
    case 'HTTP_404':
      return const RetryPolicy(
          retryable: false, maxAttempts: 1, baseMs: 0, capMs: 0);
    case 'DECODE_FAIL':
    case 'DRM_UNSUPPORTED':
      return const RetryPolicy(
          retryable: false, maxAttempts: 1, baseMs: 0, capMs: 0);
    default:
      break;
  }
  if (_isServerErrorCode(code)) {
    return const RetryPolicy(
        retryable: true, maxAttempts: 4, baseMs: 1000, capMs: 30000);
  }
  return const RetryPolicy(
      retryable: true, maxAttempts: 2, baseMs: 800, capMs: 10000);
}

/// `HTTP_500`~`HTTP_599`：前缀固定，**后面必须正好两位数字**。
/// `HTTP_5X`（少一位）、`HTTP_5031`（多一位）都不能命中。
bool _isServerErrorCode(String code) {
  const prefix = 'HTTP_5';
  if (code.length != prefix.length + 2) return false;
  if (!code.startsWith(prefix)) return false;
  for (var i = prefix.length; i < code.length; i++) {
    final unit = code.codeUnitAt(i);
    if (unit < 0x30 || unit > 0x39) return false;
  }
  return true;
}

enum _AttemptState { waiting, delivering, exhausted, succeeded, aborted }

class _Attempt {
  _Attempt({
    required this.attemptId,
    required this.generation,
    required this.code,
    required this.dueAtMs,
    required this.policy,
    required this.maxAttemptsOverride,
    required this.state,
    required this.attemptsUsed,
    required this.lastDelayMs,
  });

  final int attemptId;
  final int generation;

  String code;
  int dueAtMs;
  int attemptsUsed;
  int deliveredUpTo = 0;
  int lastDelayMs;
  bool awaitingSettle = false;
  _AttemptState state;
  RetryPolicy policy;

  /// 调用方显式传的 maxAttempts；非 null 时优先于分类表。
  final int? maxAttemptsOverride;

  int get maxAttempts {
    final override = maxAttemptsOverride;
    if (override == null) return policy.maxAttempts;
    return override < 1 ? 1 : override;
  }

  bool get isTerminal =>
      state == _AttemptState.exhausted ||
      state == _AttemptState.succeeded ||
      state == _AttemptState.aborted;

  RetryTicket toTicket() => RetryTicket(
        attemptId: attemptId,
        generation: generation,
        maxAttempts: maxAttempts,
        baseMs: policy.baseMs,
        capMs: policy.capMs,
        retryable: policy.retryable,
      );
}

/// 拉模型重试驱动器。所有对外方法永不抛。
class RetryDriver {
  RetryDriver({this.jitterSeed = 0, this.maxTrackedAttempts = 64});

  /// 抖动种子：同种子 + 同 attempt 必得同退避值（测试可断言）。
  final int jitterSeed;

  /// 同时跟踪的上限，超出后先淘汰已终结的、再淘汰最老的。
  final int maxTrackedAttempts;

  final Map<int, _Attempt> _attempts = <int, _Attempt>{};

  int _nextAttemptId = 1;
  int _registered = 0;
  int _evicted = 0;
  int _clockRewinds = 0;
  int _dueCount = 0;
  int _lastPollMs = 0;
  bool _hasPolled = false;
  bool _disposed = false;

  /// 当前在册的登记数。恒等于各状态数量之和（被容量淘汰的不再计入）。
  int get registeredCount => _registered;

  /// 因超出 [maxTrackedAttempts] 被淘汰的累计数量。
  int get evictedCount => _evicted;

  /// 已销毁。销毁后所有方法返回空/丢弃，不抛。
  bool get isDisposed => _disposed;

  /// 等待到点 + 发送中的数量。
  int get pendingCount {
    var n = 0;
    for (final attempt in _attempts.values) {
      if (attempt.state == _AttemptState.waiting ||
          attempt.state == _AttemptState.delivering) {
        n++;
      }
    }
    return n;
  }

  /// 最近一次 [poll] 的到点数量快照。
  int get dueCount => _dueCount;

  /// 最近的到点时刻；没有等待中的 attempt 则 `null`。
  int? get nextDueAtMs {
    int? best;
    for (final attempt in _attempts.values) {
      if (attempt.state != _AttemptState.waiting) continue;
      if (best == null || attempt.dueAtMs < best) best = attempt.dueAtMs;
    }
    return best;
  }

  /// 主时钟回拨被观测到的次数。
  int get clockRewindCount => _clockRewinds;

  /// 各状态数量快照（不可变）。
  Map<String, int> get stateCounts {
    final counts = <String, int>{
      for (final state in _AttemptState.values) state.name: 0,
    };
    for (final attempt in _attempts.values) {
      counts[attempt.state.name] = (counts[attempt.state.name] ?? 0) + 1;
    }
    return Map<String, int>.unmodifiable(counts);
  }

  /// 用当前驱动的种子算退避，便于外部预览/单测。
  int backoff(int attempt, {required int baseMs, required int capMs}) =>
      retryBackoffMs(
        attempt: attempt,
        baseMs: baseMs,
        capMs: capMs,
        seed: jitterSeed,
      );

  /// 登记一次失败，拿到该 `(generation, code)` 的 ticket。
  ///
  /// 幂等：同一 `(generation, code)` 重复登记返回同一张 ticket，且**不重置**
  /// `attemptsUsed`；只有 code 变了才作废旧 ticket、开一张新的。
  RetryTicket register({
    required int generation,
    required String code,
    required int nowMs,
    int? maxAttempts,
  }) {
    if (_disposed) {
      return const RetryTicket(
        attemptId: -1,
        generation: 0,
        maxAttempts: 0,
        baseMs: 0,
        capMs: 0,
        retryable: false,
      );
    }

    final gen = generation < 0 ? 0 : generation;
    final normalizedCode = code.trim();
    final at = nowMs < 0 ? 0 : nowMs;
    final override = maxAttempts == null ? null : _clampMaxAttempts(maxAttempts);

    // 1) 幂等命中：同 generation + 同 code 且未被 abort 的 attempt。
    final existing = _findMatch(gen, normalizedCode);
    if (existing != null) return existing.toTicket();

    // 2) code 变了：把同 generation 里还活着的旧 attempt 作废。
    for (final attempt in _attempts.values) {
      if (attempt.generation != gen) continue;
      if (attempt.state == _AttemptState.waiting ||
          attempt.state == _AttemptState.delivering) {
        attempt.state = _AttemptState.aborted;
        attempt.awaitingSettle = false;
      }
    }

    final policy = _classifyCode(normalizedCode);
    final attemptId = _nextAttemptId++;
    if (policy.retryable) {
      final delay = retryBackoffMs(
        attempt: 1,
        baseMs: policy.baseMs,
        capMs: policy.capMs,
        seed: jitterSeed,
      );
      final attempt = _Attempt(
        attemptId: attemptId,
        generation: gen,
        code: normalizedCode,
        dueAtMs: at + delay,
        policy: policy,
        maxAttemptsOverride: override,
        state: _AttemptState.waiting,
        attemptsUsed: 0,
        lastDelayMs: delay,
      );
      _attempts[attemptId] = attempt;
      _registered++;
      _evictIfNeeded();
      return attempt.toTicket();
    }

    // 不可重试：直接落到 exhausted，永不进 poll 的候选集。
    final attempt = _Attempt(
      attemptId: attemptId,
      generation: gen,
      code: normalizedCode,
      dueAtMs: at,
      policy: policy,
      maxAttemptsOverride: override,
      state: _AttemptState.exhausted,
      attemptsUsed: 0,
      lastDelayMs: 0,
    );
    _attempts[attemptId] = attempt;
    _registered++;
    _evictIfNeeded();
    return attempt.toTicket();
  }

  /// 推进一步。返回本次到点、应当真正发请求的 attempt。
  ///
  /// 到点判定是闭区间 `dueAtMs <= nowMs`；同一 ticket 一次 poll 最多返回一次。
  /// 时钟回拨只把基准拨回 `nowMs`，不重算 `dueAtMs`、不补发，并记一次回拨。
  List<RetryDue> poll({required int nowMs}) {
    if (_disposed) {
      _dueCount = 0;
      return const <RetryDue>[];
    }

    final at = nowMs < 0 ? 0 : nowMs;
    if (_hasPolled && at < _lastPollMs) {
      _clockRewinds++;
      _lastPollMs = at;
      _dueCount = 0;
      return const <RetryDue>[];
    }
    _hasPolled = true;
    _lastPollMs = at;

    final candidates = <_Attempt>[];
    for (final attempt in _attempts.values) {
      if (attempt.state != _AttemptState.waiting) continue;
      if (attempt.deliveredUpTo > attempt.attemptsUsed) continue;
      if (attempt.dueAtMs <= at) candidates.add(attempt);
    }

    // 显式比较器：不依赖 sort 的稳定性。
    candidates.sort((a, b) {
      final byDue = a.dueAtMs.compareTo(b.dueAtMs);
      if (byDue != 0) return byDue;
      return a.attemptId.compareTo(b.attemptId);
    });

    final due = <RetryDue>[];
    for (final attempt in candidates) {
      attempt.state = _AttemptState.delivering;
      attempt.deliveredUpTo = attempt.attemptsUsed + 1;
      attempt.awaitingSettle = true;
      due.add(
        RetryDue(
          attemptId: attempt.attemptId,
          generation: attempt.generation,
          code: attempt.code,
          attemptsUsed: attempt.attemptsUsed,
          delayMs: attempt.lastDelayMs,
        ),
      );
    }

    _dueCount = due.length;
    return List<RetryDue>.unmodifiable(due);
  }

  /// 回填发送结果。
  ///
  /// generation 不符是"旧请求顶着新状态上屏"的唯一止血点：整条丢弃、零字段变更。
  /// 同一 attempt 重放第二次返回 `ignored/already-settled`，不白烧额度。
  RetrySettle settle({
    required int attemptId,
    required int generation,
    required bool ok,
    String? code,
    required int nowMs,
  }) {
    if (_disposed) {
      return _settleResult(RetryDecision.dropped, RetryReason.disposed);
    }

    final attempt = _attempts[attemptId];
    if (attempt == null) {
      return _settleResult(RetryDecision.dropped, RetryReason.unknownAttempt);
    }
    if (attempt.generation != generation) {
      return _settleResult(
        RetryDecision.dropped,
        RetryReason.staleGeneration,
        attemptsUsed: attempt.attemptsUsed,
      );
    }
    if (!attempt.awaitingSettle) {
      return _settleResult(
        RetryDecision.ignored,
        RetryReason.alreadySettled,
        attemptsUsed: attempt.attemptsUsed,
      );
    }

    attempt.awaitingSettle = false;
    final at = nowMs < 0 ? 0 : nowMs;

    if (ok) {
      attempt.state = _AttemptState.succeeded;
      attempt.lastDelayMs = 0;
      return _settleResult(
        RetryDecision.succeeded,
        RetryReason.ok,
        attemptsUsed: attempt.attemptsUsed,
      );
    }

    final incoming = code?.trim();
    if (incoming != null && incoming.isNotEmpty && incoming != attempt.code) {
      // 换了错误类型等于换了对话：重新分类、额度归零。
      final policy = _classifyCode(incoming);
      attempt.code = incoming;
      attempt.policy = policy;
      attempt.attemptsUsed = 0;
      // 额度归零，投递水位也必须归零，否则 deliveredUpTo > attemptsUsed
      // 会让这张 ticket 永远失去被 poll 的资格。
      attempt.deliveredUpTo = 0;
      if (!policy.retryable) {
        attempt.state = _AttemptState.exhausted;
        attempt.dueAtMs = at;
        attempt.lastDelayMs = 0;
        return _settleResult(
          RetryDecision.reclassified,
          RetryReason.nonRetryable,
        );
      }
      final delay = retryBackoffMs(
        attempt: 1,
        baseMs: policy.baseMs,
        capMs: policy.capMs,
        seed: jitterSeed,
      );
      attempt.state = _AttemptState.waiting;
      attempt.dueAtMs = at + delay;
      attempt.lastDelayMs = delay;
      return _settleResult(
        RetryDecision.reclassified,
        RetryReason.codeChanged,
        delayMs: delay,
      );
    }

    final nextUsed = attempt.attemptsUsed + 1;
    if (nextUsed >= attempt.maxAttempts) {
      attempt.attemptsUsed = nextUsed;
      attempt.state = _AttemptState.exhausted;
      attempt.lastDelayMs = 0;
      return _settleResult(
        RetryDecision.exhausted,
        RetryReason.maxAttempts,
        attemptsUsed: nextUsed,
      );
    }

    final delay = retryBackoffMs(
      attempt: nextUsed + 1,
      baseMs: attempt.policy.baseMs,
      capMs: attempt.policy.capMs,
      seed: jitterSeed,
    );
    attempt.attemptsUsed = nextUsed;
    attempt.state = _AttemptState.waiting;
    attempt.dueAtMs = at + delay;
    attempt.lastDelayMs = delay;
    return _settleResult(
      RetryDecision.rescheduled,
      RetryReason.retryScheduled,
      delayMs: delay,
      attemptsUsed: nextUsed,
    );
  }

  /// 作废某代的所有在途 attempt，返回被真正中止的数量。
  int abortGeneration(int generation) {
    if (_disposed) return 0;
    final gen = generation < 0 ? 0 : generation;
    var aborted = 0;
    for (final attempt in _attempts.values) {
      if (attempt.generation != gen) continue;
      if (attempt.state == _AttemptState.waiting ||
          attempt.state == _AttemptState.delivering) {
        attempt.state = _AttemptState.aborted;
        attempt.awaitingSettle = false;
        aborted++;
      }
    }
    return aborted;
  }

  /// 销毁：清空跟踪表，之后一切调用都是空操作。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _attempts.clear();
    _registered = 0;
    _evicted = 0;
    _dueCount = 0;
  }

  // ---------------------------------------------------------------------------

  RetrySettle _settleResult(
    String decision,
    String reason, {
    int delayMs = 0,
    int attemptsUsed = 0,
  }) =>
      RetrySettle(
        decision: decision,
        reason: reason,
        delayMs: delayMs,
        attemptsUsed: attemptsUsed,
      );

  int _clampMaxAttempts(int value) {
    if (value < 1) return 1;
    if (value > 1000) return 1000;
    return value;
  }

  /// 同 generation + 同 code，且不是被 abort 掉的那张。
  _Attempt? _findMatch(int generation, String code) {
    _Attempt? terminal;
    for (final attempt in _attempts.values) {
      if (attempt.generation != generation) continue;
      if (attempt.code != code) continue;
      if (attempt.state == _AttemptState.aborted) continue;
      if (attempt.isTerminal) {
        terminal ??= attempt;
        continue;
      }
      return attempt;
    }
    return terminal;
  }

  void _evictIfNeeded() {
    final limit = maxTrackedAttempts < 1 ? 1 : maxTrackedAttempts;
    if (_attempts.length <= limit) return;

    final ids = _attempts.keys.toList()..sort();
    for (final id in ids) {
      if (_attempts.length <= limit) return;
      final attempt = _attempts[id];
      if (attempt == null || !attempt.isTerminal) continue;
      _attempts.remove(id);
      _evicted++;
      _registered--; // 淘汰即不再计入恒等式，保证 registered == sum(states)。
    }
    for (final id in ids) {
      if (_attempts.length <= limit) return;
      if (_attempts.remove(id) != null) {
        _evicted++;
        _registered--;
      }
    }
  }
}
