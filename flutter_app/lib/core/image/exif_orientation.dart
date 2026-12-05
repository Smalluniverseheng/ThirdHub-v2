// file: lib/core/image/exif_orientation.dart

/// EXIF Orientation 的纯数学坐标层：整数矩形、方向三要素、(原图 <-> 显示) 双向映射。
///
/// 只依赖 dart:core，可脱离 Flutter 单独单测。
/// 坐标约定：原点在左上角，x 向右、y 向下（与 Canvas / 图像像素索引一致）。
///
/// EXIF 语义（写死，勿改）：
///   1 normal     正常
///   2 flipH      水平镜像（左右翻转）
///   3 rotate180  旋转 180°
///   4 flipV      垂直镜像（上下翻转）
///   5 transpose  转置（沿主对角线：左上 - 右下）
///   6 rotate90   顺时针 90°
///   7 transverse 转置后 180°（沿副对角线：右上 - 左下）
///   8 rotate270  逆时针 90°（= 顺时针 270°）
///
/// 顺序铁律：**先旋转、后镜像**。即 `T = flip(rotate(raw, quarterTurns))`。
/// 转置（5/7）本身也用「旋转 90° + 一次镜像」表达；若把顺序改成先镜像后旋转，
/// 5~8 四个方向全部出错（会退化成 2/4 的效果）。
///
/// 所有方向都由 [OrientationFactors] 三元组 `(flipH, flipV, quarterTurns)` 描述，
/// 只走 [toDisplay] / [toRaw] 两个统一入口，业务层禁止写
/// `if (orientation == 6) ... else if (orientation == 8) ...` 这类散落分支。

/// 整数矩形。左闭右开边界（`right` / `bottom` 不含在内），与像素索引一致。
class RectI {
  final int left;
  final int top;
  final int right;
  final int bottom;

  const RectI(this.left, this.top, this.right, this.bottom);

  int get width => right - left;
  int get height => bottom - top;

  /// 面积为 0 或为负（即未 [normalize] 的反向矩形）。
  bool get isEmpty => width <= 0 || height <= 0;

  /// 是否是「左<=右、上<=下」的规范形态。
  bool get isNormalized => left <= right && top <= bottom;

  @override
  bool operator ==(Object other) =>
      other is RectI &&
      other.left == left &&
      other.top == top &&
      other.right == right &&
      other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);

  @override
  String toString() => 'RectI($left, $top, $right, $bottom)';
}

/// 整数尺寸。
class SizeI {
  final int width;
  final int height;

  const SizeI(this.width, this.height);

  @override
  bool operator ==(Object other) =>
      other is SizeI && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(width, height);

  @override
  String toString() => 'SizeI($width, $height)';
}

/// EXIF `Orientation` 的 8 个取值，枚举顺序与 EXIF 值 1~8 严格对齐。
enum ExifOrientation {
  normal,
  flipH,
  rotate180,
  flipV,
  transpose,
  rotate90,
  transverse,
  rotate270,
}

/// 方向三要素。`quarterTurns` 为顺时针 90° 的次数（0~3），两个 bool 为旋转之后的镜像。
typedef OrientationFactors = ({bool flipH, bool flipV, int quarterTurns});

/// EXIF 数值 -> 枚举。非法值（0 / 9 / 负数 / 其它）一律降级 [ExifOrientation.normal]，不抛异常。
ExifOrientation fromExifValue(int value) {
  switch (value) {
    case 1:
      return ExifOrientation.normal;
    case 2:
      return ExifOrientation.flipH;
    case 3:
      return ExifOrientation.rotate180;
    case 4:
      return ExifOrientation.flipV;
    case 5:
      return ExifOrientation.transpose;
    case 6:
      return ExifOrientation.rotate90;
    case 7:
      return ExifOrientation.transverse;
    case 8:
      return ExifOrientation.rotate270;
    default:
      // 损坏的 EXIF / 缺字段（0）/ 越界值：按「不旋转」处理，绝不抛。
      return ExifOrientation.normal;
  }
}

/// 枚举 -> EXIF 数值。[toExifValue] 与 [fromExifValue] 在 1~8 上往返恒等。
int toExifValue(ExifOrientation orientation) => switch (orientation) {
      ExifOrientation.normal => 1,
      ExifOrientation.flipH => 2,
      ExifOrientation.rotate180 => 3,
      ExifOrientation.flipV => 4,
      ExifOrientation.transpose => 5,
      ExifOrientation.rotate90 => 6,
      ExifOrientation.transverse => 7,
      ExifOrientation.rotate270 => 8,
    };

/// 拆成 `(flipH, flipV, quarterTurns)` 三元组。
///
/// 说明 5/7 为什么长这样（先旋转后镜像）：
///   5 transpose  = 顺时针转 90°（x,y -> H-y,x）后再水平镜像（u -> H-u）=> (true, false, 1)；
///   7 transverse = 顺时针转 90° 后再垂直镜像（v -> W-v）            => (false, true, 1)；
///   8 rotate270  = 顺时针转 90° 后水平+垂直都镜像                    => (true, true, 1)。
/// 180° 统一收敛成 `quarterTurns = 2` 且无镜像（`flipH+flipV` 与它等价，取规范形）。
OrientationFactors decompose(ExifOrientation orientation) => switch (orientation) {
      ExifOrientation.normal => (flipH: false, flipV: false, quarterTurns: 0),
      ExifOrientation.flipH => (flipH: true, flipV: false, quarterTurns: 0),
      ExifOrientation.rotate180 => (flipH: false, flipV: false, quarterTurns: 2),
      ExifOrientation.flipV => (flipH: false, flipV: true, quarterTurns: 0),
      ExifOrientation.transpose => (flipH: true, flipV: false, quarterTurns: 1),
      ExifOrientation.rotate90 => (flipH: false, flipV: false, quarterTurns: 1),
      ExifOrientation.transverse => (flipH: false, flipV: true, quarterTurns: 1),
      ExifOrientation.rotate270 => (flipH: true, flipV: true, quarterTurns: 1),
    };

/// 三元组 -> 枚举（[decompose] 的逆）。
ExifOrientation composeFactors(OrientationFactors factors) {
  final int turns = _mod4(factors.quarterTurns);
  if (turns == 2) {
    // 180° 的规范形：无镜像 + quarterTurns=2。
    return ExifOrientation.rotate180;
  }
  if (turns == 0) {
    if (factors.flipH && factors.flipV) return ExifOrientation.rotate180;
    if (factors.flipH) return ExifOrientation.flipH;
    if (factors.flipV) return ExifOrientation.flipV;
    return ExifOrientation.normal;
  }
  if (factors.flipH && factors.flipV) return ExifOrientation.rotate270;
  if (factors.flipH) return ExifOrientation.transpose;
  if (factors.flipV) return ExifOrientation.transverse;
  return ExifOrientation.rotate90;
}

/// 原图尺寸 -> 显示尺寸。`quarterTurns` 为奇数（5/6/7/8）时宽高互换。
SizeI displayedSize(SizeI raw, ExifOrientation orientation) {
  final OrientationFactors factors = decompose(orientation);
  return _mod4(factors.quarterTurns).isOdd ? SizeI(raw.height, raw.width) : raw;
}

/// 原图坐标 -> 显示坐标。
///
/// 与 [toRaw] 构成整数上的严格互逆：`toRaw(toDisplay(r)) == r` 对 8 个方向恒成立（误差 0）。
RectI toDisplay(RectI rawRect, SizeI rawSize, ExifOrientation orientation) {
  final OrientationFactors factors = decompose(orientation);
  final RectI rotated = rotateRectClockwise(rawRect, rawSize, factors.quarterTurns);
  return flipRect(
    rotated,
    displayedSize(rawSize, orientation),
    horizontal: factors.flipH,
    vertical: factors.flipV,
  );
}

/// 显示坐标 -> 原图坐标（[toDisplay] 的逆）。
///
/// 逆序：镜像与自身互逆，所以先镜像撤销，再按 `(4 - quarterTurns) % 4` 反向旋转。
RectI toRaw(RectI displayRect, SizeI rawSize, ExifOrientation orientation) {
  final OrientationFactors factors = decompose(orientation);
  final SizeI display = displayedSize(rawSize, orientation);
  final RectI unflipped = flipRect(
    displayRect,
    display,
    horizontal: factors.flipH,
    vertical: factors.flipV,
  );
  return rotateRectClockwise(unflipped, display, 4 - _mod4(factors.quarterTurns));
}

/// 绕 (0,0) 顺时针旋转 [quarterTurns] 个 90°，输入/输出都按各自坐标系取轴对齐外接框。
///
/// 点映射：0 -> (x,y)；1 -> (H-y, x)；2 -> (W-x, H-y)；3 -> (y, W-x)。
/// 90° 整数倍下「矩形转完仍是矩形」，外接框就是精确结果，不产生取整误差。
RectI rotateRectClockwise(RectI r, SizeI sourceSize, int quarterTurns) {
  switch (_mod4(quarterTurns)) {
    case 1:
      // (x,y) -> (H-y, x)：x 区间 [left,right] -> [H-bottom, H-top]，y 区间 [top,bottom]
      return RectI(
        sourceSize.height - r.bottom,
        r.left,
        sourceSize.height - r.top,
        r.right,
      );
    case 2:
      // (x,y) -> (W-x, H-y)
      return RectI(
        sourceSize.width - r.right,
        sourceSize.height - r.bottom,
        sourceSize.width - r.left,
        sourceSize.height - r.top,
      );
    case 3:
      // (x,y) -> (y, W-x)
      return RectI(
        r.top,
        sourceSize.width - r.right,
        r.bottom,
        sourceSize.width - r.left,
      );
    default:
      return r;
  }
}

/// 在 [displaySize] 坐标系里做一次水平/垂直镜像（镜像在矩形上仍是精确映射）。
RectI flipRect(
  RectI r,
  SizeI displaySize, {
  required bool horizontal,
  required bool vertical,
}) {
  int left = r.left;
  int top = r.top;
  int right = r.right;
  int bottom = r.bottom;
  if (horizontal) {
    final int newLeft = displaySize.width - right;
    final int newRight = displaySize.width - left;
    left = newLeft;
    right = newRight;
  }
  if (vertical) {
    final int newTop = displaySize.height - bottom;
    final int newBottom = displaySize.height - top;
    top = newTop;
    bottom = newBottom;
  }
  return RectI(left, top, right, bottom);
}

/// 规范化为 `left<=right`、`top<=bottom`。反向则交换；**返回新对象，绝不改入参**。
RectI normalize(RectI r) {
  final int left = r.left <= r.right ? r.left : r.right;
  final int right = r.left <= r.right ? r.right : r.left;
  final int top = r.top <= r.bottom ? r.top : r.bottom;
  final int bottom = r.top <= r.bottom ? r.bottom : r.top;
  return RectI(left, top, right, bottom);
}

/// 四边夹进 `[0, size]`，并保证 `width`/`height` 至少为 1。
///
/// 夹完退化成 0 宽/0 高（例如框完全贴右边）时向外扩 1；若已经顶到边界，则把左/上边回退 1。
/// 退化尺寸（`width` 或 `height` < 1）没有可扩的像素，返回原点零矩形。
RectI clampToSize(RectI r, SizeI s) {
  final int maxX = s.width;
  final int maxY = s.height;
  if (maxX < 1 || maxY < 1) {
    return const RectI(0, 0, 0, 0);
  }
  final RectI n = normalize(r);
  int left = _clampInt(n.left, 0, maxX);
  int top = _clampInt(n.top, 0, maxY);
  int right = _clampInt(n.right, 0, maxX);
  int bottom = _clampInt(n.bottom, 0, maxY);
  if (right <= left) {
    if (left + 1 <= maxX) {
      right = left + 1;
    } else {
      right = maxX;
      left = maxX - 1;
    }
  }
  if (bottom <= top) {
    if (top + 1 <= maxY) {
      bottom = top + 1;
    } else {
      bottom = maxY;
      top = maxY - 1;
    }
  }
  return RectI(left, top, right, bottom);
}

/// 把「显示结果」再顺时针转 [quarterTurnsClockwise] 个 90° 后，对应的 orientation 值。
///
/// 由三要素复合推出的一次置换：1->6->3->8->1、2->7->4->5->2，四个 90° 为一循环。
ExifOrientation rotateOrientation(ExifOrientation orientation, int quarterTurnsClockwise) {
  int index = orientation.index;
  final int turns = _mod4(quarterTurnsClockwise);
  for (int i = 0; i < turns; i++) {
    index = _clockwiseOnce[index].index;
  }
  return ExifOrientation.values[index];
}

/// 一次顺时针 90° 在 8 个方向上的置换（下标为 `ExifOrientation.index`）。
const List<ExifOrientation> _clockwiseOnce = <ExifOrientation>[
  ExifOrientation.rotate90, // 1 normal     -> 6
  ExifOrientation.transverse, // 2 flipH      -> 7
  ExifOrientation.rotate270, // 3 rotate180  -> 8
  ExifOrientation.transpose, // 4 flipV      -> 5
  ExifOrientation.flipH, // 5 transpose   -> 2
  ExifOrientation.rotate180, // 6 rotate90   -> 3
  ExifOrientation.flipV, // 7 transverse -> 4
  ExifOrientation.normal, // 8 rotate270  -> 1
];

int _mod4(int value) => ((value % 4) + 4) % 4;

int _clampInt(int value, int minValue, int maxValue) {
  if (value < minValue) return minValue;
  if (value > maxValue) return maxValue;
  return value;
}
