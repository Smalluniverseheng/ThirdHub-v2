// file: lib/core/media/compare_slider.dart
//
// TH-130 "前后对比"滑块求解器：一条变换、两套剪裁。
//
// 设计要点（为什么这么写）：
//  * 变换（scale/offsetX/offsetY）只有一份，A/B 共用；两侧的唯一差异是剪裁窗口。
//    这样拖动剖分线时两侧内容天然对齐 —— 它们本来就是同一张图的两块。
//  * 剖分位置按 BoxFit.contain 的内容矩形（去 letterbox）计算，与缩放/平移解耦：
//    线是 UI，图片在它下面移动，放大不会把线推进黑边。
//  * 全部手写 if 判 NaN（`!(x > 0)` 形式），不使用 num.clamp —— clamp 会透传 NaN。
//  * 仅依赖 dart:math，不引 Flutter / dart:io，可在纯 Dart 环境单测。

import 'dart:math' as math;

/// 命中目标。手势归属优先于几何（见 [CompareResult.hitTargetAt]）。
enum CompareHitTarget { line, imageA, imageB, none }

/// 剖分线两侧的半区。
enum CompareSliderSide { left, right }

/// 某个 pointerId 当前持有的角色：拖线 / 平移图片。
enum CompareDragRole { line, image }

/// 不可变尺寸。非有限或 <= 0 视为无效（该侧不可渲染）。
class CompareSize {
  const CompareSize(this.width, this.height);

  /// 无效尺寸占位。
  static const CompareSize empty = CompareSize(0, 0);

  final double width;
  final double height;

  /// NaN 会让 `width > 0` 为 false，因此这里天然拦掉非有限值。
  bool get isValid => width > 0 && height > 0 && width.isFinite && height.isFinite;

  double get aspectRatio => height > 0 ? width / height : 0.0;

  @override
  String toString() => 'CompareSize($width x $height)';
}

/// 不可变矩形（替代 Flutter 的 Rect，避免给纯 Dart 层引入 UI 依赖）。
class CompareRect {
  const CompareRect(this.left, this.top, this.right, this.bottom);

  /// 空矩形占位。
  static const CompareRect empty = CompareRect(0, 0, 0, 0);

  final double left;
  final double top;
  final double right;
  final double bottom;

  double get width => right - left;
  double get height => bottom - top;

  double get centerX => (left + right) / 2;
  double get centerY => (top + bottom) / 2;

  /// `!(w > 0)` 同时拦掉 0、负宽与 NaN —— 不写 `w <= 0`，因为 NaN 两边都 false。
  bool get isEmpty => !(width > 0) || !(height > 0);
  bool get isNotEmpty => !isEmpty;

  bool contains(double x, double y) => x >= left && x <= right && y >= top && y <= bottom;

  /// 交集。无交集时返回 [empty]，不返回"负宽矩形"。
  CompareRect intersect(CompareRect other) {
    final double l = left > other.left ? left : other.left;
    final double t = top > other.top ? top : other.top;
    final double r = right < other.right ? right : other.right;
    final double b = bottom < other.bottom ? bottom : other.bottom;
    if (!(r > l) || !(b > t)) {
      return empty;
    }
    return CompareRect(l, t, r, b);
  }

  CompareRect translate(double dx, double dy) =>
      CompareRect(left + dx, top + dy, right + dx, bottom + dy);

  @override
  String toString() => 'CompareRect($left, $top, $right, $bottom)';
}

/// 内容归一化坐标（0..1，可越界）。锚点不变性用它来表达和校验。
class ComparePoint {
  const ComparePoint(this.x, this.y);

  final double x;
  final double y;

  @override
  String toString() => 'ComparePoint($x, $y)';
}

/// 一侧的剪裁窗口。
///
/// [clip] 是视口坐标系下的裁剪矩形（供 ClipRect 直接使用），宽度之和必须覆盖整个视口；
/// [visible] 是 `clip ∩ 变换后内容矩形`，即"这一侧实际能看到的图像面积"。
///
/// 为什么要两个字段：规则要求 `fraction == 0/1` 时被挤掉的一侧 `isEmpty == true`，
/// 同时要求两窗口的 `clip` 并集覆盖 `[0, width]`。有 letterbox 时（例如竖图放进横视口）
/// 视口被切成 `[0, 100]` + `[100, 800]` 两段仍然"并集覆盖"，但左段里根本没有图像 ——
/// 单看宽度得不出"空"的结论，必须看 [visible]。
class CompareWindow {
  const CompareWindow({required this.clip, required this.visible});

  /// 两侧皆空的占位。
  static const CompareWindow empty =
      CompareWindow(clip: CompareRect.empty, visible: CompareRect.empty);

  final CompareRect clip;

  /// 实际可见的图像区域；该侧不可渲染时为 [CompareRect.empty]。
  final CompareRect visible;

  double get left => clip.left;
  double get right => clip.right;
  double get top => clip.top;
  double get bottom => clip.bottom;

  bool get isEmpty => visible.isEmpty;
  bool get isNotEmpty => !isEmpty;

  @override
  String toString() => 'CompareWindow(clip: $clip, visible: $visible)';
}

/// 仪表计数器。不可变几何之外的唯一可变状态，被状态对象共享持有。
class CompareSliderStats {
  int hitTests = 0;
  int lineHits = 0;
  int imageAHits = 0;
  int imageBHits = 0;
  int outsideHits = 0;

  int zoomCalls = 0;
  int zoomApplied = 0;
  int zoomClamped = 0;

  /// 规则 12①：命中总数恒等于四个分桶之和。
  bool get hitTestIdentityHolds =>
      hitTests == lineHits + imageAHits + imageBHits + outsideHits;

  /// 规则 12②：入参越界算 clamped，但依然应用，两者互斥不重叠。
  bool get zoomIdentityHolds => zoomCalls == zoomApplied + zoomClamped;

  void reset() {
    hitTests = 0;
    lineHits = 0;
    imageAHits = 0;
    imageBHits = 0;
    outsideHits = 0;
    zoomCalls = 0;
    zoomApplied = 0;
    zoomClamped = 0;
  }

  /// 快照，便于断言"某段操作没有新增计数"。
  CompareSliderStats copy() => CompareSliderStats()
    ..hitTests = hitTests
    ..lineHits = lineHits
    ..imageAHits = imageAHits
    ..imageBHits = imageBHits
    ..outsideHits = outsideHits
    ..zoomCalls = zoomCalls
    ..zoomApplied = zoomApplied
    ..zoomClamped = zoomClamped;

  @override
  String toString() => 'CompareSliderStats(hit=$hitTests, line=$lineHits, '
      'a=$imageAHits, b=$imageBHits, out=$outsideHits, '
      'zoom=$zoomCalls/$zoomApplied+$zoomClamped)';
}

/// 输入配置（不可变）。所有非法值都在 getter 里兜底，而不是在构造时改值 ——
/// 这样调用方传进来的原始值仍可被读取、便于排查。
class CompareSliderConfig {
  const CompareSliderConfig({
    this.imageSizeA = CompareSize.empty,
    this.imageSizeB = CompareSize.empty,
    this.viewportWidth = 0.0,
    this.viewportHeight = 0.0,
    this.minScale = 1.0,
    this.maxScale = 4.0,
    this.lineHitWidth = 24.0,
    this.doubleTapScale = 2.0,
  });

  final CompareSize imageSizeA;
  final CompareSize imageSizeB;
  final double viewportWidth;
  final double viewportHeight;
  final double minScale;
  final double maxScale;

  /// "手指宽度"而不是"线宽"：线画 2px，命中区要 24px。
  final double lineHitWidth;
  final double doubleTapScale;

  /// 规则 6：`minScale <= 0` 或非有限 → 1.0。
  double get normalizedMinScale {
    final double value = minScale;
    if (!value.isFinite || value <= 0) {
      return 1.0;
    }
    return value;
  }

  /// 规则 6：非有限 → 4.0；仍小于 minScale 时两者取 minScale（区间退化成一个点）。
  double get normalizedMaxScale {
    final double lower = normalizedMinScale;
    final double value = maxScale;
    double upper = value.isFinite ? value : 4.0;
    if (upper < lower) {
      upper = lower;
    }
    return upper;
  }

  /// 命中区半宽。`<= 0` 或非有限 → 0，此时只有精确点中剖分线才算 line。
  double get normalizedLineHitWidth =>
      lineHitWidth.isFinite && lineHitWidth > 0 ? lineHitWidth : 0.0;

  double get normalizedDoubleTapScale =>
      doubleTapScale.isFinite && doubleTapScale > 0 ? doubleTapScale : 2.0;

  CompareSliderConfig copyWith({
    CompareSize? imageSizeA,
    CompareSize? imageSizeB,
    double? viewportWidth,
    double? viewportHeight,
    double? minScale,
    double? maxScale,
    double? lineHitWidth,
    double? doubleTapScale,
  }) {
    return CompareSliderConfig(
      imageSizeA: imageSizeA ?? this.imageSizeA,
      imageSizeB: imageSizeB ?? this.imageSizeB,
      viewportWidth: viewportWidth ?? this.viewportWidth,
      viewportHeight: viewportHeight ?? this.viewportHeight,
      minScale: minScale ?? this.minScale,
      maxScale: maxScale ?? this.maxScale,
      lineHitWidth: lineHitWidth ?? this.lineHitWidth,
      doubleTapScale: doubleTapScale ?? this.doubleTapScale,
    );
  }
}

/// 求解结果（不可变）。视口非法时是 [isEmpty] == true 的退化结果，不抛异常。
class CompareResult {
  const CompareResult({
    required this.fraction,
    required this.viewportWidth,
    required this.viewportHeight,
    required this.contentRect,
    required this.transformedRect,
    required this.scale,
    required this.offsetX,
    required this.offsetY,
    required this.splitX,
    required this.windowA,
    required this.windowB,
    required this.rotationQuarterTurns,
    required this.canRenderA,
    required this.canRenderB,
    required this.imageSizeA,
    required this.imageSizeB,
    required this.minScale,
    required this.maxScale,
    required this.lineHitWidth,
    required this.doubleTapScale,
    required this.maxOffsetX,
    required this.maxOffsetY,
  });

  /// 入口净化：视口宽高非法时的结果 —— 两图窗口皆空，不抛。
  factory CompareResult.emptyViewport({
    required double fraction,
    required int rotationQuarterTurns,
    required double minScale,
    required double maxScale,
    required double lineHitWidth,
    required double doubleTapScale,
    required CompareSize imageSizeA,
    required CompareSize imageSizeB,
    double viewportWidth = 0.0,
    double viewportHeight = 0.0,
  }) {
    return CompareResult(
      fraction: fraction,
      viewportWidth: viewportWidth,
      viewportHeight: viewportHeight,
      contentRect: CompareRect.empty,
      transformedRect: CompareRect.empty,
      scale: minScale,
      offsetX: 0.0,
      offsetY: 0.0,
      splitX: 0.0,
      windowA: CompareWindow.empty,
      windowB: CompareWindow.empty,
      rotationQuarterTurns: rotationQuarterTurns,
      canRenderA: false,
      canRenderB: false,
      imageSizeA: imageSizeA,
      imageSizeB: imageSizeB,
      minScale: minScale,
      maxScale: maxScale,
      lineHitWidth: lineHitWidth,
      doubleTapScale: doubleTapScale,
      maxOffsetX: 0.0,
      maxOffsetY: 0.0,
    );
  }

  final double fraction;
  final double viewportWidth;
  final double viewportHeight;

  /// BoxFit.contain 之后、未缩放未平移的内容矩形（视口坐标，已去 letterbox）。
  final CompareRect contentRect;

  /// 应用 scale/offset 之后的图像矩形。A/B 共用这一个 —— 规则的"单一变换"。
  final CompareRect transformedRect;

  final double scale;
  final double offsetX;
  final double offsetY;

  /// 剖分线在视口坐标下的 x。只由 [fraction] 与 [contentRect] 决定，与缩放无关。
  final double splitX;

  final CompareWindow windowA;
  final CompareWindow windowB;

  final int rotationQuarterTurns;
  final bool canRenderA;
  final bool canRenderB;
  final CompareSize imageSizeA;
  final CompareSize imageSizeB;
  final double minScale;
  final double maxScale;
  final double lineHitWidth;
  final double doubleTapScale;
  final double maxOffsetX;
  final double maxOffsetY;

  /// 视口非法（宽或高 <= 0 / 非有限）。
  bool get isEmpty => !(viewportWidth > 0) || !(viewportHeight > 0);

  bool viewportContains(double x, double y) =>
      x >= 0 && x <= viewportWidth && y >= 0 && y <= viewportHeight;

  /// 规则 12③：两窗口不重叠，且（fraction 在开区间内时）并集覆盖 `[0, width]`。
  bool get windowsAlwaysDisjoint {
    if (isEmpty) {
      return true;
    }
    if (!(windowA.clip.right <= windowB.clip.left + 1e-9)) {
      return false;
    }
    if (fraction > 0 && fraction < 1) {
      final bool coversLeft = windowA.clip.left <= 1e-9;
      final bool coversRight = windowB.clip.right >= viewportWidth - 1e-9;
      final bool seamCloses = (windowB.clip.left - windowA.clip.right).abs() <= 1e-9;
      return coversLeft && coversRight && seamCloses;
    }
    return true;
  }

  /// 视口 x 落在哪一半区。越界返回 null。
  CompareSliderSide? sideOf(double x) {
    if (isEmpty || !(x >= 0) || x > viewportWidth) {
      return null;
    }
    return x < splitX ? CompareSliderSide.left : CompareSliderSide.right;
  }

  /// 内容归一化坐标：0 = 内容左/上边缘，1 = 右/下边缘，可越界（letterbox 或出界捏合）。
  ComparePoint normalizedContentPoint(double x, double y) {
    final double w = transformedRect.width;
    final double h = transformedRect.height;
    final double u = w > 0 ? (x - transformedRect.left) / w : 0.0;
    final double v = h > 0 ? (y - transformedRect.top) / h : 0.0;
    return ComparePoint(u, v);
  }

  /// 规则 7：手势归属优先于几何。
  /// ① 距剖分线 <= lineHitWidth/2 → line；② A 半区 → imageA；③ B 半区 → imageB；④ 视口外 → none。
  ///
  /// 这里把 ④ 提到最前：视口外的点不该抢到线的命中，否则在组件外面也能拖线。
  /// [pointerNearLine] 供手柄命中层使用 —— 调用方已判定"手指就在线上"时，几何不再参与。
  CompareHitTarget hitTargetAt(double x, double y, {bool pointerNearLine = false}) {
    if (isEmpty || !viewportContains(x, y)) {
      return CompareHitTarget.none;
    }
    if (pointerNearLine) {
      return CompareHitTarget.line;
    }
    final double half = lineHitWidth > 0 ? lineHitWidth / 2 : 0.0;
    final double dx = (x - splitX).abs();
    // half == 0 时退化为"必须精确点中"，<= 保证 x == splitX 仍然命中。
    if (dx <= half) {
      return CompareHitTarget.line;
    }
    return x < splitX ? CompareHitTarget.imageA : CompareHitTarget.imageB;
  }

  @override
  String toString() => 'CompareResult(fraction: $fraction, splitX: $splitX, '
      'scale: $scale, offset: ($offsetX, $offsetY), '
      'content: $contentRect, A: $windowA, B: $windowB, '
      'turns: $rotationQuarterTurns)';
}

/// 规则 1 / 4 的入口净化：非有限 → 0.5（不是 0，0 会把整张 A 挤没），再夹到 `[0, 1]`。
double sanitizeCompareFraction(double value) {
  if (!value.isFinite) {
    return 0.5;
  }
  if (value < 0) {
    return 0.0;
  }
  if (value > 1) {
    return 1.0;
  }
  return value;
}

/// 纯函数求解器：所有修改都返回新状态，几何量全部可复算。
///
/// 唯一的可变对象是共享的 [stats]（仪表），因为它记录的是"发生过什么"，
/// 让事件流式计数器跟着状态一起复制会掩盖漏计。
class CompareSliderState {
  CompareSliderState._({
    required this.config,
    required this.fraction,
    required this.scale,
    required this.offsetX,
    required this.offsetY,
    required this.rotationQuarterTurns,
    required Map<int, CompareDragSession> drags,
    required this.stats,
  }) : _drags = Map<int, CompareDragSession>.unmodifiable(drags);

  /// 构造入口：fraction 在这里就被净化，后续所有分支拿到的都是有限值。
  factory CompareSliderState({
    CompareSliderConfig config = const CompareSliderConfig(),
    double fraction = 0.5,
    double scale = 1.0,
    double offsetX = 0.0,
    double offsetY = 0.0,
    int rotationQuarterTurns = 0,
    CompareSliderStats? stats,
  }) {
    final double minScale = config.normalizedMinScale;
    final double maxScale = config.normalizedMaxScale;
    final double startScale = _clampScale(scale, minScale, maxScale);
    return CompareSliderState._(
      config: config,
      fraction: sanitizeCompareFraction(fraction),
      scale: startScale,
      offsetX: startScale > minScale ? offsetX : 0.0,
      offsetY: startScale > minScale ? offsetY : 0.0,
      rotationQuarterTurns: _normalizeTurns(rotationQuarterTurns),
      drags: const <int, CompareDragSession>{},
      stats: stats ?? CompareSliderStats(),
    );
  }

  final CompareSliderConfig config;
  final double fraction;
  final double scale;
  final double offsetX;
  final double offsetY;
  final int rotationQuarterTurns;
  final CompareSliderStats stats;

  final Map<int, CompareDragSession> _drags;

  /// 当前每个 pointerId 的角色（只读视图）。
  Map<int, CompareDragRole> get dragRoles => <int, CompareDragRole>{
        for (final MapEntry<int, CompareDragSession> entry in _drags.entries)
          entry.key: entry.value.role,
      };

  static int _normalizeTurns(int turns) {
    final int mod = turns % 4;
    return mod < 0 ? mod + 4 : mod;
  }

  /// 规则 10：旋转 90°/270° 时视口宽高互换。存的是"圈数"，宽高由此派生 ——
  /// 这样旋转是可逆的，不会因为反复交换而丢精度。
  double get effectiveViewportWidth =>
      rotationQuarterTurns.isEven ? config.viewportWidth : config.viewportHeight;

  double get effectiveViewportHeight =>
      rotationQuarterTurns.isEven ? config.viewportHeight : config.viewportWidth;

  CompareSize get _referenceImageSize {
    if (config.imageSizeA.isValid) {
      return config.imageSizeA;
    }
    if (config.imageSizeB.isValid) {
      return config.imageSizeB;
    }
    return CompareSize.empty;
  }

  /// 规则 3：BoxFit.contain —— 等比放大到刚好放进视口，居中。
  CompareRect get contentRect {
    final double w = effectiveViewportWidth;
    final double h = effectiveViewportHeight;
    final CompareSize size = _referenceImageSize;
    if (!size.isValid || !(w > 0) || !(h > 0)) {
      return CompareRect.empty;
    }
    final double fit = math.min(w / size.width, h / size.height);
    final double contentWidth = size.width * fit;
    final double contentHeight = size.height * fit;
    final double left = (w - contentWidth) / 2;
    final double top = (h - contentHeight) / 2;
    return CompareRect(left, top, left + contentWidth, top + contentHeight);
  }

  CompareResult resolve() {
    final double viewportWidth = effectiveViewportWidth;
    final double viewportHeight = effectiveViewportHeight;
    final double minScale = config.normalizedMinScale;
    final double maxScale = config.normalizedMaxScale;

    // 规则 1：视口非法 → 退化结果，不抛。
    if (!(viewportWidth > 0) || !(viewportHeight > 0)) {
      return CompareResult.emptyViewport(
        fraction: fraction,
        rotationQuarterTurns: rotationQuarterTurns,
        minScale: minScale,
        maxScale: maxScale,
        lineHitWidth: config.normalizedLineHitWidth,
        doubleTapScale: config.normalizedDoubleTapScale,
        imageSizeA: config.imageSizeA,
        imageSizeB: config.imageSizeB,
        viewportWidth: viewportWidth,
        viewportHeight: viewportHeight,
      );
    }

    // 规则 1：任一侧尺寸非法 → 该侧不可渲染，另一侧照常。
    final bool canRenderA = config.imageSizeA.isValid;
    final bool canRenderB = config.imageSizeB.isValid;

    final CompareRect content = contentRect;
    final double resolvedScale = _clampScale(scale, minScale, maxScale);

    final double limitX = _offsetLimit(content.width, resolvedScale, viewportWidth);
    final double limitY = _offsetLimit(content.height, resolvedScale, viewportHeight);
    double resolvedOffsetX = _clampOffset(offsetX, limitX);
    double resolvedOffsetY = _clampOffset(offsetY, limitY);

    // 规则 11：缩放 <= minScale（内容不比视口大）时 offset 直接归零，不做区间夹取，
    // 避免在 0 附近来回夹导致抖动。
    if (!(resolvedScale > minScale)) {
      resolvedOffsetX = 0.0;
      resolvedOffsetY = 0.0;
    }

    final double scaledWidth = content.width * resolvedScale;
    final double scaledHeight = content.height * resolvedScale;
    final double tx = content.centerX - scaledWidth / 2 + resolvedOffsetX;
    final double ty = content.centerY - scaledHeight / 2 + resolvedOffsetY;
    final CompareRect transformed =
        content.isEmpty ? CompareRect.empty : CompareRect(tx, ty, tx + scaledWidth, ty + scaledHeight);

    // 规则 3 / 4：先在内容矩形上定位，再夹到视口内（夹取后才是拆窗口的依据）。
    final double rawSplit = content.isEmpty ? 0.0 : content.left + fraction * content.width;
    final double splitX = _clampToRange(rawSplit, 0.0, viewportWidth);

    // 规则 2：同一份变换，两套剪裁。clip 覆盖整个视口宽度，visible 才是"看得到的图像"。
    final CompareRect clipA = CompareRect(0.0, 0.0, splitX, viewportHeight);
    final CompareRect clipB = CompareRect(splitX, 0.0, viewportWidth, viewportHeight);

    return CompareResult(
      fraction: fraction,
      viewportWidth: viewportWidth,
      viewportHeight: viewportHeight,
      contentRect: content,
      transformedRect: transformed,
      scale: resolvedScale,
      offsetX: resolvedOffsetX,
      offsetY: resolvedOffsetY,
      splitX: splitX,
      windowA: CompareWindow(
        clip: clipA,
        visible: canRenderA ? clipA.intersect(transformed) : CompareRect.empty,
      ),
      windowB: CompareWindow(
        clip: clipB,
        visible: canRenderB ? clipB.intersect(transformed) : CompareRect.empty,
      ),
      rotationQuarterTurns: rotationQuarterTurns,
      canRenderA: canRenderA,
      canRenderB: canRenderB,
      imageSizeA: config.imageSizeA,
      imageSizeB: config.imageSizeB,
      minScale: minScale,
      maxScale: maxScale,
      lineHitWidth: config.normalizedLineHitWidth,
      doubleTapScale: config.normalizedDoubleTapScale,
      maxOffsetX: limitX,
      maxOffsetY: limitY,
    );
  }

  // ---------------------------------------------------------------- 事件入口

  /// 规则 7：命中查询。计数与判定分离，判定本身是 [CompareResult.hitTargetAt]。
  CompareHitTarget hitTest(double x, double y, {bool pointerNearLine = false}) {
    final CompareResult result = resolve();
    final CompareHitTarget target =
        result.hitTargetAt(x, y, pointerNearLine: pointerNearLine);
    _countHit(target);
    return target;
  }

  /// 规则 8：按下即定角色。判定为 line 后，该 pointerId 后续的 move 一律当拖线。
  CompareSliderState beginDrag(int pointerId, double x, double y) {
    final CompareResult result = resolve();
    if (result.isEmpty) {
      _countHit(CompareHitTarget.none);
      return this;
    }
    final CompareHitTarget target = result.hitTargetAt(x, y);
    _countHit(target);
    if (target == CompareHitTarget.none) {
      return this;
    }
    final CompareDragRole role =
        target == CompareHitTarget.line ? CompareDragRole.line : CompareDragRole.image;
    final Map<int, CompareDragSession> next =
        Map<int, CompareDragSession>.of(_drags);
    next[pointerId] = CompareDragSession(role: role, lastX: x, lastY: y);
    return _copy(drags: next);
  }

  /// 规则 8：move 不重新 hitTest —— 两根手指各持角色，一根拖线一根平移互不干扰。
  CompareSliderState moveDrag(int pointerId, double x, double y) {
    final CompareDragSession? session = _drags[pointerId];
    if (session == null) {
      return this;
    }
    final Map<int, CompareDragSession> next =
        Map<int, CompareDragSession>.of(_drags);
    next[pointerId] = CompareDragSession(role: session.role, lastX: x, lastY: y);

    if (session.role == CompareDragRole.line) {
      final CompareRect content = contentRect;
      if (content.width > 0) {
        final double raw = (x - content.left) / content.width;
        return _copy(fraction: sanitizeCompareFraction(raw), drags: next);
      }
      return _copy(drags: next);
    }

    final double dx = x - session.lastX;
    final double dy = y - session.lastY;
    if (dx == 0.0 && dy == 0.0) {
      return _copy(drags: next);
    }
    final double limitX = _offsetLimit(contentRect.width, scale, effectiveViewportWidth);
    final double limitY = _offsetLimit(contentRect.height, scale, effectiveViewportHeight);
    if (!(scale > config.normalizedMinScale)) {
      // 未放大时不允许平移：offset 唯一合法值是 0，否则会露出空白。
      return _copy(drags: next);
    }
    return _copy(
      offsetX: _clampOffset(offsetX + dx, limitX),
      offsetY: _clampOffset(offsetY + dy, limitY),
      drags: next,
    );
  }

  CompareSliderState endDrag(int pointerId) {
    if (!_drags.containsKey(pointerId)) {
      return this;
    }
    final Map<int, CompareDragSession> next =
        Map<int, CompareDragSession>.of(_drags)..remove(pointerId);
    return _copy(drags: next);
  }

  /// 规则 5：以手指为锚点缩放 —— 该点在内容坐标下的位置保持不变。
  ///
  /// 因为只有一份变换，A 侧与 B 侧解析出来的是同一个内容坐标；同一点切入两次，
  /// 计算结果逐位相同（同一条算术路径，没有额外累加）。
  CompareSliderState zoomAt(double pointerX, double pointerY, double newScale) {
    stats.zoomCalls += 1;
    final double minScale = config.normalizedMinScale;
    final double maxScale = config.normalizedMaxScale;

    // 非有限的 newScale 无处夹取，按"入参无效"记一笔 clamped 且不改状态。
    if (!newScale.isFinite) {
      stats.zoomClamped += 1;
      return this;
    }

    // 规则 5：先夹 newScale，再算 offset。顺序反了会先按越界比例算出一个
    // 远大于合法范围的偏移，再被夹回来时锚点已经漂了。
    final bool outOfRange = newScale < minScale || newScale > maxScale;
    if (outOfRange) {
      stats.zoomClamped += 1;
    } else {
      stats.zoomApplied += 1;
    }
    final double target = outOfRange ? _clampScale(newScale, minScale, maxScale) : newScale;

    final CompareResult current = resolve();
    if (current.isEmpty || current.contentRect.isEmpty) {
      return this;
    }

    final double anchorX = pointerX.isFinite ? pointerX : current.viewportWidth / 2;
    final double anchorY = pointerY.isFinite ? pointerY : current.viewportHeight / 2;

    final ComparePoint anchor = current.normalizedContentPoint(anchorX, anchorY);
    final double scaledWidth = current.contentRect.width * target;
    final double scaledHeight = current.contentRect.height * target;

    // 让 anchor 在变换后仍落在 (anchorX, anchorY)：
    //   left' = center.x - w/2 + offsetX, anchorX = left' + u * w
    double nextOffsetX = anchorX - (current.contentRect.centerX - scaledWidth / 2) -
        anchor.x * scaledWidth;
    double nextOffsetY = anchorY - (current.contentRect.centerY - scaledHeight / 2) -
        anchor.y * scaledHeight;

    if (!(target > minScale)) {
      // 规则 11：回到最小缩放即归零，锚点不再参与，避免残留微小偏移。
      nextOffsetX = 0.0;
      nextOffsetY = 0.0;
    } else {
      nextOffsetX = _clampOffset(
          nextOffsetX, _offsetLimit(current.contentRect.width, target, current.viewportWidth));
      nextOffsetY = _clampOffset(
          nextOffsetY, _offsetLimit(current.contentRect.height, target, current.viewportHeight));
    }

    return _copy(scale: target, offsetX: nextOffsetX, offsetY: nextOffsetY);
  }

  /// 规则 9：双击按侧分派，但两侧共用一份变换，所以落地的 scale/offset 是同一个值。
  CompareSliderState doubleTapAt(double x, double y) {
    final CompareResult current = resolve();
    if (current.isEmpty || !current.viewportContains(x, y)) {
      return this;
    }
    final CompareSliderSide? side = current.sideOf(x);
    if (side == null) {
      return this;
    }
    final double targetScale = _clampScale(
      config.normalizedDoubleTapScale,
      config.normalizedMinScale,
      config.normalizedMaxScale,
    );
    // 已在双击目标尺度上再双击 → 复位（不是"继续放大到 4x"）。
    if ((scale - targetScale).abs() <= 1e-9) {
      return reset();
    }
    // 按侧分派：锚点先被约束到该半区自己的窗口里（点在该半区内时等于原点，
    // 点在缝合线上时不会跑去另一侧）。两侧共用同一份变换，所以 A/B 走的是
    // 同一条算术路径 —— 落地的 scale/offset 必然是同一个值。
    final CompareRect window =
        side == CompareSliderSide.left ? current.windowA.clip : current.windowB.clip;
    final double anchorX = _clampToRange(x, window.left, window.right);
    final double anchorY = _clampToRange(y, window.top, window.bottom);
    return zoomAt(anchorX, anchorY, targetScale);
  }

  /// 规则 10：旋转 90°。fraction 原样保留（0.3 转完还是 0.3），contentRect 按新视口重算，
  /// offset 必须重新夹 —— 视口换了，旧的合法范围可能已经越界。
  CompareSliderState rotateQuarterTurn() {
    final CompareSliderState rotated = _copy(turns: _normalizeTurns(rotationQuarterTurns + 1));
    return rotated._withClampedOffsets();
  }

  /// 复位：回到 minScale 且 offset 归零，剖分位置不动。
  CompareSliderState reset() => _copy(scale: config.normalizedMinScale, offsetX: 0.0, offsetY: 0.0);

  CompareSliderState withFraction(double value) =>
      _copy(fraction: sanitizeCompareFraction(value));

  CompareSliderState withConfig(CompareSliderConfig value) {
    final CompareSliderState next = _copy(config: value);
    return next._withClampedOffsets();
  }

  CompareSliderState withViewport(double width, double height) {
    final CompareSliderState next = _copy(
      config: config.copyWith(viewportWidth: width, viewportHeight: height),
    );
    return next._withClampedOffsets();
  }

  CompareSliderState withFreshStats() {
    return _copy(stats: CompareSliderStats());
  }

  // ---------------------------------------------------------------- 内部工具

  void _countHit(CompareHitTarget target) {
    stats.hitTests += 1;
    switch (target) {
      case CompareHitTarget.line:
        stats.lineHits += 1;
        break;
      case CompareHitTarget.imageA:
        stats.imageAHits += 1;
        break;
      case CompareHitTarget.imageB:
        stats.imageBHits += 1;
        break;
      case CompareHitTarget.none:
        stats.outsideHits += 1;
        break;
    }
  }

  CompareSliderState _withClampedOffsets() {
    final double limitX = _offsetLimit(contentRect.width, scale, effectiveViewportWidth);
    final double limitY = _offsetLimit(contentRect.height, scale, effectiveViewportHeight);
    double nx = _clampOffset(offsetX, limitX);
    double ny = _clampOffset(offsetY, limitY);
    if (!(scale > config.normalizedMinScale)) {
      nx = 0.0;
      ny = 0.0;
    }
    if (nx == offsetX && ny == offsetY) {
      return this;
    }
    return _copy(offsetX: nx, offsetY: ny);
  }

  CompareSliderState _copy({
    CompareSliderConfig? config,
    double? fraction,
    double? scale,
    double? offsetX,
    double? offsetY,
    int? turns,
    Map<int, CompareDragSession>? drags,
    CompareSliderStats? stats,
  }) {
    return CompareSliderState._(
      config: config ?? this.config,
      fraction: fraction ?? this.fraction,
      scale: scale ?? this.scale,
      offsetX: offsetX ?? this.offsetX,
      offsetY: offsetY ?? this.offsetY,
      rotationQuarterTurns: turns ?? rotationQuarterTurns,
      drags: drags ?? _drags,
      stats: stats ?? this.stats,
    );
  }

  @override
  String toString() => 'CompareSliderState(fraction: $fraction, scale: $scale, '
      'offset: ($offsetX, $offsetY), turns: $rotationQuarterTurns)';
}

/// 单个 pointerId 的拖拽现场。记录的 last 位置用于图片平移的增量。
class CompareDragSession {
  const CompareDragSession({
    required this.role,
    required this.lastX,
    required this.lastY,
  });

  final CompareDragRole role;
  final double lastX;
  final double lastY;

  @override
  String toString() => 'CompareDragSession($role, $lastX, $lastY)';
}

double _clampScale(double value, double minScale, double maxScale) {
  if (!value.isFinite) {
    return minScale;
  }
  if (value < minScale) {
    return minScale;
  }
  if (value > maxScale) {
    return maxScale;
  }
  return value;
}

/// 不露出空白的前提下，offset 的最大绝对值。
double _offsetLimit(double contentExtent, double scale, double viewportExtent) {
  final double scaled = contentExtent * scale;
  final double limit = (scaled - viewportExtent) / 2;
  return limit > 0 ? limit : 0.0;
}

double _clampOffset(double value, double limit) {
  if (!(limit > 0)) {
    return 0.0;
  }
  if (value.isNaN) {
    return 0.0;
  }
  if (value < -limit) {
    return -limit;
  }
  if (value > limit) {
    return limit;
  }
  return value;
}

double _clampToRange(double value, double lower, double upper) {
  if (value.isNaN) {
    return lower;
  }
  if (value < lower) {
    return lower;
  }
  if (value > upper) {
    return upper;
  }
  return value;
}
