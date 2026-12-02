// file: lib/core/net/backoff.dart
//
// 退避 + 重试判定。纯 Dart，只依赖 dart:math。
// 随机源由 seed 注入，同一 (seed, attempt) 永远得到同一延迟，测试不需要真实时钟。

import 'dart:math' as math;

/// 重试裁决结果。
enum RetryDecision {
  /// 还可以再试一次（调用方负责等待 [BackoffPolicy.delayFor] 返回的时长）。
  retry,

  /// 放弃：次数用尽或错误不可重试。
  giveUp,
}

/// 指数退避 + full jitter。
///
/// 设计要点：
/// - 延迟上界恒等于 [max]，任何参数组合都不会越界；
/// - 不使用真实随机源做“副作用”，给了 [seed] 就是纯函数；
/// - base <= 0 或 max <= 0 一律返回 [Duration.zero]，避免负延迟与除零。
class BackoffPolicy {
  const BackoffPolicy({
    this.base = const Duration(milliseconds: 200),
    this.max = const Duration(seconds: 20),
    this.multiplier = 2.0,
    this.jitter = 1.0,
  });

  /// 第 0 次重试的基础延迟。
  final Duration base;

  /// 延迟上限，结果永远不会超过它。
  final Duration max;

  /// 指数增长因子，< 1 或非有限值时退化为“恒定 base”。
  final double multiplier;

  /// 抖动比例 0..1：0 = 纯指数，1 = full jitter（在 [0, cap] 上均匀取）。
  final double jitter;

  /// 无 seed 时使用的进程级随机源。
  static final math.Random _fallbackRandom = math.Random();

  /// 计算第 [attempt] 次重试（0 起）应等待多久。
  ///
  /// [seed] 非空时结果完全确定：相同 seed + 相同 attempt 必得相同延迟。
  Duration delayFor(int attempt, {int? seed}) {
    final int normalizedAttempt = attempt < 0 ? 0 : attempt;

    final int capMicros = max.inMicroseconds;
    final int baseMicros = base.inMicroseconds;

    // base/max 非法时直接归零：既不会出现负 Duration，也不会出现 x/0。
    if (capMicros <= 0 || baseMicros <= 0) {
      return Duration.zero;
    }

    final double growth =
        (multiplier.isFinite && multiplier > 1.0) ? multiplier : 1.0;

    // 指数先夹到 32：2^32 已远超任何现实 max，再往上只会把 double 推到 Infinity。
    final int exponent = normalizedAttempt > 32 ? 32 : normalizedAttempt;
    // 两侧都先转 double：int * double 的静态类型是 num，直接赋给 double 会报错。
    final double baseMicrosF = baseMicros.toDouble();
    final double rawMicros = baseMicrosF * math.pow(growth, exponent).toDouble();
    final double cappedMicros =
        (rawMicros.isFinite && rawMicros < capMicros) ? rawMicros : capMicros.toDouble();

    final double ratio = jitter.isFinite ? jitter.clamp(0.0, 1.0).toDouble() : 1.0;
    final double unit = _unitDouble(seed, normalizedAttempt);

    // ratio = 0 → 恒为 cap；ratio = 1 → [0, cap) 上的 full jitter。
    final double jitteredMicros = cappedMicros * (1.0 - ratio) + cappedMicros * ratio * unit;
    final double safeMicros = jitteredMicros.clamp(0.0, capMicros.toDouble()).toDouble();

    return Duration(microseconds: safeMicros.round());
  }

  /// 返回 [0, 1) 的样本。有 seed 时为纯函数（每次新建 Random 以回到序列起点）。
  double _unitDouble(int? seed, int attempt) {
    if (seed == null) {
      return _fallbackRandom.nextDouble();
    }
    // 把 attempt 混进 seed，让不同 attempt 在相同 seed 下也有不同抖动；
    // & 0x7FFFFFFF 既保证非负，也避开 32 位平台上 Random 对超范围 seed 的差异。
    final int mixedSeed = (seed ^ (attempt * 0x9E3779B1)) & 0x7FFFFFFF;
    return math.Random(mixedSeed).nextDouble();
  }

  /// 便于在日志/UI 里展示当前参数。
  Map<String, Object> describe() => <String, Object>{
        'baseMs': base.inMilliseconds,
        'maxMs': max.inMilliseconds,
        'multiplier': multiplier,
        'jitter': jitter,
      };
}

/// 把“最多试几次”和“哪些错误值得再试”合到一起，产出 [RetryDecision]。
class RetryPolicy {
  const RetryPolicy({
    this.maxAttempts = 5,
    this.backoff = const BackoffPolicy(),
    this.isRetryable = _retryAllErrors,
  });

  /// 总尝试次数（含首次）。maxAttempts = 1 表示不允许重试。
  final int maxAttempts;

  final BackoffPolicy backoff;

  /// 错误分类钩子：网络超时 true、参数错误 false、401 false。
  final bool Function(Object error) isRetryable;

  /// [attempt] 为「已完成的尝试次数」，0 表示首次尝试刚失败。
  RetryDecision decide(int attempt, Object error) {
    final int normalizedAttempt = attempt < 0 ? 0 : attempt;
    if (normalizedAttempt + 1 >= maxAttempts) {
      return RetryDecision.giveUp;
    }
    if (!isRetryable(error)) {
      return RetryDecision.giveUp;
    }
    return RetryDecision.retry;
  }

  /// 决定重试时返回应等待的时长，决定放弃时返回 null。
  Duration? delayFor(int attempt, Object error, {int? seed}) {
    if (decide(attempt, error) == RetryDecision.giveUp) {
      return null;
    }
    return backoff.delayFor(attempt, seed: seed);
  }
}

bool _retryAllErrors(Object error) => true;
