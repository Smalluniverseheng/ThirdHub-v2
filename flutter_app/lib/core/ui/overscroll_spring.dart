// file: lib/core/ui/overscroll_spring.dart

import 'dart:math' as math;

/// 一帧的输入。`dtMs` 由调用方给（毫秒），内部不取时钟。
class SpringFrame {
  const SpringFrame({
    required this.position,
    required this.velocity,
    required this.dtMs,
  });

  /// 当前越界量：正 = 越过下界，负 = 越过上界。
  final double position;

  /// px/s，正 = 往外冲。
  final double velocity;

  /// 本帧经过的时间（毫秒），由调用方决定，内部不读任何时钟。
  final double dtMs;
}

/// 一帧的输出。
class SpringStep {
  const SpringStep({
    required this.position,
    required this.velocity,
    required this.done,
    required this.substeps,
  });

  final double position;
  final double velocity;

  /// true = 已收敛到 0 且速度归零，调用方可以停 ticker。
  final bool done;

  /// 这一帧内部切成了几段积分（给性能诊断用）。
  final int substeps;

  @override
  String toString() =>
      'SpringStep(p: $position, v: $velocity, done: $done, sub: $substeps)';
}

/// 越界回弹求解器：半隐式欧拉 + 定长分段 + 双阈值收敛。
///
/// 位置与速度是两个独立状态量，每帧先积分速度、再积分位置；
/// 收敛必须"距离**且**速度"双双达标，否则会出现视觉上的突然刹车。
class OverscrollSpring {
  const OverscrollSpring({
    this.stiffness = 180.0,
    this.damping = 26.0,
    this.maxSubstepMs = 4.0,
    this.restDistance = 0.5,
    this.restVelocity = 8.0,
    this.maxOverscroll = 160.0,
  });

  /// 弹簧刚度。
  final double stiffness;

  /// 阻尼。
  final double damping;

  /// 单段积分上限（防大步长发散）。
  final double maxSubstepMs;

  /// 收敛距离阈值（px）。
  final double restDistance;

  /// 收敛速度阈值（px/s）。
  final double restVelocity;

  /// 越界上限（px），用于把冲刺限幅。
  final double maxOverscroll;

  /// 单帧时间上限：超过 1s 的"帧"不再有物理意义，
  /// 截断只为防 `ceil` 出天文数字把主线程卡死。
  static const double _maxFrameMs = 1000.0;

  // ---- 参数兜底：全部在"取值时"夹，绝不抛 ----
  double get _k =>
      (stiffness.isFinite && stiffness > 0.0) ? stiffness : 1.0;

  double get _c => (damping.isFinite && damping > 0.0) ? damping : 0.0;

  double get _subMs =>
      (maxSubstepMs.isFinite && maxSubstepMs > 0.0) ? maxSubstepMs : 1.0;

  double get _maxPos =>
      (maxOverscroll.isFinite && maxOverscroll > 0.0) ? maxOverscroll : 160.0;

  double get _restP =>
      (restDistance.isFinite && restDistance > 0.0) ? restDistance : 0.0;

  double get _restV =>
      (restVelocity.isFinite && restVelocity > 0.0) ? restVelocity : 0.0;

  /// 一步。纯函数：同样输入恒同样输出，不读时钟、不用随机。
  SpringStep step(SpringFrame frame) {
    final double rawPosition = frame.position;
    final double rawVelocity = frame.velocity;

    // ---- 1.a 位置/速度脏了：宁可停住，不许抖 ----
    if (!rawPosition.isFinite || !rawVelocity.isFinite) {
      return const SpringStep(
        position: 0.0,
        velocity: 0.0,
        done: true,
        substeps: 0,
      );
    }

    // ---- 1.b dt 无效：不推进，逐字段原样回传 ----
    final double rawDtMs = frame.dtMs;
    if (!rawDtMs.isFinite || rawDtMs <= 0.0) {
      final bool alreadyDone =
          rawPosition.abs() <= _restP && rawVelocity.abs() <= _restV;
      return SpringStep(
        position: rawPosition,
        velocity: rawVelocity,
        done: alreadyDone,
        substeps: 0,
      );
    }

    final double k = _k;
    final double c = _c;
    final double maxP = _maxPos;
    final double restP = _restP;
    final double restV = _restV;
    final double frameMs = rawDtMs > _maxFrameMs ? _maxFrameMs : rawDtMs;

    // ---- 2. 限幅：夹位置的同时清掉朝外速度 ----
    // 只夹位置会留下"贴着上限继续加速"的假速度，下一帧又顶死。
    double p = rawPosition;
    double v = rawVelocity;
    if (p > maxP) {
      p = maxP;
      if (v > 0.0) v = 0.0;
    } else if (p < -maxP) {
      p = -maxP;
      if (v < 0.0) v = 0.0;
    }

    // ---- 3. 等分分段：n = ceil(dt / maxSubstep) ----
    final int n = (frameMs / _subMs).ceil();
    final double dt = (frameMs / n) / 1000.0;

    // 初始符号取"夹过之后"的位置：决定回程方向，0 表示没有方向约束。
    final double sign = p > 0.0 ? 1.0 : (p < 0.0 ? -1.0 : 0.0);

    bool done = false;
    for (int i = 0; i < n; i++) {
      if (done) break;

      // ---- 4. 半隐式欧拉：先速度、后位置 ----
      final double a = -k * p - c * v;
      v += a * dt;
      p += v * dt;

      // 段内也要限幅：单帧内不许冲出上限（dt 大时一段就能冲出去）。
      if (p > maxP) {
        p = maxP;
        if (v > 0.0) v = 0.0;
      } else if (p < -maxP) {
        p = -maxP;
        if (v < 0.0) v = 0.0;
      }

      // ---- 5. 回程不许穿到反号：过 0 即收 ----
      if (sign != 0.0 && p * sign < 0.0) {
        p = 0.0;
        v = 0.0;
        done = true;
        break;
      }

      // ---- 6. 双阈值收敛：距离**且**速度 ----
      if (p.abs() <= restP && v.abs() <= restV) {
        p = 0.0;
        v = 0.0;
        done = true;
        break;
      }
    }

    return SpringStep(position: p, velocity: v, done: done, substeps: n);
  }

  /// 松手初速度 -> 惯性滑行距离估计（px）。
  ///
  /// 用同一套 [stiffness]/[damping] 做临界阻尼量纲估计：
  /// `v / sqrt(k)` 是静态挠度，乘 `1 + damping / (2*sqrt(k))` 补偿阻尼拖长，
  /// 再夹到 `[0, maxOverscroll]`。不硬编经验常数。
  double coastDistance(double velocity) {
    if (!velocity.isFinite || velocity <= 0.0) return 0.0;

    final double k = _k;
    final double c = _c;
    final double omega = math.sqrt(k);
    if (omega <= 0.0 || !omega.isFinite) return 0.0;

    final double raw = velocity / omega * (1.0 + c / (2.0 * omega));
    if (!raw.isFinite) return 0.0;

    return math.min(math.max(raw, 0.0), _maxPos);
  }
}
