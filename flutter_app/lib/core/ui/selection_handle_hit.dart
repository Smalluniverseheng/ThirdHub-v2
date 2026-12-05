// file: lib/core/ui/selection_handle_hit.dart

import 'dart:math' as math;

/// 选区端点手柄的几何描述（纯逻辑，不依赖 Flutter）。
class HandleRect {
  const HandleRect({
    required this.anchorX,
    required this.anchorY,
    required this.width,
    required this.height,
    required this.isStart,
  });

  /// 手柄锚点（选区端点）x。
  final double anchorX;

  /// 手柄锚点（选区端点）y。
  final double anchorY;

  /// 手柄自身宽度。
  final double width;

  /// 手柄自身高度；手柄实际占据的框顶视为 anchorY - height。
  final double height;

  /// true = 选区起点手柄；false = 选区终点手柄。
  final bool isStart;
}

/// 视口矩形。
class ViewportRect {
  const ViewportRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  final double left;
  final double top;
  final double width;
  final double height;
}

/// 命中结果枚举。
enum HandleHit { none, start, end }

/// 命中判定结果。
class HitResult {
  const HitResult({
    required this.hit,
    required this.distance,
    required this.reason,
  });

  final HandleHit hit;

  /// 命中时为 0；未命中时为最近手柄命中区边缘的距离（非负）。
  final double distance;

  /// 'hit' | 'out-of-viewport' | 'too-far' | 'degenerate'
  final String reason;
}

/// 单帧自动滚动步进结果。
class AutoScrollStep {
  const AutoScrollStep({
    required this.dy,
    required this.active,
    required this.zone,
  });

  /// 本帧应滚动的像素，正 = 内容上移（往下看），负 = 往上看。
  final double dy;

  final bool active;

  /// 'top' | 'bottom' | 'none'
  final String zone;
}

/// 选区手柄命中 + 边缘自动滚动求解器。
///
/// 纯逻辑：不读时钟、不用 Random、不 import flutter。
/// 时间一律由调用方以 dtMs 传入。
class SelectionHandleSolver {
  const SelectionHandleSolver({
    this.hitRadius = 24.0,
    this.cornerRadius = 8.0,
    this.minTouchSize = 44.0,
    this.edgeZone = 56.0,
    this.maxSpeed = 1200.0,
    this.minSpeed = 120.0,
  });

  final double hitRadius;
  final double cornerRadius;
  final double minTouchSize;
  final double edgeZone;
  final double maxSpeed;
  final double minSpeed;

  static const HitResult _degenerate = HitResult(
    hit: HandleHit.none,
    distance: double.infinity,
    reason: 'degenerate',
  );

  static const AutoScrollStep _idle = AutoScrollStep(
    dy: 0.0,
    active: false,
    zone: 'none',
  );

  /// 命中判定。`handles` 长度 0/1/2。
  ///
  /// 判定顺序（不可交换）：
  /// 1. 入参净化（非有限 / 视口退化 -> degenerate）
  /// 2. 视口闸门（点在视口外 -> out-of-viewport，先于命中）
  /// 3. 空手柄表 -> degenerate
  /// 4. 圆角矩形命中区 + 三级优先级比较器
  /// 5. 都未命中 -> too-far
  HitResult hitTest(
    double x,
    double y,
    List<HandleRect> handles,
    ViewportRect viewport,
  ) {
    // ---- 1. 入参净化 ----
    if (!x.isFinite || !y.isFinite) return _degenerate;
    if (!viewport.left.isFinite ||
        !viewport.top.isFinite ||
        !viewport.width.isFinite ||
        !viewport.height.isFinite) {
      return _degenerate;
    }
    if (viewport.width <= 0 || viewport.height <= 0) return _degenerate;
    for (final h in handles) {
      if (!h.anchorX.isFinite ||
          !h.anchorY.isFinite ||
          !h.width.isFinite ||
          !h.height.isFinite) {
        return _degenerate;
      }
    }

    // ---- 2. 视口闸门（先于命中，闭区间） ----
    final inViewport = x >= viewport.left &&
        x <= viewport.left + viewport.width &&
        y >= viewport.top &&
        y <= viewport.top + viewport.height;
    if (!inViewport) {
      return HitResult(
        hit: HandleHit.none,
        distance: _nearestEdgeDistance(x, y, handles),
        reason: 'out-of-viewport',
      );
    }

    // ---- 3. 退化：空手柄表 ----
    if (handles.isEmpty) return _degenerate;

    // ---- 4/5. 命中区构造 + 三级优先级 ----
    HandleRect? best;
    var bestSdf = double.infinity;
    for (final h in handles) {
      final sdf = _hitZoneSdf(x, y, h);
      if (sdf <= 0) {
        if (best == null || _compareCandidates(x, y, h, best) < 0) {
          best = h;
        }
      }
      if (sdf < bestSdf) bestSdf = sdf;
    }

    if (best == null) {
      // ---- 6. 都未命中：too-far，距离为最近命中区边缘距离（非负） ----
      final d = bestSdf.isFinite ? math.max(bestSdf, 0.0) : double.infinity;
      return HitResult(hit: HandleHit.none, distance: d, reason: 'too-far');
    }

    // 单手柄时也按 isStart 原样回传，不改写。
    return HitResult(
      hit: best.isStart ? HandleHit.start : HandleHit.end,
      distance: 0.0,
      reason: 'hit',
    );
  }

  /// 自动滚动：`pointerY` 是拖拽中的指针 y，`dtMs` 由调用方给。
  AutoScrollStep autoScroll(
    double pointerY,
    ViewportRect viewport,
    double dtMs,
  ) {
    // dt 非正 / 非有限：不许按上一帧惯性继续滚。
    if (!dtMs.isFinite || dtMs <= 0) return _idle;
    if (!pointerY.isFinite) return _idle;
    if (!viewport.left.isFinite ||
        !viewport.top.isFinite ||
        !viewport.width.isFinite ||
        !viewport.height.isFinite) {
      return _idle;
    }
    if (viewport.width <= 0 || viewport.height <= 0) return _idle;
    // edgeZone <= 0：永不触发。
    if (!edgeZone.isFinite || edgeZone <= 0) return _idle;

    final topEdge = viewport.top;
    final bottomEdge = viewport.top + viewport.height;
    // 指针必须在视口内（y 向，闭区间）。
    if (pointerY < topEdge || pointerY > bottomEdge) return _idle;

    final distTop = pointerY - topEdge;
    final distBottom = bottomEdge - pointerY;

    String zone;
    double dist;
    if (distTop < edgeZone && distTop <= distBottom) {
      zone = 'top';
      dist = distTop;
    } else if (distBottom < edgeZone) {
      zone = 'bottom';
      dist = distBottom;
    } else {
      return _idle;
    }

    // 侵入比 t 夹在 [0,1]，平方缓入。
    var t = 1.0 - dist / edgeZone;
    if (t < 0.0) t = 0.0;
    if (t > 1.0) t = 1.0;
    var speed = minSpeed + (maxSpeed - minSpeed) * t * t;
    if (!speed.isFinite || speed < 0) speed = 0.0;
    // 单帧位移上限：|dy| <= maxSpeed * dtMs / 1000 恒成立。
    if (speed > maxSpeed) speed = maxSpeed;

    final magnitude = speed * dtMs / 1000.0;
    return AutoScrollStep(
      dy: zone == 'top' ? -magnitude : magnitude,
      active: true,
      zone: zone,
    );
  }

  /// 命中区边长：不小于 minTouchSize，也不小于 2 * hitRadius。
  double get _side => math.max(minTouchSize, 2 * hitRadius);

  /// 点到手柄命中区（圆角矩形）的带符号距离：
  /// <= 0 表示命中，> 0 表示到命中区边缘的欧氏距离。
  ///
  /// 命中区构造：以 anchorX 水平居中、边长为 _side 的正方形，
  /// 顶边对齐 anchorY - height（即手柄实际占据框的顶边），
  /// 四角按 cornerRadius 倒圆。用圆角矩形 SDF 判定，四角无 45° 死区。
  double _hitZoneSdf(double x, double y, HandleRect h) {
    final side = _side;
    var r = cornerRadius;
    if (!r.isFinite || r < 0) r = 0.0;
    if (r > side / 2) r = side / 2;

    final cx = h.anchorX;
    final cy = h.anchorY - h.height + side / 2;
    final halfInner = side / 2 - r;

    final qx = (x - cx).abs() - halfInner;
    final qy = (y - cy).abs() - halfInner;
    final outsideX = qx > 0 ? qx : 0.0;
    final outsideY = qy > 0 ? qy : 0.0;
    final outside = math.sqrt(outsideX * outsideX + outsideY * outsideY);
    final inside = math.min(qx > qy ? qx : qy, 0.0);
    return outside + inside - r;
  }

  /// 到最近手柄命中区边缘的距离（非负）；无手柄时为 infinity。
  double _nearestEdgeDistance(double x, double y, List<HandleRect> handles) {
    var best = double.infinity;
    for (final h in handles) {
      final sdf = _hitZoneSdf(x, y, h);
      if (sdf < best) best = sdf;
    }
    if (!best.isFinite) return double.infinity;
    return best > 0 ? best : 0.0;
  }

  /// 三级优先级比较器（写死在同一个比较器里）：
  /// 1. 离锚点更近的 y 优先；
  /// 2. y 相同则 isStart 优先；
  /// 3. 再按到锚点的欧氏距离升序。
  /// 返回 < 0 表示 a 优先于 b。
  int _compareCandidates(double x, double y, HandleRect a, HandleRect b) {
    final dya = (a.anchorY - y).abs();
    final dyb = (b.anchorY - y).abs();
    if (dya != dyb) return dya < dyb ? -1 : 1;
    if (a.isStart != b.isStart) return a.isStart ? -1 : 1;
    final da = _pointDistance(x, y, a.anchorX, a.anchorY);
    final db = _pointDistance(x, y, b.anchorX, b.anchorY);
    if (da != db) return da < db ? -1 : 1;
    return 0;
  }

  double _pointDistance(double x1, double y1, double x2, double y2) {
    final dx = x1 - x2;
    final dy = y1 - y2;
    return math.sqrt(dx * dx + dy * dy);
  }
}
