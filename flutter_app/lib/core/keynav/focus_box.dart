// file: lib/core/keynav/focus_box.dart
import 'dart:math' as math;

/// 一个可聚焦区域的几何描述（纯几何，不依赖任何 UI 层类型）。
class FocusBox {
  const FocusBox({
    required this.id,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.focusable = true,
    this.order, // 显式顺序号：非 null 时优先于几何序，小的在前
  });

  final String id;
  final double left;
  final double top;
  final double width;
  final double height;
  final bool focusable;
  final int? order;

  /// 右边界；区域在主轴上覆盖左闭右开区间 [left, right)，单位 px。
  double get right => left + width;

  /// 下边界；区域在次轴上覆盖左闭右开区间 [top, bottom)，单位 px。
  double get bottom => top + height;

  double get centerX => left + width / 2.0;

  double get centerY => top + height / 2.0;

  double get area => width * height;

  /// 该矩形是否"看起来正常"：四个值都有限、宽高 > 0。
  bool get isSane =>
      left.isFinite &&
      top.isFinite &&
      width.isFinite &&
      height.isFinite &&
      width.compareTo(0.0) > 0 &&
      height.compareTo(0.0) > 0;

  /// 在 x 轴上的重叠长度，区间为左闭右开 [left, right)；无重叠返回 0。
  double overlapOnX(FocusBox other) {
    // 交集是 [max(left), min(right))；取 min(left) 会把"完全分离"算成重叠。
    final double lo =
        left.compareTo(other.left) >= 0 ? left : other.left;
    final double hi =
        right.compareTo(other.right) <= 0 ? right : other.right;
    final double delta = hi - lo;
    return delta.compareTo(0.0) > 0 ? delta : 0.0;
  }

  /// 在 y 轴上的重叠长度，区间为左闭右开 [top, bottom)；无重叠返回 0。
  double overlapOnY(FocusBox other) {
    final double lo = top.compareTo(other.top) >= 0 ? top : other.top;
    final double hi =
        bottom.compareTo(other.bottom) <= 0 ? bottom : other.bottom;
    final double delta = hi - lo;
    return delta.compareTo(0.0) > 0 ? delta : 0.0;
  }

  /// 中心点距离，单位 px。
  double centerDistanceTo(FocusBox other) {
    final double dx = centerX - other.centerX;
    final double dy = centerY - other.centerY;
    return math.sqrt(dx * dx + dy * dy);
  }
}
