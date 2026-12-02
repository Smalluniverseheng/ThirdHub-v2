// file: lib/core/grid/grid_layout_config.dart

/// 布局模式。
///
/// - [GridMode.rowAligned]：同行等高（行高取行内最高条目）。
/// - [GridMode.masonry]：瀑布流（每条目落入当前最短的连续列窗口）。
enum GridMode { rowAligned, masonry }

/// 单个条目的布局规格。
class GridItemSpec {
  const GridItemSpec({
    this.id = '',
    required this.aspectRatio, // 宽/高，>0；跨列时按整块宽度算高
    this.span = 1, // 占几列
    this.minHeight = 0.0, // 高度下限（px），最终高度取 max(计算值, minHeight)
  });

  final String id;
  final double aspectRatio;
  final int span;
  final double minHeight;

  @override
  String toString() =>
      'GridItemSpec(id: $id, aspectRatio: $aspectRatio, span: $span, '
      'minHeight: $minHeight)';
}

/// 网格布局配置（入参全部为纯数值，不依赖任何渲染环境）。
class GridLayoutConfig {
  const GridLayoutConfig({
    this.minTileWidth = 120.0, // 单列最小宽度，用来定列数
    this.maxColumns = 6,
    this.gap = 8.0, // 列间距 = 行间距
    this.padding = 0.0, // 视口左右内边距（每边）
    this.mode = GridMode.rowAligned, // rowAligned: 同行等高；masonry: 瀑布流
  });

  final double minTileWidth;
  final int maxColumns;
  final double gap;
  final double padding;
  final GridMode mode;

  // 非有限值回退用的默认值（与构造器默认值保持一致）。
  static const double _defaultMinTileWidth = 120.0;
  static const double _defaultGap = 8.0;
  static const double _defaultPadding = 0.0;

  /// 安全副本：minTileWidth<=0 → 1；maxColumns<1 → 1；gap<0 → 0；padding<0 → 0；
  /// 任何非有限值用默认值。
  ///
  /// 说明：返回新实例而不是就地修改，保证配置对象不可变、可复用于多次求解。
  GridLayoutConfig get sanitized {
    return GridLayoutConfig(
      minTileWidth: _sanitizeMinTileWidth(minTileWidth),
      maxColumns: maxColumns < 1 ? 1 : maxColumns,
      gap: _sanitizeNonNegative(gap, _defaultGap),
      padding: _sanitizeNonNegative(padding, _defaultPadding),
      mode: mode,
    );
  }

  /// `<=0` 夹到 1（这是"最小列宽"的语义下界），非有限值回退默认值。
  static double _sanitizeMinTileWidth(double value) {
    if (!value.isFinite) {
      return _defaultMinTileWidth;
    }
    if (value <= 0.0) {
      return 1.0;
    }
    return value;
  }

  static double _sanitizeNonNegative(double value, double fallback) {
    if (!value.isFinite) {
      return fallback;
    }
    if (value < 0.0) {
      return 0.0;
    }
    return value;
  }

  @override
  String toString() =>
      'GridLayoutConfig(minTileWidth: $minTileWidth, '
      'maxColumns: $maxColumns, gap: $gap, padding: $padding, mode: $mode)';
}

/// 单个条目的求解结果（px，左上原点，y 向下）。
class GridItemRect {
  const GridItemRect({
    required this.index,
    required this.column, // 起始列，0 基
    required this.span, // 实际生效跨度（已夹紧）
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  final int index;
  final int column;
  final int span;
  final double left;
  final double top;
  final double width;
  final double height;

  /// 逐字段相等：测试需要"同入参两次求解完全一致"，逐字段比较比 listEquals 更直白。
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is GridItemRect &&
        other.index == index &&
        other.column == column &&
        other.span == span &&
        other.left == left &&
        other.top == top &&
        other.width == width &&
        other.height == height;
  }

  @override
  int get hashCode =>
      Object.hash(index, column, span, left, top, width, height);

  @override
  String toString() =>
      'GridItemRect(index: $index, column: $column, span: $span, '
      'left: $left, top: $top, width: $width, height: $height)';
}

/// 一次求解的完整结果。
class GridLayoutResult {
  const GridLayoutResult({
    required this.columns, // 实际列数
    required this.tileWidth, // 单列宽度
    required this.contentWidth, // = viewport - 2*padding（<=0 时为 0）
    required this.rects, // 与入参同序
    required this.contentHeight, // 所有条目最大 bottom
  });

  final int columns;
  final double tileWidth;
  final double contentWidth;
  final List<GridItemRect> rects;
  final double contentHeight;

  @override
  String toString() =>
      'GridLayoutResult(columns: $columns, tileWidth: $tileWidth, '
      'contentWidth: $contentWidth, contentHeight: $contentHeight, '
      'rects: ${rects.length})';
}
