// file: lib/core/gesture/zoom_transform.dart
import 'dart:math' as math;

/// 数值比较常量。缩放判定用 1e-6，几何/锚点判定用 1e-9。
const double kScaleEps = 1e-6;
const double kGeomEps = 1e-9;
const double kMotionEps = 0.5;

double _clampD(double v, double lo, double hi) {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

double _safe(double v, double fallback) => v.isFinite ? v : fallback;

double _distance(Point2D a, Point2D b) {
  final dx = b.x - a.x;
  final dy = b.y - a.y;
  return math.sqrt(dx * dx + dy * dy);
}

Point2D _midpoint(Point2D a, Point2D b) => Point2D(
      x: (a.x + b.x) / 2.0,
      y: (a.y + b.y) / 2.0,
    );

/// 视口尺寸（像素）。非正或非有限视为脏输入。
class ViewportSize {
  final double width;
  final double height;

  const ViewportSize({required this.width, required this.height});

  bool get isValid =>
      width.isFinite && height.isFinite && width > 0.0 && height > 0.0;
}

/// 图片原始尺寸（像素）。非正或非有限视为脏输入。
class ImageSize {
  final double width;
  final double height;

  const ImageSize({required this.width, required this.height});

  bool get isValid =>
      width.isFinite && height.isFinite && width > 0.0 && height > 0.0;
}

/// 视口坐标点。
class Point2D {
  final double x;
  final double y;

  const Point2D({required this.x, required this.y});

  bool get isFinite => x.isFinite && y.isFinite;

  @override
  String toString() => 'Point2D($x, $y)';
}

/// 二维位移增量。
class OffsetDelta {
  final double x;
  final double y;

  const OffsetDelta({required this.x, required this.y});

  @override
  String toString() => 'OffsetDelta($x, $y)';
}

/// 二维速度（像素/秒），触边时按规则保留。
class Velocity {
  final double x;
  final double y;

  const Velocity({required this.x, required this.y});

  bool get isZero => x == 0.0 && y == 0.0;

  @override
  String toString() => 'Velocity($x, $y)';
}

/// 不可变变换状态：dx/dy 是内容左上角在视口中的位置。
class ZoomState {
  final double scale;
  final double dx;
  final double dy;

  const ZoomState({required this.scale, required this.dx, required this.dy});

  /// 内容坐标 x -> 视口坐标 x。
  double contentXToView(double x) {
    final ux = _safe(x, 0.0);
    final s = _safe(scale, 0.0);
    final d = _safe(dx, 0.0);
    return ux * s + d;
  }

  /// 内容坐标 y -> 视口坐标 y。
  double contentYToView(double y) {
    final uy = _safe(y, 0.0);
    final s = _safe(scale, 0.0);
    final d = _safe(dy, 0.0);
    return uy * s + d;
  }

  /// 视口坐标 x -> 内容坐标 x。scale == 0 / 非有限时退化为一个有限值，
  /// 保证任何路径都不返回 NaN 或 Infinity。
  double viewToContentX(double x) {
    final px = _safe(x, 0.0);
    final s = (scale.isFinite && scale != 0.0) ? scale : 1.0;
    final d = _safe(dx, 0.0);
    return (px - d) / s;
  }

  /// 视口坐标 y -> 内容坐标 y。保护规则同 viewToContentX。
  double viewToContentY(double y) {
    final py = _safe(y, 0.0);
    final s = (scale.isFinite && scale != 0.0) ? scale : 1.0;
    final d = _safe(dy, 0.0);
    return (py - d) / s;
  }

  ZoomState copyWith({double? scale, double? dx, double? dy}) => ZoomState(
        scale: scale ?? this.scale,
        dx: dx ?? this.dx,
        dy: dy ?? this.dy,
      );

  bool sameAs(ZoomState other) =>
      scale == other.scale && dx == other.dx && dy == other.dy;

  @override
  bool operator ==(Object other) =>
      other is ZoomState &&
      scale == other.scale &&
      dx == other.dx &&
      dy == other.dy;

  @override
  int get hashCode => Object.hash(scale, dx, dy);

  @override
  String toString() => 'ZoomState(scale=$scale, dx=$dx, dy=$dy)';
}

/// fit 比例与限幅。脏输入下 fitScale=0 / minScale=0 / maxScale=1。
class ZoomLimits {
  final double fitScale;
  final double minScale;
  final double maxScale;
  final List<String> notes;

  const ZoomLimits({
    required this.fitScale,
    required this.minScale,
    required this.maxScale,
    required this.notes,
  });
}

/// 夹偏移后的结果。
class OffsetResult {
  final ZoomState state;
  final bool clampedX;
  final bool clampedY;
  final List<String> notes;

  const OffsetResult({
    required this.state,
    required this.clampedX,
    required this.clampedY,
    required this.notes,
  });
}

/// 缩放/双击的结果。
class ZoomResult {
  final ZoomState state;
  final bool clampedX;
  final bool clampedY;
  final List<String> notes;

  const ZoomResult({
    required this.state,
    required this.clampedX,
    required this.clampedY,
    required this.notes,
  });
}

/// 双击语义：center 把点击点移到视口中心；anchor 让点击点原地不动。
enum DoubleTapMode { center, anchor }

/// 平移锁定轴。
enum LockAxis { none, horizontal, vertical }

/// 指头数变化后的手势模式。
enum GestureMode { drag, pinch }

/// settle 结果：目标状态与是否需要动画过渡。
class SettleResult {
  final ZoomState target;
  final bool needsAnimation;
  final List<String> notes;

  const SettleResult({
    required this.target,
    required this.needsAnimation,
    required this.notes,
  });
}

/// 平移结果。触边时 residualVelocity 保留输入速度，未触边为零向量。
class PanResult {
  final ZoomState state;
  final bool hitEdgeX;
  final bool hitEdgeY;
  final Velocity residualVelocity;
  final List<String> notes;

  const PanResult({
    required this.state,
    required this.hitEdgeX,
    required this.hitEdgeY,
    required this.residualVelocity,
    required this.notes,
  });
}

/// 单帧捏合更新：factor 相对 beginPinch 的基准，锚点为两指中点。
class PinchUpdate {
  final double factor;
  final Point2D anchor;
  final ZoomResult result;
  final List<String> notes;

  const PinchUpdate({
    required this.factor,
    required this.anchor,
    required this.result,
    required this.notes,
  });
}

/// 捏合会话。基准在 beginPinch 时一次性固定，避免逐帧累积误差。
class PinchSession {
  final ZoomSolver solver;
  final ZoomState baseState;
  final double baseDistance;
  final Point2D baseAnchor;

  const PinchSession({
    required this.solver,
    required this.baseState,
    required this.baseDistance,
    required this.baseAnchor,
  });

  PinchUpdate updatePinch(Point2D p1, Point2D p2) {
    final notes = <String>[];
    if (!p1.isFinite || !p2.isFinite) {
      notes.add('updatePinch 收到非有限坐标，factor=1 并沿用基准状态');
      return PinchUpdate(
        factor: 1.0,
        anchor: baseAnchor,
        result: ZoomResult(
          state: baseState,
          clampedX: false,
          clampedY: false,
          notes: notes,
        ),
        notes: List<String>.unmodifiable(notes),
      );
    }
    final d = _distance(p1, p2);
    final factor = baseDistance > kGeomEps ? d / baseDistance : 1.0;
    if (baseDistance <= kGeomEps) {
      notes.add('基准两指距离过小，factor 固定为 1');
    }
    final anchor = _midpoint(p1, p2);
    // 规则 6：中点为锚点，走规则 3（zoomAt 内部先夹 scale 再算 offset）。
    final zoomed = solver.zoomAt(baseState, anchor, factor);
    notes.addAll(zoomed.notes);
    return PinchUpdate(
      factor: factor,
      anchor: anchor,
      result: zoomed,
      notes: List<String>.unmodifiable(notes),
    );
  }
}

/// 指头数变化结果。2 -> 1 后 state 就是当前状态，单指拖动从它起步。
class PointerTransition {
  final int from;
  final int to;
  final GestureMode mode;
  final PinchSession? pinchSession;
  final ZoomState state;
  final bool baselineReset;
  final List<String> notes;

  const PointerTransition({
    required this.from,
    required this.to,
    required this.mode,
    required this.pinchSession,
    required this.state,
    required this.baselineReset,
    required this.notes,
  });
}

/// 纯数值缩放平移求解器。不碰 Widget / Transform / 手势识别器。
class ZoomSolver {
  final ViewportSize viewport;
  final ImageSize image;
  final double maxMultiplier;

  const ZoomSolver({
    required this.viewport,
    required this.image,
    this.maxMultiplier = 4.0,
  });

  /// 变换计算的输入门槛：视口与图片都必须正且有限。
  bool get _inputsValid => viewport.isValid && image.isValid;

  /// 规则 2：fit 比例与限幅。任一维非正/非有限时全部降级并记 notes。
  ZoomLimits get limits {
    final notes = <String>[];
    if (!viewport.isValid) {
      notes.add('viewport 任一维 <= 0 或非有限：fitScale=0, minScale=0, maxScale=1');
      return ZoomLimits(
        fitScale: 0.0,
        minScale: 0.0,
        maxScale: 1.0,
        notes: List<String>.unmodifiable(notes),
      );
    }
    if (!image.isValid) {
      notes.add('image 任一维 <= 0 或非有限：fitScale=0, minScale=0, maxScale=1');
      return ZoomLimits(
        fitScale: 0.0,
        minScale: 0.0,
        maxScale: 1.0,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final fit = math.min(viewport.width / image.width, viewport.height / image.height);
    if (!fit.isFinite || fit <= 0.0) {
      notes.add('fit 计算结果非正或非有限：降级为 fitScale=0, minScale=0, maxScale=1');
      return ZoomLimits(
        fitScale: 0.0,
        minScale: 0.0,
        maxScale: 1.0,
        notes: List<String>.unmodifiable(notes),
      );
    }
    var multiplier = maxMultiplier;
    if (!multiplier.isFinite || multiplier <= 0.0) {
      notes.add('maxMultiplier 非正或非有限：回退为 4.0');
      multiplier = 4.0;
    }
    var max = fit * multiplier;
    if (!max.isFinite || max <= 0.0) {
      notes.add('maxScale 计算溢出：回退为 1.0');
      max = 1.0;
    }
    return ZoomLimits(
      fitScale: fit,
      minScale: fit,
      maxScale: max,
      notes: List<String>.unmodifiable(notes),
    );
  }

  ZoomState _sanitizeState(ZoomState state, List<String> notes, double fitScale) {
    var s = state.scale;
    if (!s.isFinite || s <= 0.0) {
      notes.add('scale 为 NaN/Inf/<=0：降级为 fitScale=$fitScale');
      s = fitScale;
    }
    var dx = state.dx;
    var dy = state.dy;
    if (!dx.isFinite) {
      notes.add('dx 非有限：按 0 处理');
      dx = 0.0;
    }
    if (!dy.isFinite) {
      notes.add('dy 非有限：按 0 处理');
      dy = 0.0;
    }
    return ZoomState(scale: s, dx: dx, dy: dy);
  }

  /// 规则 4：内容小于视口时居中（唯一解），否则夹进 [vp - content, 0]。
  OffsetResult clampOffset(ZoomState state) {
    final notes = <String>[];
    if (!_inputsValid) {
      notes.add('viewport/image 非正或非有限：不夹取，原样返回');
      return OffsetResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final lim = limits;
    notes.addAll(lim.notes);
    final z = _sanitizeState(state, notes, lim.fitScale);

    final iw = image.isValid ? image.width : 0.0;
    final ih = image.isValid ? image.height : 0.0;
    if (!image.isValid) {
      notes.add('image 非正或非有限：contentW/contentH 按 0 处理并居中');
    }
    final contentW = iw * z.scale;
    final contentH = ih * z.scale;

    double newDx;
    var clampedX = false;
    if (contentW <= viewport.width) {
      newDx = (viewport.width - contentW) / 2.0;
      if ((z.dx - newDx).abs() > kGeomEps) clampedX = true;
    } else {
      newDx = _clampD(z.dx, viewport.width - contentW, 0.0);
      if ((newDx - z.dx).abs() > kGeomEps) clampedX = true;
    }

    double newDy;
    var clampedY = false;
    if (contentH <= viewport.height) {
      newDy = (viewport.height - contentH) / 2.0;
      if ((z.dy - newDy).abs() > kGeomEps) clampedY = true;
    } else {
      newDy = _clampD(z.dy, viewport.height - contentH, 0.0);
      if ((newDy - z.dy).abs() > kGeomEps) clampedY = true;
    }

    final result = ZoomState(scale: z.scale, dx: newDx, dy: newDy);
    if (clampedX || clampedY) {
      notes.add('offset 被夹取：clampedX=$clampedX, clampedY=$clampedY');
    }
    return OffsetResult(
      state: result,
      clampedX: clampedX,
      clampedY: clampedY,
      notes: List<String>.unmodifiable(notes),
    );
  }

  /// 规则 3：先夹 scale，再用最终 scale 由锚点重算 offset，最后夹边界。
  ZoomResult zoomAt(ZoomState state, Point2D pointer, double factor) {
    final notes = <String>[];
    if (!_inputsValid) {
      notes.add('viewport/image 非正或非有限：返回原 state');
      return ZoomResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    if (!pointer.isFinite) {
      notes.add('pointer 含 NaN/Inf：返回原 state');
      return ZoomResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final lim = limits;
    notes.addAll(lim.notes);
    final z = _sanitizeState(state, notes, lim.fitScale);

    var f = factor;
    if (!f.isFinite || f <= 0.0) {
      notes.add('factor 非正或非有限：按 1.0 处理');
      f = 1.0;
    }

    // 顺序不可换：先夹 scale，再用最终 scale 反推 offset。
    final rawScale = z.scale * f;
    final scale = _clampD(rawScale, lim.minScale, lim.maxScale);
    final u = z.viewToContentX(pointer.x);
    final v = z.viewToContentY(pointer.y);
    final wanted = ZoomState(
      scale: scale,
      dx: pointer.x - u * scale,
      dy: pointer.y - v * scale,
    );
    final clamped = clampOffset(wanted);
    notes.addAll(clamped.notes);
    return ZoomResult(
      state: clamped.state,
      clampedX: clamped.clampedX,
      clampedY: clamped.clampedY,
      notes: List<String>.unmodifiable(notes),
    );
  }

  /// 规则 5：双击。已在 maxScale 附近则还原到 fitScale。
  ZoomResult doubleTap(
    ZoomState state,
    Point2D pointer,
    double targetMultiplier, {
    DoubleTapMode mode = DoubleTapMode.center,
  }) {
    final notes = <String>[];
    if (!_inputsValid) {
      notes.add('viewport/image 非正或非有限：返回原 state');
      return ZoomResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    if (!pointer.isFinite) {
      notes.add('pointer 含 NaN/Inf：返回原 state');
      return ZoomResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final lim = limits;
    notes.addAll(lim.notes);
    final z = _sanitizeState(state, notes, lim.fitScale);

    var m = targetMultiplier;
    if (!m.isFinite || m <= 0.0) {
      notes.add('targetMultiplier 非正或非有限：按 1.0 处理');
      m = 1.0;
    }
    final atMax = (lim.maxScale - z.scale).abs() <= kScaleEps;
    final targetScale = atMax
        ? lim.fitScale
        : _clampD(z.scale * m, lim.minScale, lim.maxScale);
    if (atMax) notes.add('已处于 maxScale（误差 $kScaleEps 内）：还原到 fitScale');

    final u = z.viewToContentX(pointer.x);
    final v = z.viewToContentY(pointer.y);
    final anchorX = mode == DoubleTapMode.center ? viewport.width / 2.0 : pointer.x;
    final anchorY =
        mode == DoubleTapMode.center ? viewport.height / 2.0 : pointer.y;
    final wanted = ZoomState(
      scale: targetScale,
      dx: anchorX - u * targetScale,
      dy: anchorY - v * targetScale,
    );
    final clamped = clampOffset(wanted);
    notes.addAll(clamped.notes);
    return ZoomResult(
      state: clamped.state,
      clampedX: clamped.clampedX,
      clampedY: clamped.clampedY,
      notes: List<String>.unmodifiable(notes),
    );
  }

  /// 规则 6：以当前两指距离和当前 scale 建基准。
  PinchSession beginPinch(Point2D p1, Point2D p2, ZoomState state) {
    final d = (!p1.isFinite || !p2.isFinite) ? 0.0 : _distance(p1, p2);
    final anchor = (!p1.isFinite || !p2.isFinite)
        ? Point2D(x: viewport.width / 2.0, y: viewport.height / 2.0)
        : _midpoint(p1, p2);
    return PinchSession(
      solver: this,
      baseState: state,
      baseDistance: d.isFinite ? d : 0.0,
      baseAnchor: anchor,
    );
  }

  /// 规则 7：指头数变化一律重置基准；1->2 可同时给出坐标建捏合基准。
  PointerTransition onPointerCountChanged(
    int from,
    int to,
    ZoomState state, {
    Point2D? p1,
    Point2D? p2,
  }) {
    final notes = <String>['指头数 $from -> $to：重置手势基准'];
    final needsPinch = to >= 2;
    PinchSession? session;
    if (needsPinch && p1 != null && p2 != null) {
      session = beginPinch(p1, p2, state);
    } else if (needsPinch) {
      notes.add('未提供双指坐标：pinchSession 为空，请调用 beginPinch 重建基准');
    }
    if (!needsPinch && from >= 2) {
      notes.add('2 -> 1：单指拖动以当前 offset 为起点，不叠加捏合期间位移');
    }
    return PointerTransition(
      from: from,
      to: to,
      mode: needsPinch ? GestureMode.pinch : GestureMode.drag,
      pinchSession: session,
      state: state,
      baselineReset: true,
      notes: List<String>.unmodifiable(notes),
    );
  }

  /// 规则 8：越界橡皮筋。offset 仍按规则 3/4 算，不在手指路径上硬夹。
  ZoomResult applyWithRubberBand(
    ZoomState state,
    double factor, {
    double rubber = 0.4,
    Point2D? pointer,
  }) {
    final notes = <String>[];
    if (!_inputsValid) {
      notes.add('viewport/image 非正或非有限：返回原 state');
      return ZoomResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final lim = limits;
    notes.addAll(lim.notes);
    final z = _sanitizeState(state, notes, lim.fitScale);

    var f = factor;
    if (!f.isFinite || f <= 0.0) {
      notes.add('factor 非正或非有限：按 1.0 处理');
      f = 1.0;
    }
    var r = rubber;
    if (!r.isFinite || r < 0.0 || r > 1.0) {
      notes.add('rubber 超出 [0,1] 或非有限：回退为 0.4');
      r = 0.4;
    }
    final rawScale = z.scale * f;
    double scale;
    if (rawScale < lim.minScale) {
      scale = lim.minScale - (lim.minScale - rawScale) * r;
      notes.add('低于 minScale：按阻尼 $r 做下界橡皮筋');
    } else if (rawScale > lim.maxScale) {
      scale = lim.maxScale + (rawScale - lim.maxScale) * r;
      notes.add('高于 maxScale：按阻尼 $r 做上界橡皮筋');
    } else {
      scale = rawScale;
    }
    // 极端 factor 会让线性阻尼公式突破规则 14 的不变量区间，这里收口。
    final rubberLo = lim.minScale * (1.0 - r);
    final rubberHi = lim.maxScale * (1.0 + r);
    if (scale > rubberHi || scale < rubberLo) {
      notes.add('橡皮筋结果超出规则 14 区间：夹到 [$rubberLo, $rubberHi]');
      scale = _clampD(scale, rubberLo, rubberHi);
    }
    if (!scale.isFinite || scale < 0.0) {
      notes.add('橡皮筋结果非法：回退为 minScale');
      scale = lim.minScale;
    }

    final p = pointer ?? Point2D(x: viewport.width / 2.0, y: viewport.height / 2.0);
    if (!p.isFinite) {
      notes.add('pointer 含 NaN/Inf：返回原 state');
      return ZoomResult(
        state: state,
        clampedX: false,
        clampedY: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final u = z.viewToContentX(p.x);
    final v = z.viewToContentY(p.y);
    final wanted = ZoomState(
      scale: scale,
      dx: p.x - u * scale,
      dy: p.y - v * scale,
    );
    final clamped = clampOffset(wanted);
    notes.addAll(clamped.notes);
    return ZoomResult(
      state: clamped.state,
      clampedX: clamped.clampedX,
      clampedY: clamped.clampedY,
      notes: List<String>.unmodifiable(notes),
    );
  }

  /// 规则 9：回弹到限幅区间内，重算 offset 并夹边界。
  SettleResult settle(ZoomState state) {
    final notes = <String>[];
    if (!_inputsValid) {
      notes.add('viewport/image 非正或非有限：不回弹，返回原 state');
      return SettleResult(
        target: state,
        needsAnimation: false,
        notes: List<String>.unmodifiable(notes),
      );
    }
    final lim = limits;
    notes.addAll(lim.notes);
    final z = _sanitizeState(state, notes, lim.fitScale);
    final scale = _clampD(z.scale, lim.minScale, lim.maxScale);
    final clamped = clampOffset(z.copyWith(scale: scale));
    notes.addAll(clamped.notes);
    final needsAnimation = (scale - z.scale).abs() > kScaleEps ||
        (clamped.state.dx - z.dx).abs() > kMotionEps ||
        (clamped.state.dy - z.dy).abs() > kMotionEps;
    return SettleResult(
      target: clamped.state,
      needsAnimation: needsAnimation,
      notes: List<String>.unmodifiable(notes),
    );
  }

  /// 规则 10/11：平移、触边判定、速度保留、锁定轴。
  PanResult pan(
    ZoomState state,
    OffsetDelta delta, {
    Velocity velocity = const Velocity(x: 0.0, y: 0.0),
    LockAxis lockAxis = LockAxis.none,
  }) {
    final notes = <String>[];
    if (!_inputsValid) {
      notes.add('viewport/image 非正或非有限：不平移，返回原 state');
      return PanResult(
        state: state,
        hitEdgeX: false,
        hitEdgeY: false,
        residualVelocity: const Velocity(x: 0.0, y: 0.0),
        notes: List<String>.unmodifiable(notes),
      );
    }
    final lim = limits;
    notes.addAll(lim.notes);
    final z = _sanitizeState(state, notes, lim.fitScale);

    final ddx = _safe(delta.x, 0.0);
    final ddy = _safe(delta.y, 0.0);
    if (ddx != delta.x || ddy != delta.y) {
      notes.add('delta 含非有限值：对应分量按 0 处理');
    }
    final wantDx = lockAxis == LockAxis.vertical ? z.dx : z.dx + ddx;
    final wantDy = lockAxis == LockAxis.horizontal ? z.dy : z.dy + ddy;
    if (lockAxis != LockAxis.none) notes.add('lockAxis=$lockAxis：锁定轴 offset 保持不变');

    final clamped = clampOffset(z.copyWith(dx: wantDx, dy: wantDy));
    notes.addAll(clamped.notes);
    final requestedX = wantDx - z.dx;
    final requestedY = wantDy - z.dy;
    final appliedX = clamped.state.dx - z.dx;
    final appliedY = clamped.state.dy - z.dy;
    final hitEdgeX = requestedX.abs() > kGeomEps &&
        (requestedX - appliedX).abs() > kGeomEps;
    final hitEdgeY = requestedY.abs() > kGeomEps &&
        (requestedY - appliedY).abs() > kGeomEps;

    final vx = _safe(velocity.x, 0.0);
    final vy = _safe(velocity.y, 0.0);
    return PanResult(
      state: clamped.state,
      hitEdgeX: hitEdgeX,
      hitEdgeY: hitEdgeY,
      residualVelocity: Velocity(x: hitEdgeX ? vx : 0.0, y: hitEdgeY ? vy : 0.0),
      notes: List<String>.unmodifiable(notes),
    );
  }
}

/// 规则 14 的不变量检查：允许橡皮筋带来的 [min*(1-rubber), max*(1+rubber)] 区间。
bool isWithinInvariant(
  ZoomState state,
  ZoomLimits limits, {
  double rubber = 0.4,
}) {
  final s = state.scale;
  if (!s.isFinite || !state.dx.isFinite || !state.dy.isFinite) return false;
  final safeRubber = (rubber.isFinite && rubber >= 0.0 && rubber <= 1.0)
      ? rubber
      : 0.4;
  final lo = limits.minScale * (1.0 - safeRubber) - kGeomEps;
  final hi = limits.maxScale * (1.0 + safeRubber) + kGeomEps;
  if (s < lo || s > hi) return false;
  return true;
}
