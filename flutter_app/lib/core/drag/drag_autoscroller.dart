// file: lib/core/drag/drag_autoscroller.dart

import 'dart:math' as math;

import 'autoscroll_config.dart';

/// 指针所处的滚动区。`topExclusive` = 上边缘带（向上滚），`bottom` = 下边缘带。
enum DragZone { topExclusive, none, bottom }

/// 单帧求解结果。`delta > 0` 表示向列表尾部方向滚动。
class AutoScrollFrame {
  const AutoScrollFrame({
    required this.delta, // 本帧应滚动的位移（正 = 向列表尾部方向）
    required this.velocity, // 本帧速度 px/s（带符号）
    required this.zone,
    required this.clampedByEdge, // 是否因为到边界被夹紧过
    required this.usedStale, // 是否因为指针过期而返回 0
  });

  final double delta;
  final double velocity;
  final DragZone zone;
  final bool clampedByEdge;
  final bool usedStale;

  /// 零位移帧（未拖动 / 不在边缘带 / 同帧重复调用）。
  static const AutoScrollFrame zero = AutoScrollFrame(
    delta: 0.0,
    velocity: 0.0,
    zone: DragZone.none,
    clampedByEdge: false,
    usedStale: false,
  );

  @override
  String toString() => 'AutoScrollFrame(delta: $delta, velocity: $velocity, '
      'zone: $zone, clampedByEdge: $clampedByEdge, usedStale: $usedStale)';
}

/// 拖拽排序的边缘自动滚动求解器：只做纯计算，不持有任何 UI 状态。
class DragAutoScroller {
  DragAutoScroller({
    required this.config,
    required this.viewportExtent, // 视口高度（竖直列表），px
    double scrollOffset = 0,
    double maxScrollExtent = double.infinity,
  }) {
    _maxScrollExtent = _sanitizeMaxScroll(maxScrollExtent);
    _scrollOffset = _clampOffset(scrollOffset, _maxScrollExtent);
  }

  final AutoScrollConfig config;
  final double viewportExtent;

  /// late final + 初始化器，才能在字段初始化阶段读 `config`。
  late final AutoScrollConfig _cfg = config.sanitized;

  double _scrollOffset = 0.0;
  double _maxScrollExtent = double.infinity;
  double _pointerY = 0.0;
  double _velocity = 0.0;
  DragZone _zone = DragZone.none;
  bool _isDragging = false;
  bool _hasPointer = false;
  int _lastPointerMs = 0;
  int? _lastTickMs;

  /// 视口有效高度：NaN / <=0 → 0（全局降级为 none，绝不出现除零）。
  double get _effectiveViewport {
    final double vp = viewportExtent;
    if (vp.isNaN || vp <= 0.0) return 0.0;
    return vp;
  }

  /// 指针在视口内的纵向坐标（0 = 视口顶），拖动进行中每帧调一次。
  void onPointerUpdate(double pointerY, {required int nowMs}) {
    _isDragging = true;
    _hasPointer = true;
    _lastPointerMs = nowMs;
    _pointerY = pointerY;
    _recomputeZone();
  }

  /// 拖动结束/取消：立刻清状态，后续 tick 返回零位移。
  void onDragEnd() {
    _isDragging = false;
    _hasPointer = false;
    _velocity = 0.0;
    _zone = DragZone.none;
    _lastTickMs = null;
  }

  /// 手势是否处于拖动中。
  bool get isDragging => _isDragging;

  /// 当前生效速度（不做 stale 判定）。
  double get currentVelocity => _velocity;

  /// 每帧调用一次，调用即消费（同一个 nowMs 重复调用返回零位移）。
  AutoScrollFrame tick({required int nowMs}) {
    if (!_isDragging || !_hasPointer) {
      return AutoScrollFrame.zero;
    }

    // 先消费时间戳，保证同帧幂等；首帧以最近一次指针更新时间为基准。
    final int lastMs = _lastTickMs ?? _lastPointerMs;
    _lastTickMs = nowMs;

    if (_effectiveViewport <= 0.0) {
      return AutoScrollFrame.zero;
    }

    if (nowMs - _lastPointerMs > _cfg.staleMs) {
      // 指针不动就不再滚：delta 与「本帧速度」都归零，但 currentVelocity 保留。
      return const AutoScrollFrame(
        delta: 0.0,
        velocity: 0.0,
        zone: DragZone.none,
        clampedByEdge: false,
        usedStale: true,
      );
    }

    final int elapsed = nowMs - lastMs;
    // 回拨或相同 → dt 记 0（不给 1）；正向才夹到 [1, maxFrameDeltaMs]。
    final int dtMs =
        elapsed <= 0 ? 0 : math.min(elapsed, _cfg.maxFrameDeltaMs);

    if (_zone == DragZone.none || _velocity == 0.0 || dtMs == 0) {
      return AutoScrollFrame(
        delta: 0.0,
        velocity: 0.0,
        zone: _zone,
        clampedByEdge: false,
        usedStale: false,
      );
    }

    final double rawDelta = _velocity * dtMs / 1000.0;

    // 边界夹紧：到顶不许继续负向累积，到底（有限 max）不许继续正向累积。
    bool clamped = false;
    double delta = rawDelta;
    if (rawDelta < 0.0) {
      if (_scrollOffset <= 0.0) {
        delta = 0.0;
        clamped = true;
      }
    } else if (rawDelta > 0.0) {
      if (_maxScrollExtent.isFinite && _scrollOffset >= _maxScrollExtent) {
        delta = 0.0;
        clamped = true;
      }
    }

    return AutoScrollFrame(
      delta: delta,
      velocity: clamped ? 0.0 : _velocity,
      zone: _zone,
      clampedByEdge: clamped,
      usedStale: false,
    );
  }

  /// 上层真的执行完滚动后，把新位置告诉求解器（用于边界夹紧的下一帧判断）。
  void commitScrollOffset(double newOffset, {required double maxScrollExtent}) {
    _maxScrollExtent = _sanitizeMaxScroll(maxScrollExtent);
    _scrollOffset = _clampOffset(newOffset, _maxScrollExtent);
  }

  double get scrollOffset => _scrollOffset;
  double get maxScrollExtent => _maxScrollExtent;
  bool get atTop => _scrollOffset <= 0.0;
  bool get atBottom =>
      _maxScrollExtent.isFinite && _scrollOffset >= _maxScrollExtent;

  void _recomputeZone() {
    final double vp = _effectiveViewport;
    if (!_isDragging || vp <= 0.0 || !_pointerY.isFinite) {
      _zone = DragZone.none;
      _velocity = 0.0;
      return;
    }

    final double edge = _cfg.edgeExtent; // sanitized 后恒 > 0
    final double distTop = _pointerY; // 到视口顶的距离
    final double distBottom = vp - _pointerY; // 到视口底的距离

    // 边界都是严格小于：正好等于 edgeExtent 算 none。
    final bool inTop = distTop < edge;
    final bool inBottom = distBottom < edge;

    DragZone zone;
    double dist;
    if (inTop && inBottom) {
      // 视口比两倍边缘带还短：谁更近听谁的（相等取 top）。
      if (distTop <= distBottom) {
        zone = DragZone.topExclusive;
        dist = distTop;
      } else {
        zone = DragZone.bottom;
        dist = distBottom;
      }
    } else if (inTop) {
      zone = DragZone.topExclusive;
      dist = distTop;
    } else if (inBottom) {
      zone = DragZone.bottom;
      dist = distBottom;
    } else {
      _zone = DragZone.none;
      _velocity = 0.0;
      return;
    }

    // 指针跑到视口外时 dist 为负，progress 会 >1，下面统一夹到 1。
    double progress = (edge - dist) / edge;
    if (!progress.isFinite) {
      _zone = DragZone.none;
      _velocity = 0.0;
      return;
    }
    if (progress > 1.0) {
      progress = 1.0;
    }
    if (progress <= 0.0) {
      // 正好压在边缘线上：不该发生，按 none 处理。
      _zone = DragZone.none;
      _velocity = 0.0;
      return;
    }

    final double ramp = math.pow(progress, _cfg.rampExponent).toDouble();
    final double magnitude =
        _cfg.minVelocity + (_cfg.maxVelocity - _cfg.minVelocity) * ramp;

    _zone = zone;
    _velocity = zone == DragZone.topExclusive ? -magnitude : magnitude;
  }

  static double _sanitizeMaxScroll(double value) {
    if (value.isNaN) return 0.0;
    if (value < 0.0) return 0.0;
    return value;
  }

  static double _clampOffset(double value, double max) {
    // 不用 clamp()：NaN 会原样透出。
    if (value.isNaN) return 0.0;
    if (value < 0.0) return 0.0;
    if (max.isFinite && value > max) return max;
    return value;
  }
}
