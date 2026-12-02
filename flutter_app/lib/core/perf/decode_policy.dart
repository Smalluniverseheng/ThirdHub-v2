// file: lib/core/perf/decode_policy.dart

import 'dart:math' as math;

import 'device_tier.dart';

/// 解码策略快照（不可变）。字段全部是最终生效值，调用方不再二次换算。
class DecodePolicy {
  const DecodePolicy({
    required this.thumbEdge,
    required this.prefetchAhead,
    required this.maxConcurrentDecodes,
    required this.enableBlur,
    required this.enableAnimations,
    required this.cacheBudgetMb,
  });

  /// 缩略图长边（px），2 的幂且落在 [64, 1024]。
  final int thumbEdge;

  /// 可视区之前预取的条目数。
  final int prefetchAhead;

  /// 同时在解码的任务数上限。
  final int maxConcurrentDecodes;

  /// 是否允许高斯模糊 / backdrop 类重效果。
  final bool enableBlur;

  /// 是否允许隐式动画与转场。
  final bool enableAnimations;

  /// 图片缓存预算（MB）。
  final int cacheBudgetMb;

  @override
  String toString() => 'DecodePolicy(thumbEdge: $thumbEdge, '
      'prefetchAhead: $prefetchAhead, '
      'maxConcurrentDecodes: $maxConcurrentDecodes, '
      'enableBlur: $enableBlur, enableAnimations: $enableAnimations, '
      'cacheBudgetMb: $cacheBudgetMb)';
}

const int minThumbEdge = 64;
const int maxThumbEdge = 1024;
const int minCacheBudgetMb = 16;
const int maxCacheBudgetMb = 512;
const int maxViewportWidth = 8192;

/// 每个档位的默认 RAM（MB），仅在调用方拿不到真实 RAM 时兜底。
int baselineRamMb(DeviceTier tier) {
  switch (tier) {
    case DeviceTier.low:
      return 2048;
    case DeviceTier.mid:
      return 4096;
    case DeviceTier.high:
      return 8192;
  }
}

/// 缩略图长边。
///
/// dpr 是小数，「最小公倍数」在这里没有定义，可测的等价形式是：
/// 槽宽换算成物理像素 ceil(dpr * 槽宽)，再向上取到 2 的幂（该整数像素网格的公共倍数）。
int thumbEdgeFor({required double dpr, required int viewportWidth}) {
  final double safeDpr = (dpr.isFinite && dpr > 0) ? dpr : 1.0;
  int width = viewportWidth;
  if (width <= 0) {
    width = 1;
  }
  if (width > maxViewportWidth) {
    width = maxViewportWidth;
  }

  final double physical = safeDpr * width;
  int needed;
  if (!physical.isFinite || physical >= maxThumbEdge.toDouble()) {
    // 先判 finite 再取整，避免 toInt() 在溢出 / NaN 上炸。
    needed = maxThumbEdge;
  } else {
    needed = physical.ceil();
  }
  if (needed < 1) {
    needed = 1;
  }

  int edge = 1;
  while (edge < needed && edge < maxThumbEdge) {
    edge = edge * 2;
  }
  if (edge < minThumbEdge) {
    edge = minThumbEdge;
  }
  if (edge > maxThumbEdge) {
    edge = maxThumbEdge;
  }
  return edge;
}

/// 缓存预算 = RAM/16，下限 16MB，上限 512MB（防呆）。
int cacheBudgetMbFor(DeviceTier tier, int ramMb) {
  final int ram = ramMb > 0 ? ramMb : baselineRamMb(tier);
  final int sixteenth = math.max(0, ram ~/ 16);
  if (sixteenth < minCacheBudgetMb) {
    return minCacheBudgetMb;
  }
  if (sixteenth > maxCacheBudgetMb) {
    return maxCacheBudgetMb;
  }
  return sixteenth;
}

/// 档位 -> 策略。ramMb 省略（0）时用档位默认值推导缓存预算。
DecodePolicy policyFor(
  DeviceTier tier, {
  required double dpr,
  required int viewportWidth,
  int ramMb = 0,
}) {
  final _TierProfile profile = _profiles[tier] ?? _fallbackProfile;
  return DecodePolicy(
    thumbEdge: thumbEdgeFor(dpr: dpr, viewportWidth: viewportWidth),
    prefetchAhead: profile.prefetchAhead,
    maxConcurrentDecodes: profile.maxConcurrentDecodes,
    enableBlur: profile.enableBlur,
    enableAnimations: profile.enableAnimations,
    cacheBudgetMb: cacheBudgetMbFor(tier, ramMb),
  );
}

class _TierProfile {
  const _TierProfile({
    required this.prefetchAhead,
    required this.maxConcurrentDecodes,
    required this.enableBlur,
    required this.enableAnimations,
  });

  final int prefetchAhead;
  final int maxConcurrentDecodes;
  final bool enableBlur;
  final bool enableAnimations;
}

const _TierProfile _fallbackProfile = _TierProfile(
  prefetchAhead: 2,
  maxConcurrentDecodes: 2,
  enableBlur: false,
  enableAnimations: false,
);

const Map<DeviceTier, _TierProfile> _profiles = <DeviceTier, _TierProfile>{
  DeviceTier.low: _fallbackProfile,
  DeviceTier.mid: _TierProfile(
    prefetchAhead: 4,
    maxConcurrentDecodes: 4,
    enableBlur: false,
    enableAnimations: true,
  ),
  DeviceTier.high: _TierProfile(
    prefetchAhead: 6,
    maxConcurrentDecodes: 6,
    enableBlur: true,
    enableAnimations: true,
  ),
};
