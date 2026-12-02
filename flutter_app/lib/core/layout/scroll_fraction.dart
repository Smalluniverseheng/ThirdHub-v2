// file: lib/core/layout/scroll_fraction.dart
//
// 滚动比例 ↔ 像素偏移 的换算。纯 Dart，只依赖 dart:core / dart:math
// 以及同目录的 grid_metrics.dart。
import 'dart:math' as math;

import 'grid_metrics.dart';

/// 滚动条 thumb 的「位置比例」与「像素偏移」互转。
///
/// 核心约束：分母只能是 maxScrollExtent = contentExtent - viewportExtent。
/// 用 contentExtent 当分母，thumb 在 100% 时算出的 offset 比实际可滚距离大，
/// 一松手就被 clamp 回 maxScrollExtent —— 这就是"拖到底部反向跳一下"的根因。
class ScrollFraction {
  const ScrollFraction._();

  /// double 比较容差。任何往返断言都用它，不要用 ==。
  static const double epsilon = 0.01;

  /// 可滚动距离。内容不足一屏时就是 0（不是负数）。
  static double maxScrollExtent({
    required double contentExtent,
    required double viewportExtent,
  }) {
    final double v = contentExtent - viewportExtent;
    if (v.isNaN || v <= 0) return 0.0;
    return v;
  }

  /// offset → 0..1。maxScrollExtent <= 0 时恒返回 0。
  static double fractionOfOffset({
    required double offset,
    required double contentExtent,
    required double viewportExtent,
  }) {
    final double maxScroll = maxScrollExtent(
      contentExtent: contentExtent,
      viewportExtent: viewportExtent,
    );
    if (maxScroll <= 0) return 0.0;
    if (offset.isNaN) return 0.0;
    final double raw = offset / maxScroll;
    // 标准库的 clamp 返回 num，显式 toDouble 保持签名是 double。
    return raw.clamp(0.0, 1.0).toDouble();
  }

  /// 0..1 → offset，[fraction] 先 clamp 到 [0,1] 再乘 maxScrollExtent。
  /// 与 [fractionOfOffset] 互为逆运算。
  static double offsetOfFraction({
    required double fraction,
    required double contentExtent,
    required double viewportExtent,
  }) {
    final double maxScroll = maxScrollExtent(
      contentExtent: contentExtent,
      viewportExtent: viewportExtent,
    );
    if (maxScroll <= 0) return 0.0;
    final double f = fraction.isNaN ? 0.0 : fraction.clamp(0.0, 1.0).toDouble();
    return f * maxScroll;
  }

  /// 拖滚动条松手后应该落到第几行（返回该索引所在组的**组首**）。
  ///
  /// [viewportExtent] 是必需参数：没有视口高度就算不出 maxScrollExtent，
  /// 也就没法把 thumb 比例还原成真实 offset（只丢一个 metrics 是算不出来的）。
  static int rowForThumbDrag({
    required double fraction,
    required GridMetrics metrics,
    required double viewportExtent,
  }) {
    if (metrics.totalItemCount <= 0) return 0;
    final double offset = offsetOfFraction(
      fraction: fraction,
      contentExtent: metrics.contentExtent,
      viewportExtent: viewportExtent,
    );
    final int index = metrics.indexAtOffset(offset);
    final int group = metrics.mapper.globalToGroup(index);
    final int headOfGroup = metrics.mapper.globalIndexOfGroup(group);
    // 拖拽语义是"跳到这一屏"，落在某组中间也要对齐到组首，
    // 否则放下后 header 一半在屏幕外，用户看不出自己跳到了哪一组。
    return headOfGroup < 0 ? 0 : math.max(0, headOfGroup);
  }
}
