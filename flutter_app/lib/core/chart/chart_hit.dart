// file: lib/core/chart/chart_hit.dart

/// 图表触摸命中与准线吸附求解器（纯 Dart 逻辑层）。
///
/// 设计约束：
/// * 所有输入（数据点、触摸点、阈值、画布矩形）都已经是**同一内容坐标系**下的
///   逻辑像素，本层不做任何缩放换算；缩放只通过 `scale` 参与阈值收缩。
/// * 不 import Flutter、不 import `dart:io`、不使用 `DateTime`、不使用 `dart:ui` 的 Rect。
/// * 全路径不抛异常，不调用 `num.clamp`（它会把 `NaN` 原样透传），夹取一律手写。
library;

/// 默认命中基准阈值（`scale <= 1` 时的逻辑像素半径）。
const double kChartHitBaseThreshold = 24.0;

/// 默认命中阈值下界（缩放再大也不会小于它）。
const double kChartHitMinThreshold = 6.0;

/// 默认标签与锚点之间的间距。
const double kChartLabelGap = 12.0;

/// 手写夹取：等价于 clamp 但不依赖 `num.clamp` 的 NaN 透传行为。
///
/// [lo] 大于 [hi] 时自动交换，保证返回值始终落在区间内且为有限数。
double _clampValue(double value, double lo, double hi) {
  double low = lo;
  double high = hi;
  if (low > high) {
    final double swap = low;
    low = high;
    high = swap;
  }
  if (!(value >= low)) {
    return low;
  }
  if (value > high) {
    return high;
  }
  return value;
}

/// 把 `desired` 夹进 `[start, end]`；当 `end < start`（容器比内容还小）时退回 `start`。
double _startWithin(double desired, double start, double end) {
  if (!(end >= start)) {
    return start;
  }
  return _clampValue(desired, start, end);
}

/// 一个数据点：内容坐标系下的 x / y，外加它在调用方原始列表里的下标。
class ChartPoint {
  /// 创建数据点。[sourceIndex] 仅用于回溯原始数据下标，不参与排序与命中。
  const ChartPoint(this.x, this.y, {this.sourceIndex = -1});

  /// 内容坐标系下的横坐标（命中只看它）。
  final double x;

  /// 内容坐标系下的纵坐标（不参与命中，只用于定位准线与标签）。
  final double y;

  /// 调用方原始列表中的下标；由求解器保留，便于回查数据行。
  final int sourceIndex;

  /// 坐标是否都是有限数。
  bool get isFinite => x.isFinite && y.isFinite;

  @override
  bool operator ==(Object other) =>
      other is ChartPoint &&
      other.x == x &&
      other.y == y &&
      other.sourceIndex == sourceIndex;

  @override
  int get hashCode => Object.hash(x, y, sourceIndex);

  @override
  String toString() => 'ChartPoint(x: $x, y: $y, #$sourceIndex)';
}

/// 自带的矩形（左 / 上 / 宽 / 高），避免依赖 `dart:ui` 的 `Rect`。
class ChartRect {
  /// 由左上角与宽高构造。
  const ChartRect.fromLTWH(this.left, this.top, this.width, this.height);

  /// 由左上角与右下角构造。
  factory ChartRect.fromLTRB(
    double left,
    double top,
    double right,
    double bottom,
  ) {
    return ChartRect.fromLTWH(left, top, right - left, bottom - top);
  }

  /// 左边界。
  final double left;

  /// 上边界。
  final double top;

  /// 宽度。
  final double width;

  /// 高度。
  final double height;

  /// 右边界。
  double get right => left + width;

  /// 下边界。
  double get bottom => top + height;

  /// 宽高都必须是正的有限数，否则视为"不可放置"。
  bool get isUsable => width.isFinite && height.isFinite && width > 0 && height > 0;

  @override
  bool operator ==(Object other) =>
      other is ChartRect &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);

  @override
  String toString() => 'ChartRect($left, $top, $width, $height)';
}

/// 一次命中的求解结果（不可变）。
class ChartHitResult {
  /// 构造结果对象；一般由 [ChartHitSolver.hitTest] 产生。
  const ChartHitResult({
    required this.hit,
    required this.multiTouch,
    required this.hasNearest,
    required this.nearestIndex,
    required this.sourceIndex,
    required this.pointX,
    required this.pointY,
    required this.deltaX,
    required this.threshold,
    required this.tie,
    required this.badInputs,
  });

  /// 是否真的命中了某个数据点（双指时恒为 false）。
  final bool hit;

  /// 是否被多指手势仲裁掉（`activePointers >= 2`）。
  final bool multiTouch;

  /// 是否拿到了最近点信息（空表时为 false，其余情况即使 miss 也为 true）。
  final bool hasNearest;

  /// 最近点在**求解器内部有序去重表**中的下标；空表为 -1。
  final int nearestIndex;

  /// 最近点在调用方原始列表中的下标；空表为 -1。
  final int sourceIndex;

  /// 最近点的 x（内容坐标系）。
  final double pointX;

  /// 最近点的 y（内容坐标系）。
  final double pointY;

  /// 带符号的 `touchX - pointX`；不提供 y 方向距离。
  final double deltaX;

  /// 本次查询实际生效的阈值（已按缩放收缩并夹取下界）。
  final double threshold;

  /// 左右候选距离完全相等、按"等距取左"结算时为 true。
  final bool tie;

  /// 本次调用中脏输入（NaN/Inf、非法 scale、非法 activePointers、非法配置）的计数。
  final int badInputs;

  /// 准线应画的 x：恒等于最近点的 x，而不是触摸点的 x。
  double get crosshairX => pointX;

  /// 是否应该弹 tooltip。
  bool get showTooltip => hit && hasNearest;

  @override
  bool operator ==(Object other) =>
      other is ChartHitResult &&
      other.hit == hit &&
      other.multiTouch == multiTouch &&
      other.hasNearest == hasNearest &&
      other.nearestIndex == nearestIndex &&
      other.sourceIndex == sourceIndex &&
      other.pointX == pointX &&
      other.pointY == pointY &&
      other.deltaX == deltaX &&
      other.threshold == threshold &&
      other.tie == tie &&
      other.badInputs == badInputs;

  @override
  int get hashCode => Object.hash(
    hit,
    multiTouch,
    hasNearest,
    nearestIndex,
    sourceIndex,
    pointX,
    pointY,
    deltaX,
    threshold,
    tie,
    badInputs,
  );

  @override
  String toString() =>
      'ChartHitResult(hit: $hit, multiTouch: $multiTouch, nearestIndex: '
      '$nearestIndex, deltaX: $deltaX, threshold: $threshold, tie: $tie)';
}

/// 标签放置结果（不可变）。
class ChartLabelPlacement {
  /// 构造放置结果。
  const ChartLabelPlacement({
    required this.placeable,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.anchorX,
    required this.anchorY,
    required this.flippedH,
    required this.flippedV,
    required this.clamped,
  });

  /// 不可放置（画布/标签尺寸非法，或没有锚点）。
  const ChartLabelPlacement.unplaceable({
    double anchorX = 0,
    double anchorY = 0,
  }) : this(
         placeable: false,
         left: 0,
         top: 0,
         width: 0,
         height: 0,
         anchorX: anchorX,
         anchorY: anchorY,
         flippedH: false,
         flippedV: false,
         clamped: false,
       );

  /// 是否成功算出位置。
  final bool placeable;

  /// 标签左上角 x。
  final double left;

  /// 标签左上角 y。
  final double top;

  /// 标签宽度。
  final double width;

  /// 标签高度。
  final double height;

  /// 锚点 x：恒等于数据点的 x（不是触摸点的 x）。
  final double anchorX;

  /// 锚点 y：数据点的 y。
  final double anchorY;

  /// 是否发生了水平翻转。
  final bool flippedH;

  /// 是否发生了垂直翻转。
  final bool flippedV;

  /// 是否在两次翻转后仍越界、被夹进画布。
  final bool clamped;

  /// 标签右边界。
  double get right => left + width;

  /// 标签下边界。
  double get bottom => top + height;

  @override
  bool operator ==(Object other) =>
      other is ChartLabelPlacement &&
      other.placeable == placeable &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height &&
      other.anchorX == anchorX &&
      other.anchorY == anchorY &&
      other.flippedH == flippedH &&
      other.flippedV == flippedV &&
      other.clamped == clamped;

  @override
  int get hashCode => Object.hash(
    placeable,
    left,
    top,
    width,
    height,
    anchorX,
    anchorY,
    flippedH,
    flippedV,
    clamped,
  );

  @override
  String toString() =>
      'ChartLabelPlacement(placeable: $placeable, left: $left, top: $top, '
      'flippedH: $flippedH, flippedV: $flippedV, clamped: $clamped)';
}

/// 内部：二分查找得到的最近点。
class _Nearest {
  const _Nearest({
    required this.index,
    required this.deltaX,
    required this.absDelta,
    required this.tie,
  });

  final int index;
  final double deltaX;
  final double absDelta;
  final bool tie;
}

/// 内部：一个标签候选位置（未夹取的期望值 + 它对应的翻转标记）。
class _LabelCandidate {
  const _LabelCandidate({
    required this.left,
    required this.top,
    required this.flippedH,
    required this.flippedV,
  });

  final double left;
  final double top;
  final bool flippedH;
  final bool flippedV;
}

/// 命中求解器：构造时一次性排序去重，查询时只做二分，无状态变更。
class ChartHitSolver {
  ChartHitSolver._(
    this._points,
    this._duplicatesDropped,
    this._invalidPoints,
    this._baseThreshold,
    this._minThreshold,
    this._configInvalid,
  );

  /// 构造求解器：按 x 升序稳定排序、x 相同的保留先到者，构造后内部表只读。
  factory ChartHitSolver(
    Iterable<ChartPoint> points, {
    double baseThreshold = kChartHitBaseThreshold,
    double minThreshold = kChartHitMinThreshold,
  }) {
    final List<ChartPoint> raw = <ChartPoint>[];
    int invalid = 0;
    for (final ChartPoint point in points) {
      if (point.x.isFinite && point.y.isFinite) {
        raw.add(point);
      } else {
        invalid++;
      }
    }

    final bool configInvalid =
        !baseThreshold.isFinite ||
        !minThreshold.isFinite ||
        baseThreshold <= 0 ||
        minThreshold <= 0;
    final double safeBase = baseThreshold.isFinite && baseThreshold > 0
        ? baseThreshold
        : kChartHitBaseThreshold;
    final double safeMin = minThreshold.isFinite && minThreshold > 0
        ? minThreshold
        : kChartHitMinThreshold;

    // 用"原始下标"做次级键，得到全序 → 结果确定，等同于稳定排序。
    final List<int> order = List<int>.generate(
      raw.length,
      (int i) => i,
      growable: false,
    );
    order.sort((int a, int b) {
      final int byX = raw[a].x.compareTo(raw[b].x);
      if (byX != 0) {
        return byX;
      }
      return a.compareTo(b);
    });

    final List<ChartPoint> kept = <ChartPoint>[];
    int dropped = 0;
    double? lastX;
    for (final int i in order) {
      final ChartPoint point = raw[i];
      if (lastX != null && point.x == lastX) {
        dropped++;
        continue;
      }
      lastX = point.x;
      kept.add(point);
    }

    return ChartHitSolver._(
      List<ChartPoint>.unmodifiable(kept),
      dropped,
      invalid,
      safeBase,
      safeMin,
      configInvalid,
    );
  }

  final List<ChartPoint> _points;
  final int _duplicatesDropped;
  final int _invalidPoints;
  final double _baseThreshold;
  final double _minThreshold;
  final bool _configInvalid;

  /// 排序去重后的只读点表（x 严格升序）。
  List<ChartPoint> get points => _points;

  /// 去重后的点数。
  int get length => _points.length;

  /// 因 x 完全相同而被丢弃的点数（保留的是先到的那一个）。
  int get duplicatesDropped => _duplicatesDropped;

  /// 因坐标非有限而被丢弃的点数。
  int get invalidPoints => _invalidPoints;

  /// 生效的基准阈值。
  double get baseThreshold => _baseThreshold;

  /// 生效的阈值下界。
  double get minThreshold => _minThreshold;

  /// 构造时是否传入了非法阈值配置（此时所有查询一律 miss）。
  bool get configInvalid => _configInvalid;

  /// 按缩放换算阈值：`base / max(1, scale)`，再夹到 `[min, base]`。
  double thresholdFor(double scale) {
    final double safeScale = scale.isFinite && scale > 1 ? scale : 1.0;
    double value = _baseThreshold / safeScale;
    if (value < _minThreshold) {
      value = _minThreshold;
    }
    if (value > _baseThreshold) {
      value = _baseThreshold;
    }
    return value;
  }

  /// 查询一次命中。
  ///
  /// [touchX] 是内容坐标系下的触摸点 x；[scale] 是当前缩放倍数；
  /// [activePointers] 是当前按下的手指数。方法无副作用，同输入恒返回等值结果。
  ChartHitResult hitTest({
    required double touchX,
    double scale = 1.0,
    int activePointers = 1,
  }) {
    int bad = 0;
    if (!touchX.isFinite) {
      bad++;
    }
    if (!scale.isFinite) {
      bad++;
    }
    if (activePointers <= 0) {
      bad++;
    }
    if (_configInvalid) {
      bad++;
    }

    final double safeScale = scale.isFinite ? scale : 1.0;
    final double threshold = thresholdFor(safeScale);
    final int pointers = activePointers <= 0 ? 1 : activePointers;
    final bool multiTouch = pointers >= 2;

    if (!touchX.isFinite || !scale.isFinite || _configInvalid) {
      return ChartHitResult(
        hit: false,
        multiTouch: multiTouch,
        hasNearest: false,
        nearestIndex: -1,
        sourceIndex: -1,
        pointX: 0,
        pointY: 0,
        deltaX: 0,
        threshold: threshold,
        tie: false,
        badInputs: bad,
      );
    }

    if (_points.isEmpty) {
      return ChartHitResult(
        hit: false,
        multiTouch: multiTouch,
        hasNearest: false,
        nearestIndex: -1,
        sourceIndex: -1,
        pointX: 0,
        pointY: 0,
        deltaX: 0,
        threshold: threshold,
        tie: false,
        badInputs: bad,
      );
    }

    final _Nearest nearest = _nearestFor(touchX);
    final ChartPoint point = _points[nearest.index];
    final bool withinThreshold = nearest.absDelta <= threshold;

    return ChartHitResult(
      hit: withinThreshold && !multiTouch,
      multiTouch: multiTouch,
      hasNearest: true,
      nearestIndex: nearest.index,
      sourceIndex: point.sourceIndex,
      pointX: point.x,
      pointY: point.y,
      deltaX: nearest.deltaX,
      threshold: threshold,
      tie: nearest.tie,
      badInputs: bad,
    );
  }

  /// 二分下界：返回第一个 `x >= target` 的下标，全部小于 target 时返回表长。
  int _lowerBound(double target) {
    int low = 0;
    int high = _points.length;
    while (low < high) {
      final int mid = low + ((high - low) >> 1);
      if (_points[mid].x < target) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  _Nearest _nearestFor(double touchX) {
    final int at = _lowerBound(touchX);
    final int left = at - 1;
    final int right = at;

    if (left >= 0 && right < _points.length) {
      final double deltaLeft = touchX - _points[left].x;
      final double deltaRight = _points[right].x - touchX;
      if (deltaLeft <= deltaRight) {
        return _Nearest(
          index: left,
          deltaX: deltaLeft,
          absDelta: deltaLeft,
          tie: deltaLeft == deltaRight,
        );
      }
      return _Nearest(
        index: right,
        deltaX: -deltaRight,
        absDelta: deltaRight,
        tie: false,
      );
    }
    if (left >= 0) {
      final double delta = touchX - _points[left].x;
      return _Nearest(index: left, deltaX: delta, absDelta: delta, tie: false);
    }
    final double delta = _points[right].x - touchX;
    return _Nearest(index: right, deltaX: -delta, absDelta: delta, tie: false);
  }

  /// 计算标签位置。
  ///
  /// 按优先级尝试四个**未夹取**的期望位置：(右, 上) → (左, 上) → (左, 下) →
  /// (右, 下)；前三个即"点在右、标签在右上 → 水平翻 → 再垂直翻"。四个都越界时
  /// 才把最后一个夹进画布。翻转判定一律基于未夹取的位置，夹完再判会把该翻的判成不用翻。
  ChartLabelPlacement placeLabel({
    required ChartHitResult hit,
    required ChartRect canvas,
    required double labelWidth,
    required double labelHeight,
    double gap = kChartLabelGap,
  }) {
    final double anchorX = hit.hasNearest ? hit.pointX : 0;
    final double anchorY = hit.hasNearest ? hit.pointY : 0;

    if (!hit.hasNearest ||
        !canvas.isUsable ||
        !labelWidth.isFinite ||
        !labelHeight.isFinite ||
        labelWidth <= 0 ||
        labelHeight <= 0) {
      return ChartLabelPlacement.unplaceable(
        anchorX: anchorX,
        anchorY: anchorY,
      );
    }

    final double safeGap = gap.isFinite && gap >= 0 ? gap : kChartLabelGap;

    bool fits(double left, double top) {
      return left >= canvas.left &&
          top >= canvas.top &&
          left + labelWidth <= canvas.right &&
          top + labelHeight <= canvas.bottom;
    }

    double left = anchorX + safeGap;
    double top = anchorY - safeGap - labelHeight;
    bool flippedH = false;
    bool flippedV = false;

    // 四个候选取未夹取的期望位置，按优先级排列，第一个放得下的胜出。
    final List<_LabelCandidate> candidates = <_LabelCandidate>[
      _LabelCandidate(
        left: anchorX + safeGap,
        top: anchorY - safeGap - labelHeight,
        flippedH: false,
        flippedV: false,
      ),
      _LabelCandidate(
        left: anchorX - safeGap - labelWidth,
        top: anchorY - safeGap - labelHeight,
        flippedH: true,
        flippedV: false,
      ),
      _LabelCandidate(
        left: anchorX - safeGap - labelWidth,
        top: anchorY + safeGap,
        flippedH: true,
        flippedV: true,
      ),
      _LabelCandidate(
        left: anchorX + safeGap,
        top: anchorY + safeGap,
        flippedH: false,
        flippedV: true,
      ),
    ];

    bool placed = false;
    for (final _LabelCandidate candidate in candidates) {
      if (fits(candidate.left, candidate.top)) {
        left = candidate.left;
        top = candidate.top;
        flippedH = candidate.flippedH;
        flippedV = candidate.flippedV;
        placed = true;
        break;
      }
    }

    bool clamped = false;
    if (!placed) {
      final _LabelCandidate last = candidates[candidates.length - 1];
      left = last.left;
      top = last.top;
      flippedH = last.flippedH;
      flippedV = last.flippedV;
      clamped = true;
      left = _startWithin(left, canvas.left, canvas.right - labelWidth);
      top = _startWithin(top, canvas.top, canvas.bottom - labelHeight);
    }

    return ChartLabelPlacement(
      placeable: true,
      left: left,
      top: top,
      width: labelWidth,
      height: labelHeight,
      anchorX: anchorX,
      anchorY: anchorY,
      flippedH: flippedH,
      flippedV: flippedV,
      clamped: clamped,
    );
  }
}
