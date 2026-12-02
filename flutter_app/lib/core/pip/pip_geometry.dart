// file: lib/core/pip/pip_geometry.dart

/// 画中画几何值对象。
///
/// 刻意不复用 `dart:ui` 的 `Size`/`Rect`/`Offset`：求解器只依赖 `dart:core`，
/// 才能在无 Flutter 绑定的纯 Dart 环境里跑（也避免无意引入渲染层依赖）。
class PipSize {
  const PipSize(this.width, this.height);

  final double width;
  final double height;

  @override
  String toString() => 'PipSize($width x $height)';
}

/// 系统栏 / 刘海 / 手势区等安全内边距。单位 px，左上原点，y 向下。
class PipInsets {
  const PipInsets({
    this.top = 0.0,
    this.bottom = 0.0,
    this.left = 0.0,
    this.right = 0.0,
  });

  final double top;
  final double bottom;
  final double left;
  final double right;

  @override
  String toString() =>
      'PipInsets(t: $top, b: $bottom, l: $left, r: $right)';
}

/// 求解结果矩形。[right]/[bottom]/[centerX]/[centerY] 一律现算，
/// 不缓存：任何一次 left/width 变化都不会留下过期派生值。
class PipRect {
  const PipRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.ratio,
    required this.ratioMode,
    required this.snappedTo,
    required this.clampedBy,
  });

  final double left;
  final double top;
  final double width;
  final double height;

  /// 实际生效比例（宽 / 高）；free 模式下为 width / height。
  final double ratio;

  /// '16:9' / '9:16' / '4:3' / '3:4' / 'free'。
  final String ratioMode;

  /// 'left' / 'right' / 'top' / 'bottom' / null。
  final String? snappedTo;

  /// 'none' / 'area' / 'minEdge' / 'safeArea' / 'no-space'。
  final String clampedBy;

  double get right => left + width;

  double get bottom => top + height;

  double get centerX => left + width / 2.0;

  double get centerY => top + height / 2.0;

  PipRect copyWith({
    double? left,
    double? top,
    double? width,
    double? height,
    double? ratio,
    String? ratioMode,
    String? snappedTo,
    String? clampedBy,
  }) {
    return PipRect(
      left: left ?? this.left,
      top: top ?? this.top,
      width: width ?? this.width,
      height: height ?? this.height,
      ratio: ratio ?? this.ratio,
      ratioMode: ratioMode ?? this.ratioMode,
      snappedTo: snappedTo ?? this.snappedTo,
      clampedBy: clampedBy ?? this.clampedBy,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is PipRect &&
        other.left == left &&
        other.top == top &&
        other.width == width &&
        other.height == height &&
        other.ratio == ratio &&
        other.ratioMode == ratioMode &&
        other.snappedTo == snappedTo &&
        other.clampedBy == clampedBy;
  }

  @override
  int get hashCode => Object.hash(
        left,
        top,
        width,
        height,
        ratio,
        ratioMode,
        snappedTo,
        clampedBy,
      );

  @override
  String toString() => 'PipRect(l: $left, t: $top, w: $width, h: $height, '
      'ratio: $ratio, mode: $ratioMode, snapped: $snappedTo, '
      'clampedBy: $clampedBy)';
}
