// file: lib/core/image/aspect_box.dart
// dart:core 由 Dart 默认导入，无需显式写 import；本文件不依赖 dart:ui / flutter / 第三方包。

/// 图片在布局阶段使用的宽高比容器（aspectRatio = 宽 / 高）。
///
/// 关键语义：同一张图的「占位阶段」和「真图阶段」必须拿到同一个 ratio，
/// 否则 Flutter 的 AspectRatio 会在真图到达时改变自身约束高度，触发整行重排。
class AspectBox {
  /// 宽 / 高，约定 > 0；构造方法公开，故方法内部仍做一次兜底校验。
  final double aspectRatio;
  final double? widthPx;
  final double? heightPx;

  const AspectBox({
    required this.aspectRatio,
    this.widthPx,
    this.heightPx,
  });

  /// 由实测宽高构造。
  ///
  /// 任一维 <= 0（以及 NaN / Infinity）时 aspectRatio 回落到 1.0，而不是抛异常：
  /// 脏数据不该炸列表——网格里一张坏图抛 FormatException 会让整页 build 失败，
  /// 静默回落到正方形最多只是这一格比例不对，用户甚至不会察觉。
  static AspectBox fromBoth({
    required double widthPx,
    required double heightPx,
  }) {
    final bool usable =
        widthPx.isFinite && heightPx.isFinite && widthPx > 0 && heightPx > 0;
    final double ratio = usable ? widthPx / heightPx : 1.0;
    return AspectBox(
      aspectRatio: ratio,
      widthPx: widthPx,
      heightPx: heightPx,
    );
  }

  /// 在槽位内等比缩放，不裁切；返回的宽高都不超过槽位。
  ///
  /// 标准库没有 Rect.contain（那是 Flutter rendering 层的能力），
  /// 这里用「满宽候选高度 vs 满高候选宽度」二选一替代：
  ///   hAtFullWidth = slotWidthPx / aspectRatio
  ///   hAtFullWidth <= maxHeightPx（闭区间，等号算满宽）→ (slotWidthPx, hAtFullWidth)
  ///   否则                                             → (maxHeightPx * aspectRatio, maxHeightPx)
  AspectBox clampForSlot({
    required double slotWidthPx,
    required double maxHeightPx,
  }) {
    if (!slotWidthPx.isFinite ||
        !maxHeightPx.isFinite ||
        slotWidthPx <= 0 ||
        maxHeightPx <= 0) {
      // 槽位本身是脏数据：返回零尺寸，不抛异常，理由同 fromBoth。
      return AspectBox(aspectRatio: aspectRatio, widthPx: 0.0, heightPx: 0.0);
    }
    // aspectRatio 来自公开构造方法，理论上可能是 0 / 负数 / NaN，这里兜底成 1.0。
    final double ratio =
        (aspectRatio.isFinite && aspectRatio > 0) ? aspectRatio : 1.0;
    final double hAtFullWidth = slotWidthPx / ratio;
    if (hAtFullWidth <= maxHeightPx) {
      return AspectBox(
        aspectRatio: ratio,
        widthPx: slotWidthPx,
        heightPx: hAtFullWidth,
      );
    }
    return AspectBox(
      aspectRatio: ratio,
      widthPx: maxHeightPx * ratio,
      heightPx: maxHeightPx,
    );
  }

  /// ratio 优先级：已声明（合法）> 实测 > 兜底。
  ///
  /// 合法定义为有限且 > 0，即开区间 (0, +INF)：
  /// NaN、0、负数、Infinity 全部视为非法，必须落到 measured。
  /// 注意 0 在开区间之外（下界不取等号），这是本轮重点边界之一。
  static double pickRatio({
    required double? declared,
    required double measured,
    required double fallback,
  }) {
    if (declared != null && _isUsableRatio(declared)) return declared;
    if (_isUsableRatio(measured)) return measured;
    return fallback;
  }

  static bool _isUsableRatio(double value) => value.isFinite && value > 0;
}
