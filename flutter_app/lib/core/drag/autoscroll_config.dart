// file: lib/core/drag/autoscroll_config.dart

/// 拖拽自动滚动的纯参数对象（无 Flutter 依赖）。
///
/// 单位约定：长度 px，速度 px/s，时间 ms。
/// 滚轮/自动滚动带宽度区间为 `[0, edgeExtent)`，即严格小于才触发。
class AutoScrollConfig {
  const AutoScrollConfig({
    this.edgeExtent = 64.0, // 边缘触发带宽度，px
    this.minVelocity = 60.0, // 刚进边缘的最小速度 px/s
    this.maxVelocity = 1400.0, // 贴死边缘的最大速度 px/s
    this.rampExponent = 2.0, // 速度曲线指数（2 = 二次缓入）
    this.staleMs = 120, // 超过这么久没收到指针更新就停
    this.maxFrameDeltaMs = 100, // 单帧 dt 上限，防后台回来一大跳
  });

  final double edgeExtent;
  final double minVelocity;
  final double maxVelocity;
  final double rampExponent;
  final int staleMs;
  final int maxFrameDeltaMs;

  static const double _defaultEdgeExtent = 64.0;
  static const double _defaultMinVelocity = 60.0;
  static const double _defaultMaxVelocity = 1400.0;
  static const double _defaultRampExponent = 2.0;
  static const int _defaultMaxFrameDeltaMs = 16;

  /// 归一化、夹紧后的安全副本：edgeExtent<=0 → 1.0；maxVelocity<minVelocity → 取 minVelocity；
  /// rampExponent<=0 → 1.0；staleMs<0 → 0；maxFrameDeltaMs<=0 → 16。任何 NaN/Inf 用默认值。
  AutoScrollConfig get sanitized {
    // edgeExtent：非有限 → 默认 64；<=0 → 1.0（保证后面分母恒 >0）
    double edge = edgeExtent;
    if (!edge.isFinite) {
      edge = _defaultEdgeExtent;
    } else if (edge <= 0.0) {
      edge = 1.0;
    }

    // minVelocity：非有限 → 默认；负数 → 0（速度大小不允许为负，方向由 zone 决定）
    double minV = minVelocity;
    if (!minV.isFinite) {
      minV = _defaultMinVelocity;
    } else if (minV < 0.0) {
      minV = 0.0;
    }

    // maxVelocity：非有限 → 默认；负数 → 0；小于 minVelocity → 抬到 minVelocity
    double maxV = maxVelocity;
    if (!maxV.isFinite) {
      maxV = _defaultMaxVelocity;
    }
    if (maxV < 0.0) {
      maxV = 0.0;
    }
    if (maxV < minV) {
      maxV = minV;
    }

    // rampExponent：非有限 → 默认；<=0 → 1.0（线性）
    double exponent = rampExponent;
    if (!exponent.isFinite) {
      exponent = _defaultRampExponent;
    } else if (exponent <= 0.0) {
      exponent = 1.0;
    }

    final int safeStale = staleMs < 0 ? 0 : staleMs;
    final int safeFrameDelta =
        maxFrameDeltaMs <= 0 ? _defaultMaxFrameDeltaMs : maxFrameDeltaMs;

    return AutoScrollConfig(
      edgeExtent: edge,
      minVelocity: minV,
      maxVelocity: maxV,
      rampExponent: exponent,
      staleMs: safeStale,
      maxFrameDeltaMs: safeFrameDelta,
    );
  }

  @override
  String toString() => 'AutoScrollConfig(edgeExtent: $edgeExtent, '
      'minVelocity: $minVelocity, maxVelocity: $maxVelocity, '
      'rampExponent: $rampExponent, staleMs: $staleMs, '
      'maxFrameDeltaMs: $maxFrameDeltaMs)';
}
