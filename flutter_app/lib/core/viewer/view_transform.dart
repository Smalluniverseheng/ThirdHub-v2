// file: lib/core/viewer/view_transform.dart

// 纯数学层：只依赖 dart:math / dart:core，可脱离 RenderBox 单测。
// 单位约定：translation 与 Vec2 一律是「屏幕像素」；唯一换成内容坐标的地方是
// flingDistance 的返回值（内部除以 scale）。
import 'dart:math' as math;

/// 二维向量。单位由调用方保证（本文件内一律是屏幕像素）。
class Vec2 {
  const Vec2(this.x, this.y);

  final double x;
  final double y;

  static const Vec2 zero = Vec2(0.0, 0.0);

  /// 浮点比较容差：需求规定 1e-9。
  static const double epsilon = 1e-9;

  Vec2 operator +(Vec2 other) => Vec2(x + other.x, y + other.y);

  Vec2 operator -(Vec2 other) => Vec2(x - other.x, y - other.y);

  Vec2 operator *(double factor) => Vec2(x * factor, y * factor);

  bool closeTo(Vec2 other, [double tolerance = Vec2.epsilon]) =>
      (x - other.x).abs() <= tolerance && (y - other.y).abs() <= tolerance;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is Vec2 && closeTo(other));

  // 注意：== 用的是 epsilon 近似，hashCode 只能量化到 1e-6 桶。
  // 两个仅差 1e-9、恰好跨在桶边界上的值可能 hash 不同 —— Set/Map 只会在
  // 「桶边界 + 亚 1e-9 差异」这种极端情况下漏匹配，不影响本模块的数学正确性。
  @override
  int get hashCode => Object.hash(_quantize(x), _quantize(y));

  static int _quantize(double v) => v.isFinite ? (v * 1e6).round() : v.hashCode;

  @override
  String toString() => 'Vec2($x, $y)';
}

/// 视口与内容（未缩放的原始尺寸）的数值抽象。
class ViewerBounds {
  const ViewerBounds({
    required this.viewportWidth,
    required this.viewportHeight,
    required this.contentWidth,
    required this.contentHeight,
  });

  final double viewportWidth;
  final double viewportHeight;

  /// 内容在 scale = 1 时的尺寸。
  final double contentWidth;
  final double contentHeight;

  Vec2 get viewportSize => Vec2(viewportWidth, viewportHeight);

  Vec2 get contentSize => Vec2(contentWidth, contentHeight);

  ViewerBounds copyWith({
    double? viewportWidth,
    double? viewportHeight,
    double? contentWidth,
    double? contentHeight,
  }) {
    return ViewerBounds(
      viewportWidth: viewportWidth ?? this.viewportWidth,
      viewportHeight: viewportHeight ?? this.viewportHeight,
      contentWidth: contentWidth ?? this.contentWidth,
      contentHeight: contentHeight ?? this.contentHeight,
    );
  }

  @override
  String toString() =>
      'ViewerBounds(viewport: $viewportWidth x $viewportHeight, '
      'content: $contentWidth x $contentHeight)';
}

/// 一次变换：内容按 [scale] 缩放后整体平移 [translation]（屏幕像素）。
class ViewTransform {
  const ViewTransform({required this.scale, required this.translation});

  final double scale;
  final Vec2 translation;

  static const ViewTransform identity =
      ViewTransform(scale: 1.0, translation: Vec2.zero);

  /// 视口点 -> 内容点（内容坐标，未缩放）。
  Vec2 contentPointAt(Vec2 viewportPoint) =>
      ViewerMath.contentPointAt(t: this, viewportPoint: viewportPoint);

  ViewTransform copyWith({double? scale, Vec2? translation}) => ViewTransform(
        scale: scale ?? this.scale,
        translation: translation ?? this.translation,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ViewTransform &&
          (scale - other.scale).abs() <= Vec2.epsilon &&
          translation == other.translation);

  @override
  int get hashCode => Object.hash(_quantize(scale), translation);

  static int _quantize(double v) => v.isFinite ? (v * 1e6).round() : v.hashCode;

  @override
  String toString() => 'ViewTransform(scale: $scale, translation: $translation)';
}

/// 全部是无状态静态函数：同样输入必然同样输出（幂等），不读任何全局量。
class ViewerMath {
  ViewerMath._();

  /// scale 的退化阈值，避免除零。
  static const double _scaleEpsilon = 1e-12;

  /// 把 scale 钳到 [minScale, maxScale]（闭区间，两端可达）。
  static double clampScale(double scale, double minScale, double maxScale) {
    final double lo = math.min(minScale, maxScale);
    final double hi = math.max(minScale, maxScale);
    if (scale.isNaN) return lo;
    if (scale < lo) return lo;
    if (scale > hi) return hi;
    return scale;
  }

  /// 视口点反算内容点：c = (focal - translation) / scale。
  static Vec2 contentPointAt({
    required ViewTransform t,
    required Vec2 viewportPoint,
  }) {
    final double s = _safeScale(t.scale);
    return Vec2(
      (viewportPoint.x - t.translation.x) / s,
      (viewportPoint.y - t.translation.y) / s,
    );
  }

  /// 先把 scale 钳到 [minScale, maxScale]（闭区间），再按轴钳 translation。
  ///
  /// 单轴规则：
  /// - scale <= 1：内容不放大，该轴居中，tx = (viewport - content * scale) / 2；
  /// - scale > 1 且 content * scale <= viewport：该轴已被内容铺满不足，只能居中；
  /// - scale > 1 且 content * scale > viewport：tx ∈ [viewport - content*scale, 0]
  ///   （闭区间，两端都允许：0 = 左/上贴边，viewport - content*scale = 右/下贴边）。
  static ViewTransform clamp({
    required ViewTransform t,
    required ViewerBounds b,
    required double minScale,
    required double maxScale,
  }) {
    final double scale = clampScale(t.scale, minScale, maxScale);
    final double scaledContentWidth = b.contentWidth * scale;
    final double scaledContentHeight = b.contentHeight * scale;
    final double tx = _clampAxis(
      viewportExtent: b.viewportWidth,
      scaledContentExtent: scaledContentWidth,
      scale: scale,
      translation: _finiteOr(t.translation.x, 0.0),
    );
    final double ty = _clampAxis(
      viewportExtent: b.viewportHeight,
      scaledContentExtent: scaledContentHeight,
      scale: scale,
      translation: _finiteOr(t.translation.y, 0.0),
    );
    return ViewTransform(scale: scale, translation: Vec2(tx, ty));
  }

  /// 以视口坐标里的触点为锚点缩放：缩放前后触点下的内容点不动。
  ///
  /// 推导：c = (focal - translation) / scale，要求 focal = c * newScale + newT，
  /// 得 newT = focal - c * newScale。
  ///
  /// [b] 参与签名但不参与计算：内部绝不做 clamp，否则「锚点不动」这条性质
  /// 会被边界钳制污染，无法单独验证。调用方需要贴边时自己再接一次 [clamp]。
  static ViewTransform zoomAroundPoint({
    required ViewTransform t,
    required ViewerBounds b,
    required Vec2 focalViewport,
    required double targetScale,
    required double minScale,
    required double maxScale,
  }) {
    final double newScale = clampScale(targetScale, minScale, maxScale);
    final Vec2 contentPoint = contentPointAt(t: t, viewportPoint: focalViewport);
    return ViewTransform(
      scale: newScale,
      translation: Vec2(
        focalViewport.x - contentPoint.x * newScale,
        focalViewport.y - contentPoint.y * newScale,
      ),
    );
  }

  /// 双击：当前 scale < [zoomInThreshold] 时放大到 [targetScale]，否则还原到 1.0。
  ///
  /// 两条分支都必须经过 [zoomAroundPoint]，且结果必须再过一次 [clamp]，
  /// 否则放大到边角时会露出黑边（translation 越界）。
  static ViewTransform doubleTapZoom({
    required ViewTransform t,
    required ViewerBounds b,
    required Vec2 focalViewport,
    required double targetScale,
    required double minScale,
    required double maxScale,
    double zoomInThreshold = 1.01,
  }) {
    final double aim = t.scale < zoomInThreshold ? targetScale : 1.0;
    final ViewTransform zoomed = zoomAroundPoint(
      t: t,
      b: b,
      focalViewport: focalViewport,
      targetScale: aim,
      minScale: minScale,
      maxScale: maxScale,
    );
    return clamp(
      t: zoomed,
      b: b,
      minScale: minScale,
      maxScale: maxScale,
    );
  }

  /// 1 秒内的惯性滑行位移（闭式解，不逐帧积分）。
  ///
  /// 位移(屏幕像素) = v0 / k * (1 - e^(-k * 1.0))，再除以 scale 换成内容坐标：
  /// 内容坐标下的滑行距离 = 屏幕像素 / scale（放大 3 倍时同样手速只滑 1/3）。
  /// [decayPerSec] <= 0 或非有限值：返回 0（不许除零、不许 ∞/NaN）。
  static double flingDistance({
    required double velocityPxPerSec,
    required double scale,
    required double decayPerSec,
  }) {
    if (!decayPerSec.isFinite || decayPerSec <= 0.0) return 0.0;
    final double v0 =
        velocityPxPerSec.isFinite ? velocityPxPerSec : 0.0; // ±∞ 视为无速度
    final double seconds = 1.0;
    final double screenPixels =
        v0 / decayPerSec * (1.0 - math.exp(-decayPerSec * seconds));
    return screenPixels / _safeScale(scale);
  }

  /// 回弹目标：越界返回最近的边界（闭区间，端点即合法值），界内原值返回。
  ///
  /// [overshootRatio] 只用于动画控制器计算「还要回弹多少」的辅助量，
  /// 不参与、也不改变本函数的返回值 —— 保证同输入同输出。
  static double settleTranslation({
    required double translation,
    required double minTranslation,
    required double maxTranslation,
    required double overshootRatio,
  }) {
    final double lo = math.min(minTranslation, maxTranslation);
    final double hi = math.max(minTranslation, maxTranslation);
    if (translation.isNaN) return lo;
    if (translation < lo) return lo;
    if (translation > hi) return hi;
    return translation;
  }

  // --- 内部工具 ---

  static double _clampAxis({
    required double viewportExtent,
    required double scaledContentExtent,
    required double scale,
    required double translation,
  }) {
    if (scale <= 1.0 || scaledContentExtent <= viewportExtent) {
      // 居中就是唯一的对称合法位置；内容超出视口时（scale <= 1 但 content 很大）
      // 居中点 (vp - scaled)/2 也始终落在 [vp - scaled, 0] 内。
      return (viewportExtent - scaledContentExtent) / 2.0;
    }
    final double lower = viewportExtent - scaledContentExtent; // < 0
    if (translation < lower) return lower;
    if (translation > 0.0) return 0.0;
    return translation;
  }

  static double _safeScale(double scale) =>
      (!scale.isFinite || scale.abs() < _scaleEpsilon) ? 1.0 : scale;

  static double _finiteOr(double value, double fallback) =>
      value.isFinite ? value : fallback;
}
