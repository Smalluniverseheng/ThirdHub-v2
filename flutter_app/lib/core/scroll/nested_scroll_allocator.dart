// file: lib/core/scroll/nested_scroll_allocator.dart

import 'dart:math' as math;

import 'nested_scroll_config.dart';

/// 一次滚动的分配结果。
class ScrollAllocation {
  const ScrollAllocation({
    required this.outerDelta,
    required this.innerDelta,
    required this.overscroll,
    required this.outerAfter,
    required this.innerAfter,
    required this.clampedByOuter,
    required this.clampedByInner,
  });

  /// 分给 outer（header）的位移，带符号。
  final double outerDelta;

  /// 分给 inner（列表）的位移，带符号。
  final double innerDelta;

  /// 两个区域都吃不下、被丢弃的量，带符号。
  final double overscroll;

  /// 分配后的 outer 偏移。
  final double outerAfter;

  /// 分配后的 inner 偏移。
  final double innerAfter;

  /// 本次是否把 outer 顶到边界。
  final bool clampedByOuter;

  /// 本次是否把 inner 顶到边界。
  final bool clampedByInner;
}

/// 纯函数式的嵌套滚动偏移分配器。
class NestedScrollAllocator {
  NestedScrollAllocator._({
    required NestedScrollConfig config,
    required double outerOffset,
    required double innerOffset,
    required double innerMaxExtent,
  })  : config = config,
        _outerOffset = outerOffset,
        _innerOffset = innerOffset,
        _innerMaxExtent = innerMaxExtent;

  factory NestedScrollAllocator({
    required NestedScrollConfig config,
    double outerOffset = 0,
    double innerOffset = 0,
    double innerMaxExtent = double.infinity,
  }) {
    final NestedScrollConfig safe = config.sanitized;
    final double maxInner = _sanitizeInnerMax(innerMaxExtent);
    final double safeInnerOffset = (innerOffset.isInfinite && maxInner.isInfinite)
        ? 0.0
        : _clamp(innerOffset, 0.0, maxInner);
    return NestedScrollAllocator._(
      config: safe,
      outerOffset: _clamp(outerOffset, safe.minHeaderExtent, safe.headerExtent),
      innerOffset: safeInnerOffset,
      innerMaxExtent: maxInner,
    );
  }

  /// 已归一化的配置。
  final NestedScrollConfig config;

  double _outerOffset;
  double _innerOffset;
  final double _innerMaxExtent;

  double get outerOffset => _outerOffset;
  double get innerOffset => _innerOffset;
  double get innerMaxExtent => _innerMaxExtent;
  double get headerExtent => config.headerExtent;

  /// outerOffset / headerExtent，headerExtent == 0 时返回 0。
  double get collapseProgress {
    final double header = headerExtent;
    return header == 0.0 ? 0.0 : _outerOffset / header;
  }

  /// 分配一次位移，不改变内部状态。
  ScrollAllocation allocate(double delta) {
    if (!delta.isFinite || delta == 0.0) {
      return ScrollAllocation(
        outerDelta: 0.0,
        innerDelta: 0.0,
        overscroll: 0.0,
        outerAfter: _outerOffset,
        innerAfter: _innerOffset,
        clampedByOuter: false,
        clampedByInner: false,
      );
    }

    if (delta > 0.0) {
      final double roomOuter = headerExtent - _outerOffset;
      final bool hitOuter = delta >= roomOuter;
      final double takeOuter = hitOuter ? roomOuter : delta;

      final double rest = delta - takeOuter;
      final double roomInner = innerMaxExtent - _innerOffset;
      final bool hitInner = rest >= roomInner;
      final double takeInner = hitInner ? roomInner : rest;

      return ScrollAllocation(
        outerDelta: takeOuter,
        innerDelta: takeInner,
        overscroll: rest - takeInner,
        outerAfter: hitOuter ? headerExtent : _outerOffset + takeOuter,
        innerAfter: hitInner ? innerMaxExtent : _innerOffset + takeInner,
        clampedByOuter: hitOuter && roomOuter > 0.0,
        clampedByInner: hitInner && roomInner > 0.0 && roomInner.isFinite,
      );
    }

    final double wantBack = -delta;
    final bool hitInnerBack = wantBack >= _innerOffset;
    final double innerBack = hitInnerBack ? _innerOffset : wantBack;
    final double rest = wantBack - innerBack;

    final double roomOuterBack = _outerOffset - config.minHeaderExtent;
    final bool hitOuterBack = rest >= roomOuterBack;
    final double outerBack = hitOuterBack ? roomOuterBack : rest;

    return ScrollAllocation(
      outerDelta: -outerBack,
      innerDelta: -innerBack,
      overscroll: -(rest - outerBack),
      outerAfter: hitOuterBack ? config.minHeaderExtent : _outerOffset - outerBack,
      innerAfter: hitInnerBack ? 0.0 : _innerOffset - innerBack,
      clampedByOuter: hitOuterBack && outerBack > 0.0,
      clampedByInner: hitInnerBack && innerBack > 0.0,
    );
  }

  /// 分配并提交，内部 offset 更新成 after 值。
  ScrollAllocation apply(double delta) {
    final ScrollAllocation result = allocate(delta);
    _outerOffset = result.outerAfter;
    _innerOffset = result.innerAfter;
    return result;
  }

  /// 松手吸附：给松手瞬间的速度 px/s，返回吸附后的 outerOffset（不提交）。
  double snapTarget({required double velocity}) {
    final double v = velocity.isNaN ? 0.0 : velocity;
    final bool byVelocity = v.abs() >= config.snapVelocity && v != 0.0;
    final bool full = byVelocity
        ? v > 0.0
        : collapseProgress >= config.snapRatio;
    return _clamp(
      full ? headerExtent : config.minHeaderExtent,
      config.minHeaderExtent,
      headerExtent,
    );
  }

  /// 提交吸附。
  void snapTo(double target) {
    _outerOffset = _clamp(target, config.minHeaderExtent, headerExtent);
  }

  /// 外部（比如点"回到顶部"）直接设定。
  void reset({double outer = 0, double inner = 0}) {
    _outerOffset = _clamp(outer, config.minHeaderExtent, headerExtent);
    _innerOffset = _clamp(inner, 0.0, innerMaxExtent);
  }

  static double _clamp(double value, double lo, double hi) {
    if (value.isNaN) return lo;
    return math.max(lo, math.min(hi, value));
  }

  static double _sanitizeInnerMax(double value) {
    if (value.isNaN || value < 0.0) return 0.0;
    return value;
  }
}
