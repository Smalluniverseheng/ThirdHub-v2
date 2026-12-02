// file: lib/core/grid/grid_layout_solver.dart

import 'dart:math' as math;

import 'grid_layout_config.dart';

/// 纯数学网格布局求解器：无状态、无 IO、无时间/随机依赖，同入参恒同输出。
class GridLayoutSolver {
  const GridLayoutSolver({this.config = const GridLayoutConfig()});

  final GridLayoutConfig config;

  /// 列数：满足 columns<=maxColumns 且 tileWidth>=minTileWidth 的最大整数；
  /// tileWidth = (contentWidth - gap*(columns-1)) / columns。
  int columnsFor(double viewportWidth) {
    final GridLayoutConfig c = config.sanitized;
    final double content = _contentWidthOf(c, viewportWidth);
    if (content <= 0.0) {
      return 1;
    }
    for (int columns = c.maxColumns; columns >= 1; columns--) {
      final double tile = (content - c.gap * (columns - 1)) / columns;
      if (tile >= c.minTileWidth) {
        return columns;
      }
    }
    return 1;
  }

  /// 单列宽度（与 [columnsFor] 同一公式）。
  double tileWidthFor(double viewportWidth) {
    final GridLayoutConfig c = config.sanitized;
    final double content = _contentWidthOf(c, viewportWidth);
    if (content <= 0.0) {
      return 0.0;
    }
    final int columns = columnsFor(viewportWidth);
    return (content - c.gap * (columns - 1)) / columns;
  }

  GridLayoutResult solve({
    required double viewportWidth,
    required List<GridItemSpec> items,
  }) {
    final GridLayoutConfig c = config.sanitized;
    final double content = _contentWidthOf(c, viewportWidth);
    final int columns = columnsFor(viewportWidth);
    final double tile = tileWidthFor(viewportWidth);

    if (content <= 0.0) {
      // 退化视口：仍然按入参数量产出条目，但几何全 0（不抛、不出现负宽/NaN）。
      final List<GridItemRect> degenerate = List<GridItemRect>.generate(
        items.length,
        (int i) => GridItemRect(
          index: i,
          column: 0,
          span: 1,
          left: 0.0,
          top: 0.0,
          width: 0.0,
          height: 0.0,
        ),
        growable: false,
      );
      return GridLayoutResult(
        columns: columns,
        tileWidth: 0.0,
        contentWidth: 0.0,
        rects: degenerate,
        contentHeight: 0.0,
      );
    }

    if (items.isEmpty) {
      return GridLayoutResult(
        columns: columns,
        tileWidth: tile,
        contentWidth: content,
        rects: const <GridItemRect>[],
        contentHeight: 0.0,
      );
    }

    final List<int> spans = _effectiveSpans(items, columns);
    final List<GridItemRect> rects = c.mode == GridMode.masonry
        ? _solveMasonry(items, spans, columns, tile, c)
        : _solveRowAligned(items, spans, columns, tile, c);

    return GridLayoutResult(
      columns: columns,
      tileWidth: tile,
      contentWidth: content,
      rects: rects,
      contentHeight: _contentHeightOf(rects),
    );
  }

  // ---------------------------------------------------------------------------
  // 内部实现
  // ---------------------------------------------------------------------------

  /// `contentWidth = viewportWidth - 2*padding`，非有限视口按 0 处理，负值夹到 0。
  static double _contentWidthOf(GridLayoutConfig c, double viewportWidth) {
    if (!viewportWidth.isFinite) {
      return 0.0;
    }
    final double raw = viewportWidth - 2.0 * c.padding;
    return raw > 0.0 ? raw : 0.0;
  }

  /// 跨度夹紧：span<=0 按 1，span>columns 按 columns。
  static List<int> _effectiveSpans(List<GridItemSpec> items, int columns) {
    return List<int>.generate(items.length, (int i) {
      final int raw = items[i].span;
      final int positive = raw <= 0 ? 1 : raw;
      return positive > columns ? columns : positive;
    }, growable: false);
  }

  static double _widthOf(int span, double tileWidth, double gap) {
    return tileWidth * span + gap * (span - 1);
  }

  /// `height = max(width / aspectRatio, minHeight)`，非有限或 <=0 的 ratio 按 1.0。
  static double _heightOf(double width, GridItemSpec item) {
    final double ratio = item.aspectRatio;
    final double safeRatio = (!ratio.isFinite || ratio <= 0.0) ? 1.0 : ratio;
    final double computed = width / safeRatio;
    final double minH = item.minHeight;
    final double safeMin = (!minH.isFinite || minH <= 0.0) ? 0.0 : minH;
    return math.max(computed, safeMin);
  }

  static double _leftOf(int column, double tileWidth, double gap, double pad) {
    return pad + column * (tileWidth + gap);
  }

  /// 行内贪心装箱：一行内 span 之和不超过 columns，放不下就换行。
  static List<GridItemRect> _solveRowAligned(
    List<GridItemSpec> items,
    List<int> spans,
    int columns,
    double tile,
    GridLayoutConfig c,
  ) {
    final List<GridItemRect> rects = <GridItemRect>[];
    int cursor = 0;
    double top = 0.0;

    while (cursor < items.length) {
      final int rowStart = cursor;
      int used = 0;
      final List<double> widths = <double>[];
      // spans[i] 已被夹在 [1, columns]，因此每行至少收进一个条目，不会死循环。
      while (cursor < items.length && used + spans[cursor] <= columns) {
        final int span = spans[cursor];
        used += span;
        widths.add(_widthOf(span, tile, c.gap));
        cursor++;
      }

      double rowHeight = 0.0;
      for (int k = 0; k < widths.length; k++) {
        final double h = _heightOf(widths[k], items[rowStart + k]);
        if (h.compareTo(rowHeight) > 0) {
          rowHeight = h;
        }
      }

      int column = 0;
      for (int k = 0; k < widths.length; k++) {
        final int span = spans[rowStart + k];
        rects.add(
          GridItemRect(
            index: rowStart + k,
            column: column,
            span: span,
            left: _leftOf(column, tile, c.gap, c.padding),
            top: top,
            width: widths[k],
            // 一行内所有条目统一为行高（跨列条目也拉满）。
            height: rowHeight,
          ),
        );
        column += span;
      }

      top += rowHeight + c.gap;
    }

    return rects;
  }

  /// 瀑布流：选"连续 span 列窗口内最大 bottom"最小的起点；平票取列下标最小。
  static List<GridItemRect> _solveMasonry(
    List<GridItemSpec> items,
    List<int> spans,
    int columns,
    double tile,
    GridLayoutConfig c,
  ) {
    final List<double> bottoms = List<double>.filled(columns, 0.0);
    final List<GridItemRect> rects = <GridItemRect>[];

    for (int i = 0; i < items.length; i++) {
      final int span = spans[i];
      final double width = _widthOf(span, tile, c.gap);
      final double height = _heightOf(width, items[i]);

      int bestStart = 0;
      double bestBottom = double.infinity;
      final int lastStart = columns - span;
      for (int start = 0; start <= lastStart; start++) {
        double windowMax = bottoms[start];
        for (int k = 1; k < span; k++) {
          final double b = bottoms[start + k];
          if (b.compareTo(windowMax) > 0) {
            windowMax = b;
          }
        }
        // 严格小于 → 起始下标更小的窗口在平票时被保留（确定性）。
        if (windowMax.compareTo(bestBottom) < 0) {
          bestBottom = windowMax;
          bestStart = start;
        }
      }

      rects.add(
        GridItemRect(
          index: i,
          column: bestStart,
          span: span,
          left: _leftOf(bestStart, tile, c.gap, c.padding),
          top: bestBottom,
          width: width,
          height: height,
        ),
      );

      final double nextBottom = bestBottom + height + c.gap;
      for (int k = 0; k < span; k++) {
        bottoms[bestStart + k] = nextBottom;
      }
    }

    return rects;
  }

  /// 所有条目最大 bottom；不含末尾 gap，空列表为 0。
  static double _contentHeightOf(List<GridItemRect> rects) {
    double maxBottom = 0.0;
    for (final GridItemRect rect in rects) {
      final double bottom = rect.top + rect.height;
      if (bottom.compareTo(maxBottom) > 0) {
        maxBottom = bottom;
      }
    }
    return maxBottom;
  }
}
