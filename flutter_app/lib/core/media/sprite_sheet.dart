// file: lib/core/media/sprite_sheet.dart
//
// 雪碧图切片求解：把「第 i 张缩略图」翻译成图内的像素矩形，并提供左闭右开的反查。
// 只依赖 dart:core —— 标准库没有 Rect，所以自带 SliceRect 值对象。
//
// 三条必须守住的规则（对应线上三类事故）：
//   1. 格宽/格高按「图片真实尺寸 ÷ 行列数」反算，不用 columnCount × 理论格宽；
//   2. 末行不满、空白的格子一律返回 null，绝不返回「最后一张的矩形」；
//   3. 返回的矩形不夹紧到图内：夹紧会让最后一列少一条像素，拼图时出现 1px 缝。

/// 图内像素矩形：左上角 + 宽高。
///
/// 单位是**源图像素**，不是逻辑像素，所以四个字段都是 [double]。
/// 雪碧图真实宽高很少正好被列数整除（编码器按 4/8 对齐），
/// 200.75 这种格宽用 int 会被截断，从第 8 格开始整体偏一格。
///
/// 相等性按四个 double 逐位比较：同一套 getter 对同一份入参必然算出逐位相同的结果，
/// 因此这里不需要 epsilon 容差（容差会把「差半像素」的错误也一起吞掉）。
/// 区间语义：像素 [left, right) × [top, bottom)，右/下为开区间。
class SliceRect {
  final double left;
  final double top;
  final double width;
  final double height;

  const SliceRect(this.left, this.top, this.width, this.height);

  /// 右边界。开区间端点：`x == right` 已经属于下一格。
  double get right => left + width;

  /// 下边界。开区间端点：`y == bottom` 已经属于下一行。
  double get bottom => top + height;

  /// 水平中心，反查用例用它验证 `indexOfPoint` 是 `sliceOf` 的逆运算。
  double get centerX => left + width / 2.0;

  /// 垂直中心。
  double get centerY => top + height / 2.0;

  /// 退化矩形（宽或高 <= 0）。正常路径不会产出，留着给调用方做防御。
  bool get isEmpty => width <= 0.0 || height <= 0.0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SliceRect &&
          other.left == left &&
          other.top == top &&
          other.width == width &&
          other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);

  @override
  String toString() => 'SliceRect($left, $top, $width, $height)';
}

/// 雪碧图网格参数 + 切片求解。
///
/// 构造器**不做**合法性断言：非法参数（columnCount = 0、frameCount = 0）必须能被构造出来，
/// 由 [isValid] / [sliceOf] 的 null 返回值表征，调用方据此降级到占位图而不是崩在 initState。
class SpriteSheet {
  /// 总帧数（缩略图张数）。闭区间索引：`0 <= index <= frameCount - 1`。
  final int frameCount;

  /// 每行列数。`<= 0` 视为非法。
  final int columnCount;

  /// 行数。`<= 0` 视为非法。
  final int rowCount;

  /// 雪碧图**真实**像素宽（从解码后的位图拿，不是 columnCount × 理论格宽）。
  final double imageWidth;

  /// 雪碧图**真实**像素高。
  final double imageHeight;

  const SpriteSheet({
    required this.frameCount,
    required this.columnCount,
    required this.rowCount,
    required this.imageWidth,
    required this.imageHeight,
  });

  /// 放满 [frameCount] 张所需的行数：`ceil(frameCount / columnCount)`。
  ///
  /// [columnCount] `<= 0`（或 [frameCount] `<= 0`）时返回 0，不做除零。
  int get effectiveRows {
    if (columnCount <= 0 || frameCount <= 0) return 0;
    // 整数上取整：(a + b - 1) ~/ b，避免 import dart:math 的 ceil + toInt。
    return (frameCount + columnCount - 1) ~/ columnCount;
  }

  /// 参数是否完整可用。任一项非正即 false，[sliceOf] 会直接返回 null。
  bool get isValid =>
      frameCount > 0 &&
      columnCount > 0 &&
      rowCount > 0 &&
      imageWidth > 0.0 &&
      imageHeight > 0.0;

  /// 每格宽 = 真实图宽 / 列数。
  ///
  /// 必须按真实宽反算：理论值 `columnCount * 200` 对齐后的图往往宽 803 而不是 800，
  /// 按 800 切第 8 格就会把上一格的一条像素切进来，误差逐格累积。
  /// 非法参数返回 0.0，而不是 Infinity（除零在 double 上不抛，但 Infinity 会污染下游计算）。
  double get tileWidth {
    if (columnCount <= 0 || imageWidth <= 0.0) return 0.0;
    return imageWidth / columnCount;
  }

  /// 每格高 = 真实图高 / 行数。
  double get tileHeight {
    if (rowCount <= 0 || imageHeight <= 0.0) return 0.0;
    return imageHeight / rowCount;
  }

  /// 格宽/格高是否「接近整数」，即这张图是否就是对整齐的雪碧图。
  ///
  /// 阈值是严格小于 0.5（开区间）：`200.5` 距离最近整数恰好 0.5，
  /// 此时舍入方向在 IEEE 上取偶数（`roundToDouble` 对 .5 远离零，但不同平台的历史行为不一致），
  /// 判成「齐」会让下游按整数几何做二次计算时方向不确定，所以等于 0.5 一律判 false。
  ///
  /// 判 false 并不代表不能切：切片始终用 [tileWidth] / [tileHeight] 的浮点值，
  /// 这条只用于「能不能走整数快路径 / 要不要打日志」的分流。
  bool get isTileAligned {
    if (!isValid) return false;
    return _isNearlyInteger(tileWidth) && _isNearlyInteger(tileHeight);
  }

  static bool _isNearlyInteger(double value) {
    if (value.isNaN || value.isInfinite) return false;
    return (value - value.roundToDouble()).abs() < 0.5;
  }

  /// 该行**实际**张数。
  ///
  /// - [row] 落在 `[0, effectiveRows)` 内：非末行返回 [columnCount]，
  ///   末行返回 `frameCount - row * columnCount`（负数收敛到 0）。
  /// - [row] < 0 或 `row >= effectiveRows`：返回 0（行号越界）。
  int framesInRow(int row) {
    if (columnCount <= 0 || frameCount <= 0) return 0;
    if (row < 0) return 0;
    final rows = effectiveRows;
    if (row >= rows) return 0;
    if (row < rows - 1) return columnCount;
    final remaining = frameCount - row * columnCount;
    return remaining < 0 ? 0 : remaining;
  }

  /// 第 [index] 张缩略图在图内的像素矩形；不可切时返回 null（不抛）。
  ///
  /// 返回 null 的四种情况，区间语义写清楚：
  /// 1. [isValid] 为 false；
  /// 2. [index] 不在闭区间 `[0, frameCount - 1]` 内；
  /// 3. `row >= rowCount`：rowCount 被人为调小（比如按 2 行估算了 10 张 4 列图），
  ///    此时 `row` 已经落到图外，必须挡掉，否则切出来的是黑边；
  /// 4. `col >= framesInRow(row)`：末行不满时的空白格 —— 图里那块像素不存在，
  ///    返回「最后一张的矩形」会让末行提前呈现下一段视频的画面。
  SliceRect? sliceOf(int index) {
    if (!isValid) return null;
    if (index < 0 || index >= frameCount) return null;

    final row = index ~/ columnCount;
    final col = index % columnCount;

    if (row >= rowCount) return null;
    if (col >= framesInRow(row)) return null;

    final w = tileWidth;
    final h = tileHeight;
    return SliceRect(col * w, row * h, w, h);
  }

  /// 反查：像素点 (x, y) 属于第几张；不属于任何有效帧时返回 null。
  ///
  /// 区间语义：`[0, imageWidth)` × `[0, imageHeight)`，右/下为开区间。
  /// 落在末行空白格、或行/列超出配置的，都返回 null。
  /// 与 [sliceOf] 互为逆运算：`indexOfPoint(sliceOf(i).centerX, sliceOf(i).centerY) == i`。
  int? indexOfPoint(double x, double y) {
    if (!isValid) return null;
    if (x.isNaN || y.isNaN) return null;
    if (x < 0.0 || y < 0.0 || x >= imageWidth || y >= imageHeight) return null;

    final w = tileWidth;
    final h = tileHeight;
    if (w <= 0.0 || h <= 0.0) return null;

    final col = (x / w).floor();
    final row = (y / h).floor();

    if (col < 0 || col >= columnCount) return null;
    if (row < 0 || row >= rowCount) return null;

    final index = row * columnCount + col;
    if (index < 0 || index >= frameCount) return null;
    return index;
  }

  /// 反查：矩形中心落在第几张。等价于 `indexOfPoint(rect.centerX, rect.centerY)`。
  int? indexAt(SliceRect rect) => indexOfPoint(rect.centerX, rect.centerY);
}
