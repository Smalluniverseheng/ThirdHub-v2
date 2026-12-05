// file: lib/core/interaction/swipe_action.dart

/// 列表条目滑动操作求解器：输入「手势位移序列 + 时长 + 条目宽度 + 方向」，
/// 输出「松手后停在哪一档 + 目标偏移 + 展开条目编号 + 是否被抢占」。
///
/// 纯 Dart：不 import Flutter、不 import dart:io、不用 DateTime.now，
/// 也不使用 Offset / Rect，所有几何量都是 double。
library;

/// 松手后的落点档位。
enum SwipeTier {
  /// 完全关闭，偏移为 0。
  closed,

  /// 半开，偏移大小为 `actionWidth / 2`。
  half,

  /// 全开，偏移大小为 `actionWidth`。
  open,
}

/// `thresholdRatio` 非法时的兜底值。
const double kDefaultThresholdRatio = 0.35;

/// `velocityThreshold` 非法时的兜底值（px/s）。
const double kDefaultVelocityThreshold = 800.0;

/// 半开档相对 `actionWidth` 的系数。
const double kHalfOpenFactor = 0.5;

/// 「未过线但已拉开」判定半开的门限系数（相对 `thresholdRatio`）。
const double kHalfOpenGateFactor = 0.4;

/// 越界夹取上限（相对 `itemWidth`）。
const double kOvershootFactor = 2.0;

/// 条目宽度净化：`<= 0` 或非有限一律视为 0（调用方据此判非法）。
double sanitizeSwipeWidth(double raw) {
  if (!raw.isFinite) {
    return 0;
  }
  if (raw <= 0) {
    return 0;
  }
  return raw;
}

/// 操作区宽度净化：负值 / 非有限夹 0，超过条目宽度夹到条目宽度。
double sanitizeSwipeActionWidth(double raw, double itemWidth) {
  if (!raw.isFinite || raw <= 0) {
    return 0;
  }
  return raw > itemWidth ? itemWidth : raw;
}

/// 阈值比例净化：必须落在 `(0, 1]`，否则回到 0.35。
double sanitizeSwipeThresholdRatio(double raw) {
  if (!raw.isFinite || raw <= 0 || raw > 1) {
    return kDefaultThresholdRatio;
  }
  return raw;
}

/// 速度阈值净化：必须 `> 0` 且有限，否则回到 800 px/s。
double sanitizeSwipeVelocityThreshold(double raw) {
  if (!raw.isFinite || raw <= 0) {
    return kDefaultVelocityThreshold;
  }
  return raw;
}

/// 一个手势采样：`dx` 为视口坐标系下的有符号位移增量，`dtMs` 为该段耗时。
class SwipeSample {
  const SwipeSample(this.dx, this.dtMs);

  /// 有符号位移增量（LTR 坐标系，向右为正）。
  final double dx;

  /// 该段耗时（毫秒）。
  final int dtMs;

  /// 是否参与位移与速度计算：`dtMs > 0` 且 `dx` 有限。
  bool get isUsable => dtMs > 0 && dx.isFinite;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SwipeSample && other.dx == dx && other.dtMs == dtMs;

  @override
  int get hashCode => Object.hash(dx, dtMs);

  @override
  String toString() => 'SwipeSample(dx: $dx, dtMs: $dtMs)';
}

/// 松手结论：只含决策字段，不含任何计数器。
class SwipeActionOutcome {
  const SwipeActionOutcome({
    required this.itemKey,
    required this.tier,
    required this.offset,
    required this.openRatio,
    required this.velocity,
    required this.openDirection,
    required this.wouldPreempt,
    required this.preemptedKey,
    required this.velocityDecided,
    required this.clamped,
    required this.invalidWidth,
    required this.isReverseDrag,
  });

  /// 本次求解的条目键。
  final String itemKey;

  /// 落点档位。
  final SwipeTier tier;

  /// 目标偏移，已带符号（LTR 为负、RTL 为正）。
  final double offset;

  /// `|totalDx| / itemWidth`（夹取后）。
  final double openRatio;

  /// 松手瞬间速度（px/s，恒为非负）。
  final double velocity;

  /// 展开方向：LTR 为 -1，RTL 为 +1。
  final int openDirection;

  /// 若 `apply` 提交，本次是否会占用「唯一展开槽位」。
  final bool wouldPreempt;

  /// 若 `apply` 提交，会被挤掉的条目键（可能为 null）。
  final String? preemptedKey;

  /// 双判据（速度）是否压过了位移判据。
  final bool velocityDecided;

  /// 本次是否触发了越界夹取。
  final bool clamped;

  /// 条目宽度是否非法（此时档位一律 closed、偏移 0）。
  final bool invalidWidth;

  /// 是否为逆着展开方向的回拖。
  final bool isReverseDrag;

  /// 档位名，便于日志与断言。
  String get tierName => tier.name;

  /// 建议提交给 `apply` 的标志位（语义糖，不参与相等判定之外的用途）。
  bool get hasOpenEntry => tier != SwipeTier.closed;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SwipeActionOutcome &&
          other.itemKey == itemKey &&
          other.tier == tier &&
          other.offset == offset &&
          other.openRatio == openRatio &&
          other.velocity == velocity &&
          other.openDirection == openDirection &&
          other.wouldPreempt == wouldPreempt &&
          other.preemptedKey == preemptedKey &&
          other.velocityDecided == velocityDecided &&
          other.clamped == clamped &&
          other.invalidWidth == invalidWidth &&
          other.isReverseDrag == isReverseDrag;

  @override
  int get hashCode => Object.hash(
        itemKey,
        tier,
        offset,
        openRatio,
        velocity,
        openDirection,
        wouldPreempt,
        preemptedKey,
        velocityDecided,
        clamped,
        invalidWidth,
        isReverseDrag,
      );

  @override
  String toString() => 'SwipeActionOutcome(item: $itemKey, tier: $tierName, '
      'offset: $offset, ratio: $openRatio, v: $velocity, '
      'preempted: $preemptedKey, decidedByVelocity: $velocityDecided)';
}

/// 唯一可变对象：所有计数器集中在此，永不进入 [SwipeActionOutcome] 的相等判定。
class SwipeActionStats {
  /// 条目宽度非法的求解次数。
  int badWidth = 0;

  /// 被丢弃的采样条数（`dtMs <= 0` 或 `dx` 非有限）。
  int badSamples = 0;

  /// 触发越界夹取的次数。
  int clampedOvershoot = 0;

  /// 真正挤掉了另一个已展开条目的次数。
  int preemptCount = 0;

  /// `settle` 调用次数。
  int settleCount = 0;

  /// 被 `apply` 采纳的次数。
  int appliedCount = 0;

  /// 算了但没被采纳的求解次数（被下一次 settle 覆盖）。
  int droppedSettles = 0;

  /// 档位计数：closed。
  int closedCount = 0;

  /// 档位计数：half。
  int halfCount = 0;

  /// 档位计数：open。
  int openCount = 0;

  /// 传入过期结果被拒的 `apply` 次数。
  int rejectedApplies = 0;

  /// 已算出但尚未被 `apply` / 覆盖的求解数，恒为 0 或 1。
  int get pendingCount => settleCount - appliedCount - droppedSettles;

  /// 恒等式是否成立：`settleCount == appliedCount + droppedSettles + pendingCount`。
  bool get isBalanced => pendingCount >= 0 && pendingCount <= 1;

  /// 记录一次档位结算。
  void recordTier(SwipeTier tier) {
    settleCount++;
    switch (tier) {
      case SwipeTier.closed:
        closedCount++;
      case SwipeTier.half:
        halfCount++;
      case SwipeTier.open:
        openCount++;
    }
  }

  /// 导出为可断言的快照。
  Map<String, int> toMap() => <String, int>{
        'badWidth': badWidth,
        'badSamples': badSamples,
        'clampedOvershoot': clampedOvershoot,
        'preemptCount': preemptCount,
        'settleCount': settleCount,
        'appliedCount': appliedCount,
        'droppedSettles': droppedSettles,
        'closedCount': closedCount,
        'halfCount': halfCount,
        'openCount': openCount,
        'rejectedApplies': rejectedApplies,
        'pendingCount': pendingCount,
      };

  @override
  String toString() => 'SwipeActionStats(${toMap()})';
}

/// 一次求解的内部草稿：结论 + 需要计入计数器的副作用数量。
class _SwipeDraft {
  const _SwipeDraft(
    this.outcome, {
    required this.badSamples,
    required this.clamped,
    required this.invalidWidth,
  });

  final SwipeActionOutcome outcome;
  final int badSamples;
  final bool clamped;
  final bool invalidWidth;
}

/// 滑动操作求解器。持有「同一时刻只允许一个条目展开」的状态。
class SwipeActionSolver {
  SwipeActionSolver({
    required double itemWidth,
    double actionWidth = 80,
    double thresholdRatio = kDefaultThresholdRatio,
    double velocityThreshold = kDefaultVelocityThreshold,
    this.isRtl = false,
    String? currentlyOpenKey,
  })  : rawItemWidth = itemWidth,
        itemWidth = sanitizeSwipeWidth(itemWidth),
        actionWidth = sanitizeSwipeActionWidth(
          actionWidth,
          sanitizeSwipeWidth(itemWidth),
        ),
        thresholdRatio = sanitizeSwipeThresholdRatio(thresholdRatio),
        velocityThreshold = sanitizeSwipeVelocityThreshold(velocityThreshold) {
    _currentlyOpenKey = currentlyOpenKey;
  }

  /// 原始条目宽度（未净化），用于判断是否非法。
  final double rawItemWidth;

  /// 净化后的条目宽度；非法时为 0。
  final double itemWidth;

  /// 净化后的操作区宽度，恒落在 `[0, itemWidth]`。
  final double actionWidth;

  /// 净化后的过线比例，恒落在 `(0, 1]`。
  final double thresholdRatio;

  /// 净化后的速度阈值（px/s），恒 `> 0`。
  final double velocityThreshold;

  /// 是否 RTL 布局。
  final bool isRtl;

  /// 唯一可变对象。
  final SwipeActionStats stats = SwipeActionStats();

  String? _currentlyOpenKey;
  SwipeActionOutcome? _pending;

  /// 当前展开的条目键。
  String? get currentlyOpenKey => _currentlyOpenKey;

  /// 展开方向：LTR 为 -1（向左滑），RTL 为 +1（向右滑）。
  int get openDirection => isRtl ? 1 : -1;

  /// 条目宽度是否合法。
  bool get hasValidWidth => itemWidth > 0;

  /// 半开档的带符号偏移。
  double get halfOffset => openDirection * actionWidth * kHalfOpenFactor;

  /// 全开档的带符号偏移。
  double get fullOffset => openDirection * actionWidth;

  /// 求解松手落点。纯函数：不修改 [currentlyOpenKey]，只累加 [stats]。
  SwipeActionOutcome settle(String itemKey, List<SwipeSample> samples) {
    if (_pending != null) {
      stats.droppedSettles++;
    }
    final draft = _decide(itemKey, samples);
    stats.badSamples += draft.badSamples;
    if (draft.invalidWidth) {
      stats.badWidth++;
    }
    if (draft.clamped) {
      stats.clampedOvershoot++;
    }
    stats.recordTier(draft.outcome.tier);
    _pending = draft.outcome;
    return draft.outcome;
  }

  /// 提交状态。只有被采纳的结果才会改写 [currentlyOpenKey]。
  ///
  /// 返回 false 表示该结果已过期（后面又 settle 过一次），状态不变。
  bool apply(SwipeActionOutcome outcome) {
    if (!identical(_pending, outcome)) {
      stats.rejectedApplies++;
      return false;
    }
    _pending = null;
    stats.appliedCount++;
    if (outcome.tier == SwipeTier.closed) {
      if (_currentlyOpenKey == outcome.itemKey) {
        _currentlyOpenKey = null;
      }
      return true;
    }
    if (outcome.wouldPreempt) {
      if (outcome.preemptedKey != null) {
        stats.preemptCount++;
      }
      _currentlyOpenKey = outcome.itemKey;
    }
    return true;
  }

  /// 一次性 settle + apply，返回结论。
  SwipeActionOutcome settleAndApply(
    String itemKey,
    List<SwipeSample> samples,
  ) {
    final outcome = settle(itemKey, samples);
    apply(outcome);
    return outcome;
  }

  /// 关闭当前展开条目（例如滚动开始 / 点击其它区域）。
  void closeAll() {
    _currentlyOpenKey = null;
    _pending = null;
  }

  _SwipeDraft _decide(String itemKey, List<SwipeSample> samples) {
    var badSamples = 0;
    var signedTotal = 0.0;
    var absTotal = 0.0;
    var durationMs = 0;
    for (final sample in samples) {
      if (!sample.isUsable) {
        badSamples++;
        continue;
      }
      signedTotal += sample.dx;
      absTotal += sample.dx.abs();
      durationMs += sample.dtMs;
    }

    if (!hasValidWidth) {
      return _SwipeDraft(
        SwipeActionOutcome(
          itemKey: itemKey,
          tier: SwipeTier.closed,
          offset: 0,
          openRatio: 0,
          velocity: 0,
          openDirection: openDirection,
          wouldPreempt: false,
          preemptedKey: null,
          velocityDecided: false,
          clamped: false,
          invalidWidth: true,
          isReverseDrag: false,
        ),
        badSamples: badSamples,
        clamped: false,
        invalidWidth: true,
      );
    }

    // 夹取必须早于速度计算：5000px 的插值否则会得到天文速度。
    final cap = itemWidth * kOvershootFactor;
    final clamped = absTotal > cap;
    final effectiveAbs = clamped ? cap : absTotal;
    final velocity =
        durationMs > 0 ? effectiveAbs / (durationMs / 1000) : 0.0;
    final ratio = effectiveAbs / itemWidth;

    final direction = signedTotal > 0 ? 1 : (signedTotal < 0 ? -1 : 0);
    final aligned = direction == openDirection;
    final reverse = direction != 0 && !aligned;
    final fast = velocity >= velocityThreshold;

    var velocityDecided = false;
    var overLine = ratio >= thresholdRatio;
    if (fast) {
      velocityDecided = true;
      overLine = aligned;
    }

    final SwipeTier tier;
    if (direction == 0) {
      // 净位移为 0：视为取消手势，不留在中间态。
      tier = SwipeTier.closed;
    } else if (reverse) {
      // 回拖只表达「关闭」，永不反向展开。
      tier = SwipeTier.closed;
    } else if (overLine) {
      tier = SwipeTier.open;
    } else if (ratio >= thresholdRatio * kHalfOpenGateFactor) {
      tier = SwipeTier.half;
    } else {
      tier = SwipeTier.closed;
    }

    // 符号只在最后一处乘一次，避免分支里各乘一次出现双负。
    final sign = openDirection.toDouble();
    final offset = switch (tier) {
      SwipeTier.closed => 0.0,
      SwipeTier.half => sign * actionWidth * kHalfOpenFactor,
      SwipeTier.open => sign * actionWidth,
    };

    final wouldPreempt =
        tier != SwipeTier.closed && itemKey != _currentlyOpenKey;
    final preemptedKey = wouldPreempt ? _currentlyOpenKey : null;

    return _SwipeDraft(
      SwipeActionOutcome(
        itemKey: itemKey,
        tier: tier,
        offset: offset,
        openRatio: ratio,
        velocity: velocity,
        openDirection: openDirection,
        wouldPreempt: wouldPreempt,
        preemptedKey: preemptedKey,
        velocityDecided: velocityDecided,
        clamped: clamped,
        invalidWidth: false,
        isReverseDrag: reverse,
      ),
      badSamples: badSamples,
      clamped: clamped,
      invalidWidth: false,
    );
  }
}
