// file: lib/core/motion/hero_group.dart

import 'dart:math' as math;
import 'hero_flight.dart';

/// 缓动曲线。
enum EasingCurve { linear, easeInOutCubic, easeOutQuint, overshoot }

/// 缓动函数：先夹紧 t 到 [0,1]，保证 f(0)==0、f(1)==1。
double applyEasing(EasingCurve c, double t) {
  final double x;
  if (t.isNaN) {
    x = 0.0;
  } else if (t < 0.0) {
    x = 0.0;
  } else if (t > 1.0) {
    x = 1.0;
  } else {
    x = t;
  }

  switch (c) {
    case EasingCurve.linear:
      return x;
    case EasingCurve.easeInOutCubic:
      return x < 0.5
          ? 4.0 * x * x * x
          : 1.0 - math.pow(-2.0 * x + 2.0, 3).toDouble() / 2.0;
    case EasingCurve.easeOutQuint:
      return 1.0 - math.pow(1.0 - x, 5).toDouble();
    case EasingCurve.overshoot:
      // easeOutBack：末尾冲过 1 再回落，f(0)==0、f(1)==1。
      const double c1 = 1.70158;
      const double c3 = c1 + 1.0;
      final double u = x - 1.0;
      return 1.0 + c3 * u * u * u + c1 * u * u;
  }
}

/// 一组共享同一时间轴的飞行元素（封面 + 标题 + 副标题…）。
class HeroGroupMember {
  const HeroGroupMember({
    required this.key,
    required this.spec,
    this.followMaster = true,
    this.progressOffset = 0.0,
    this.staggerMs = 0,
  });

  final String key;
  final FlightSpec spec;

  /// true = 进度完全跟随主元素。
  final bool followMaster;

  /// 非跟随时的额外偏移（秒）。
  final double progressOffset;

  final int staggerMs;
}

class HeroGroupFrame {
  const HeroGroupFrame({
    required this.rects,
    required this.masterProgress,
    required this.skipped,
  });

  /// key → 本帧矩形；被跳过的不出现。
  final Map<String, RectF> rects;

  final double masterProgress;

  /// 被跳过的 key，按成员声明顺序。
  final List<String> skipped;

  @override
  String toString() =>
      'HeroGroupFrame(rects: ${rects.keys.toList()}, '
      'masterProgress: $masterProgress, skipped: $skipped)';
}

class HeroGroup {
  HeroGroup({
    required this.members,
    required this.durationMs,
    this.easing = EasingCurve.linear,
  });

  final List<HeroGroupMember> members;
  final int durationMs;
  final EasingCurve easing;

  late final List<HeroFlight> _flights = <HeroFlight>[
    for (final HeroGroupMember m in members) HeroFlight(m.spec),
  ];

  /// 主元素（第一个 followMaster 为 true 的成员；没有则取第一个）的 key。
  String get masterKey {
    if (members.isEmpty) return '';
    for (final HeroGroupMember m in members) {
      if (m.followMaster) return m.key;
    }
    return members.first.key;
  }

  /// 按主元素时间轴计算整组。单个出口：一次判定决定进 rects 还是 skipped。
  HeroGroupFrame frameAtElapsed(int elapsedMs) {
    final int elapsed = elapsedMs < 0 ? 0 : elapsedMs;
    final double masterT = _rawProgress(elapsed);
    final double masterProgress = applyEasing(easing, masterT);

    final Map<String, RectF> rects = <String, RectF>{};
    final List<String> skipped = <String>[];

    for (int i = 0; i < members.length; i++) {
      final HeroGroupMember m = members[i];
      final HeroFlight f = _flights[i];
      final double p = _memberProgress(m, elapsed, masterProgress);
      final FlightFrame frame = f.frameAt(p);
      final bool worth = f.worthAnimating();

      // 唯一判定点：值得画 且 矩形非空 → rects，否则 → skipped。
      if (!worth || frame.rect.isEmpty) {
        skipped.add(m.key);
      } else {
        rects[m.key] = frame.rect;
      }
    }

    return HeroGroupFrame(
      rects: rects,
      masterProgress: masterProgress,
      skipped: skipped,
    );
  }

  /// 组内所有元素的并集矩形（只并 rects 里出现的；全跳过时为 RectF.empty）。
  RectF unionRectAt(int elapsedMs) {
    final HeroGroupFrame frame = frameAtElapsed(elapsedMs);
    if (frame.rects.isEmpty) return RectF.empty;

    double l = double.infinity;
    double t = double.infinity;
    double r = double.negativeInfinity;
    double b = double.negativeInfinity;
    for (final RectF rect in frame.rects.values) {
      if (rect.left < l) l = rect.left;
      if (rect.top < t) t = rect.top;
      if (rect.right > r) r = rect.right;
      if (rect.bottom > b) b = rect.bottom;
    }
    if (!l.isFinite || !t.isFinite || !r.isFinite || !b.isFinite) {
      return RectF.empty;
    }
    if (r <= l || b <= t) return RectF.empty;
    return RectF(l, t, r, b);
  }

  // ---------------------------------------------------------------- 内部实现

  double _rawProgress(int elapsed) {
    if (durationMs <= 0) return 1.0;
    final double p = elapsed / durationMs;
    if (p.isNaN) return 0.0;
    if (p < 0.0) return 0.0;
    if (p > 1.0) return 1.0;
    return p;
  }

  double _memberProgress(
    HeroGroupMember m,
    int elapsed,
    double masterProgress,
  ) {
    final bool hasStagger = m.staggerMs > 0;
    // progressOffset 只对"非跟随"成员生效，保证 followMaster 的真实等效。
    final bool hasOffset = !m.followMaster && m.progressOffset != 0.0;
    if (m.followMaster && !hasStagger) {
      return masterProgress;
    }

    // 错峰成员：自身进度 = clamp((elapsed - stagger) / (duration - stagger))。
    final int stagger = m.staggerMs;
    final double shifted = elapsed.toDouble() +
        (hasOffset ? m.progressOffset * 1000.0 : 0.0) -
        stagger.toDouble();
    if (durationMs <= 0) return 1.0;
    if (elapsed >= durationMs) return 1.0;

    final double denom = (durationMs - stagger).toDouble();
    if (denom <= 0.0) return 1.0;

    final double raw = shifted / denom;
    if (raw.isNaN) return 0.0;
    if (raw <= 0.0) return 0.0;
    if (raw >= 1.0) return 1.0;
    return applyEasing(easing, raw);
  }
}
