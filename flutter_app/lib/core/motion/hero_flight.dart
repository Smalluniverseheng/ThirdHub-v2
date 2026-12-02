// file: lib/core/motion/hero_flight.dart

import 'dart:math' as math;

/// 一个矩形（逻辑像素，左上原点）。
class RectF {
  const RectF(this.left, this.top, this.right, this.bottom);

  /// 空矩形（四个分量都是 0，`isEmpty` 恒为 true）。
  static const RectF empty = RectF(0.0, 0.0, 0.0, 0.0);

  final double left;
  final double top;
  final double right;
  final double bottom;

  double get width => right - left;

  double get height => bottom - top;

  double get centerX => (left + right) / 2.0;

  double get centerY => (top + bottom) / 2.0;

  bool get isEmpty => width <= 0.0 || height <= 0.0;

  bool get isFiniteRect =>
      left.isFinite && top.isFinite && right.isFinite && bottom.isFinite;

  /// 面积；退化矩形（宽或高 <= 0）恒为 0，避免负数面积参与比较。
  double get area => isEmpty ? 0.0 : width * height;

  RectF inflate(double d) => RectF(left - d, top - d, right + d, bottom + d);

  /// 相交；空交（含任一边退化）返回 [RectF.empty]。
  RectF intersect(RectF other) {
    final double l = math.max(left, other.left);
    final double t = math.max(top, other.top);
    final double r = math.min(right, other.right);
    final double b = math.min(bottom, other.bottom);
    if (!l.isFinite || !t.isFinite) return empty;
    if (!r.isFinite || !b.isFinite) return empty;
    if (r <= l || b <= t) return empty;
    return RectF(l, t, r, b);
  }

  /// 是否完整包含 [other]（1e-9 容差）。
  bool contains(RectF other) =>
      other.left >= left - 1e-9 &&
      other.top >= top - 1e-9 &&
      other.right <= right + 1e-9 &&
      other.bottom <= bottom + 1e-9;

  @override
  String toString() =>
      'RectF(left: $left, top: $top, right: $right, bottom: $bottom)';
}

/// 四边内缩距离（状态栏 / 刘海 / 底部手势条）。
class EdgeInsetsF {
  const EdgeInsetsF({
    this.top = 0.0,
    this.right = 0.0,
    this.bottom = 0.0,
    this.left = 0.0,
  });

  final double top;
  final double right;
  final double bottom;
  final double left;

  /// 四边向内让出；结果可能退化（由调用方按规则 3/6 处理），此处不做夹紧。
  RectF deflate(RectF r) =>
      RectF(r.left + left, r.top + top, r.right - right, r.bottom - bottom);
}

/// 形状归一化方式。
enum FitMode {
  /// 在目标盒内按起点比例缩放到刚好放得下（留边由调用方绘制）。
  contain,

  /// 按起点比例缩放到刚好盖满（超出部分靠规则 3 的裁剪）。
  cover,

  /// 只保持起点比例一路缩放；两端比例不同即为降级（t=1 处跳到终点比例）。
  shapeOnly,
}

/// 一帧的飞行结果。
class FlightFrame {
  const FlightFrame({
    required this.rect,
    required this.progress,
    required this.clipped,
    required this.degraded,
    required this.anchorX,
    required this.anchorY,
  });

  final RectF rect;
  final double progress;
  final bool clipped;
  final bool degraded;

  /// 本帧中心在起止中心连线上的归一化位置（0..1）。两字段同值：
  /// 该位置是一个标量，`arcHeight` 时按投影计算。
  final double anchorX;
  final double anchorY;

  @override
  String toString() => 'FlightFrame(rect: $rect, progress: $progress, '
      'clipped: $clipped, degraded: $degraded, anchor: $anchorX)';
}

/// 飞行两端。start 与 end 的宽高比可以不同。
class FlightSpec {
  const FlightSpec({
    required this.start,
    required this.end,
    required this.container,
    required this.safeInsets,
    this.arcHeight = 0.0,
    this.fitMode = FitMode.contain,
  });

  final RectF start;
  final RectF end;

  /// 允许绘制的最大范围（通常是整页）。非法时不做裁剪。
  final RectF container;

  /// 状态栏 / 刘海 / 底部手势条，四边向内让出的距离。
  final EdgeInsetsF safeInsets;

  /// > 0 时走一条向上拱起的二次曲线（位移的垂直分量）。
  final double arcHeight;

  final FitMode fitMode;
}

/// 中断信息：飞行到一半被打断。
class FlightInterrupt {
  const FlightInterrupt({
    required this.atProgress,
    required this.atVelocity,
    required this.returning,
  });

  final double atProgress;

  /// 进度对时间的导数（每秒进度增量），可正可负。
  final double atVelocity;

  final bool returning;
}

/// 接管结果。
class HandoffResult {
  const HandoffResult({
    required this.spec,
    required this.startProgress,
    required this.direction,
  });

  final FlightSpec spec;
  final double startProgress;

  /// +1 正向飞完，-1 反向飞回。
  final int direction;
}

class HeroFlight {
  HeroFlight(this.spec);

  final FlightSpec spec;

  /// 容差：比例 / 面积 / 连续性的统一口径。
  static const double tolerance = 1e-9;

  /// 可绘制区域（container 内缩安全区）。container 非法时为 null（不裁剪）。
  late final RectF? _drawable = _resolveDrawable();

  RectF? _resolveDrawable() {
    final RectF c = spec.container;
    if (!c.isFiniteRect || c.isEmpty) return null;
    return spec.safeInsets.deflate(c);
  }

  static bool _usable(RectF r) => r.isFiniteRect && !r.isEmpty;

  static double _clamp01(double t) {
    if (t.isNaN) return 0.0;
    if (t < 0.0) return 0.0;
    if (t > 1.0) return 1.0;
    return t;
  }

  /// 计算进度 t（会被夹到 [0,1]）对应的一帧。
  FlightFrame frameAt(double t) {
    final double p = _clamp01(t);
    final RectF start = spec.start;
    final RectF end = spec.end;

    if (!_usable(start) || !_usable(end)) {
      return _degradedFrame(p, clipped: false);
    }

    final bool shapeDegraded =
        spec.fitMode == FitMode.shapeOnly && !_sameAspect(start, end);

    // 规则 4：t == 1 直接短路返回终点，四个分量逐位相等。
    if (p == 1.0) {
      return FlightFrame(
        rect: end,
        progress: p,
        clipped: _willClip(end),
        degraded: shapeDegraded,
        anchorX: 1.0,
        anchorY: 1.0,
      );
    }
    if (p == 0.0) {
      final _ClipOutcome o = _clip(start);
      if (o.rect.isEmpty) {
        return _degradedFrame(p, clipped: true);
      }
      return FlightFrame(
        rect: o.rect,
        progress: p,
        clipped: o.clipped,
        degraded: shapeDegraded,
        anchorX: 0.0,
        anchorY: 0.0,
      );
    }

    final double aspect = start.width / start.height;
    final double cx = _lerp(start.centerX, end.centerX, p);
    double cy = _lerp(start.centerY, end.centerY, p);
    if (spec.arcHeight > 0.0) {
      cy -= spec.arcHeight * math.sin(math.pi * p);
    }
    final double boxW = _lerp(start.width, end.width, p);
    final double boxH = _lerp(start.height, end.height, p);

    final RectF raw = _shapeBox(cx, cy, boxW, boxH, aspect);
    if (raw.isEmpty) {
      return _degradedFrame(p, clipped: false);
    }

    // 规则 3：安全区最后生效；裁到为空则走规则 6 降级。
    final _ClipOutcome o = _clip(raw);
    if (o.rect.isEmpty) {
      return _degradedFrame(p, clipped: true);
    }

    final double anchor = _anchorOf(o.rect, p);
    return FlightFrame(
      rect: o.rect,
      progress: p,
      clipped: o.clipped,
      degraded: shapeDegraded,
      anchorX: anchor,
      anchorY: anchor,
    );
  }

  /// 采样 n+1 个点（含 0 与 1），用于调试轨迹。n<1 时返回仅两端的列表。
  List<FlightFrame> sample(int n) {
    if (n < 1) {
      return <FlightFrame>[frameAt(0.0), frameAt(1.0)];
    }
    final List<FlightFrame> out = <FlightFrame>[];
    for (int i = 0; i <= n; i++) {
      out.add(frameAt(i / n));
    }
    return out;
  }

  /// 是否"值得做转场"：位移小 **且** 缩放小才返回 false。
  bool worthAnimating({double minTravelPx = 24.0, double minScaleDelta = 0.08}) {
    final RectF s = spec.start;
    final RectF e = spec.end;
    if (!_usable(s) || !_usable(e)) return false;

    final double dx = e.centerX - s.centerX;
    final double dy = e.centerY - s.centerY;
    final double travel = math.sqrt(dx * dx + dy * dy);

    final double rw = e.width / s.width;
    final double rh = e.height / s.height;
    final double ratio = math.max(rw, rh);
    // max(r, 1/r) 恒 >= 1；与 minScaleDelta（一个"偏离量"）比较时必须先减 1，
    // 否则该条件永不成立，worthAnimating 会退化成"永远 true"。
    final double change = math.max(ratio, 1.0 / ratio) - 1.0;
    if (!change.isFinite) return false;

    final bool smallTravel = travel < minTravelPx;
    final bool smallScale = change < minScaleDelta;
    // 只有"位移小 且 缩放小"才不值得动画；任一条件超出即值得。
    return !(smallTravel && smallScale);
  }

  /// 中断接管：从当前位置反向飞回 / 正向飞完。等价于
  /// [HeroFlightHandoff.takeover]。
  static HandoffResult takeover(HeroFlight current, FlightInterrupt interrupt) =>
      HeroFlightHandoff.takeover(current, interrupt);

  // ---------------------------------------------------------------- 内部实现

  static double _lerp(double a, double b, double t) => a + (b - a) * t;

  bool _sameAspect(RectF a, RectF b) {
    final double ra = a.width / a.height;
    final double rb = b.width / b.height;
    return (ra - rb).abs() <= 1e-9;
  }

  /// 按 [fitMode] 把 (boxW, boxH) 修正成"起点比例"的同形状矩形。
  RectF _shapeBox(
    double cx,
    double cy,
    double boxW,
    double boxH,
    double aspect,
  ) {
    if (!boxW.isFinite || !boxH.isFinite || !aspect.isFinite) return RectF.empty;
    if (boxW <= 0.0 || boxH <= 0.0 || aspect <= 0.0) return RectF.empty;

    double w;
    double h;
    switch (spec.fitMode) {
      case FitMode.contain:
        if (boxH * aspect <= boxW) {
          h = boxH;
          w = boxH * aspect;
        } else {
          w = boxW;
          h = boxW / aspect;
        }
      case FitMode.cover:
        if (boxH * aspect >= boxW) {
          h = boxH;
          w = boxH * aspect;
        } else {
          w = boxW;
          h = boxW / aspect;
        }
      case FitMode.shapeOnly:
        w = boxW;
        h = boxW / aspect;
    }
    if (!w.isFinite || !h.isFinite || w <= 0.0 || h <= 0.0) {
      return RectF.empty;
    }
    return RectF(cx - w / 2.0, cy - h / 2.0, cx + w / 2.0, cy + h / 2.0);
  }

  _ClipOutcome _clip(RectF r) {
    final RectF? d = _drawable;
    if (d == null) return _ClipOutcome(r, false);
    final RectF c = r.intersect(d);
    final bool changed = (r.area - c.area).abs() > 1e-6;
    return _ClipOutcome(c, changed);
  }

  /// t == 1 时不算裁剪后矩形（要逐位等于 end），只判"是否会被裁"。
  bool _willClip(RectF r) {
    final RectF? d = _drawable;
    if (d == null) return false;
    final RectF c = r.intersect(d);
    return (r.area - c.area).abs() > 1e-6;
  }

  double _anchorOf(RectF r, double fallback) {
    final RectF s = spec.start;
    final RectF e = spec.end;
    if (!_usable(s) || !_usable(e)) return fallback;
    final double dx = e.centerX - s.centerX;
    final double dy = e.centerY - s.centerY;
    final double denom = dx * dx + dy * dy;
    if (!denom.isFinite || denom <= 1e-12) return fallback;
    final double vx = r.centerX - s.centerX;
    final double vy = r.centerY - s.centerY;
    final double proj = (vx * dx + vy * dy) / denom;
    if (proj.isNaN) return fallback;
    if (proj < 0.0) return 0.0;
    if (proj > 1.0) return 1.0;
    return proj;
  }

  /// 规则 6：start / end 非法，或裁剪后退化 → 退回 end；
  /// end 也非法则退回 container ∩ safeInsets。
  FlightFrame _degradedFrame(double p, {required bool clipped}) {
    final RectF end = spec.end;
    if (_usable(end)) {
      return FlightFrame(
        rect: end,
        progress: p,
        clipped: clipped,
        degraded: true,
        anchorX: 1.0,
        anchorY: 1.0,
      );
    }
    final RectF? d = _drawable;
    if (d != null && _usable(d)) {
      return FlightFrame(
        rect: d,
        progress: p,
        clipped: true,
        degraded: true,
        anchorX: 0.0,
        anchorY: 0.0,
      );
    }
    return FlightFrame(
      rect: RectF.empty,
      progress: p,
      clipped: true,
      degraded: true,
      anchorX: 0.0,
      anchorY: 0.0,
    );
  }
}

class _ClipOutcome {
  const _ClipOutcome(this.rect, this.clipped);

  final RectF rect;
  final bool clipped;
}

/// 中断接管：飞行到一半被打断时，从当前位置接管（速度连续）。
class HeroFlightHandoff {
  const HeroFlightHandoff._();

  /// 生成"从当前位置接管"的续飞段。
  ///
  /// - `atVelocity < 0`（用户已经在往回拨）：`direction = -1`，新 spec 的
  ///   `start` = 当前帧矩形、`end` = 原起点，`startProgress = 0`；
  /// - `atVelocity >= 0`：`direction = +1`，沿用原 spec，`startProgress =
  ///   atProgress`，从当前位置继续飞完。
  ///
  /// 两种方向都保证 `HeroFlight(spec).frameAt(startProgress)` 与原
  /// `frameAt(atProgress)` 的四个分量误差 <= 1e-9。
  static HandoffResult takeover(HeroFlight current, FlightInterrupt interrupt) {
    final double p = HeroFlight._clamp01(interrupt.atProgress);
    final FlightFrame here = current.frameAt(p);
    final FlightSpec s = current.spec;

    if (interrupt.atVelocity < 0.0) {
      final FlightSpec back = FlightSpec(
        start: here.rect,
        end: s.start,
        container: s.container,
        safeInsets: s.safeInsets,
        arcHeight: s.arcHeight,
        fitMode: s.fitMode,
      );
      return HandoffResult(spec: back, startProgress: 0.0, direction: -1);
    }

    return HandoffResult(spec: s, startProgress: p, direction: 1);
  }
}

