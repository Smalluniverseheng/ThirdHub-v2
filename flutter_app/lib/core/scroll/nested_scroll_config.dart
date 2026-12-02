// file: lib/core/scroll/nested_scroll_config.dart

import 'dart:math' as math;

/// 嵌套滚动的静态配置。所有长度单位为 px。
class NestedScrollConfig {
  const NestedScrollConfig({
    this.headerExtent = 240.0,
    this.snapRatio = 0.5,
    this.snapVelocity = 400.0,
    this.minHeaderExtent = 0.0,
  });

  /// header 最大可折叠高度（= outer 的最大滚距）。
  final double headerExtent;

  /// 松手吸附：折叠进度 > 该比例弹到全折叠，否则弹回 0。
  final double snapRatio;

  /// |velocity| 超过它就不看比例，直接按方向吸。
  final double snapVelocity;

  /// header 下限（有吸顶栏时要留高）。
  final double minHeaderExtent;

  /// 归一化安全副本。
  NestedScrollConfig get sanitized {
    final double minExtent =
        (!minHeaderExtent.isFinite || minHeaderExtent < 0.0) ? 0.0 : minHeaderExtent;
    final double header = (!headerExtent.isFinite || headerExtent < minExtent)
        ? minExtent
        : headerExtent;
    final double ratio = snapRatio.isNaN
        ? 0.5
        : math.max(0.0, math.min(1.0, snapRatio));
    final double velocity = snapVelocity.isNaN ? 0.0 : snapVelocity.abs();
    return NestedScrollConfig(
      headerExtent: header,
      snapRatio: ratio,
      snapVelocity: velocity,
      minHeaderExtent: minExtent,
    );
  }
}
