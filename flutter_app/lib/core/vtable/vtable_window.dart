// file: lib/core/vtable/vtable_window.dart
//
// TH-127：二维虚拟表格「可见窗口」求解器。
//
// 约束：
//   * 纯 Dart，不 import package:flutter/*、dart:io、dart:ui。
//   * 所有入口永不抛异常（含越界下标、NaN/Inf 尺寸、脏 merges）。
//   * 前缀和只算一次，cellRect / rowAt / offsetOf / 二分查找共用同一份
//     rowTops / colLefts，避免两处各算一遍导致边界差一格。

library;

import 'dart:math' as math;

// ---------------------------------------------------------------------------
// 值类型
// ---------------------------------------------------------------------------

/// 视口坐标系下的矩形（左上角 + 宽高）。
///
/// 宽或高不为正时 [isEmpty] 为 true；越界查询返回 [VTableRect.empty]。
class VTableRect {
  const VTableRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  /// 越界 / 不存在的格子返回的空矩形（宽高 0，不是 null，也不抛）。
  static const VTableRect empty =
      VTableRect(left: 0, top: 0, width: 0, height: 0);

  final double left;
  final double top;
  final double width;
  final double height;

  double get right => left + width;
  double get bottom => top + height;

  /// 宽或高 <= 0（含 NaN）即视为空。
  bool get isEmpty => !(width > 0) || !(height > 0);

  @override
  bool operator ==(Object other) =>
      other is VTableRect &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);

  @override
  String toString() =>
      'VTableRect(l: $left, t: $top, w: $width, h: $height)';
}

/// 一条可见行。[contentTop] 是内容坐标，[top] 是减掉冻结/滚动偏移后的视口坐标。
class VTableRow {
  const VTableRow({
    required this.index,
    required this.contentTop,
    required this.top,
    required this.height,
    required this.pinned,
  });

  final int index;
  final double contentTop;
  final double top;
  final double height;

  /// 是否属于冻结区（index < frozenRows，不随 scrollY 变化）。
  final bool pinned;

  @override
  String toString() =>
      'VTableRow(#$index, top: $top, h: $height, pinned: $pinned)';
}

/// 一条可见列。
class VTableCol {
  const VTableCol({
    required this.index,
    required this.contentLeft,
    required this.left,
    required this.width,
    required this.pinned,
  });

  final int index;
  final double contentLeft;
  final double left;
  final double width;
  final bool pinned;

  @override
  String toString() =>
      'VTableCol(#$index, left: $left, w: $width, pinned: $pinned)';
}

/// 一个要绘制的格子。
///
/// 合并块的主格只出现一次，[rect] 给的是**整块**矩形（跨窗口边界也不裁剪，
/// 由调用方按 clip 处理）；非合并格 [rowSpan]/[colSpan] 恒为 1。
class VTableCell {
  const VTableCell({
    required this.row,
    required this.col,
    required this.rect,
    required this.pinnedRow,
    required this.pinnedCol,
    required this.rowSpan,
    required this.colSpan,
  });

  final int row;
  final int col;
  final VTableRect rect;
  final bool pinnedRow;
  final bool pinnedCol;
  final int rowSpan;
  final int colSpan;

  /// 只要沾到冻结行或冻结列就算 pinned（与计数恒等式口径一致）。
  bool get pinned => pinnedRow || pinnedCol;

  bool get isMerged => rowSpan > 1 || colSpan > 1;

  @override
  String toString() =>
      'VTableCell($row,$col, ${rect.toString()}, rs: $rowSpan, cs: $colSpan)';
}

/// 规范化之后的合并块（跨度已夹到表格边界内）。
class VTableMerge {
  const VTableMerge({
    required this.row,
    required this.col,
    this.rowSpan = 1,
    this.colSpan = 1,
  });

  final int row;
  final int col;
  final int rowSpan;
  final int colSpan;

  int get rowEnd => row + rowSpan;
  int get colEnd => col + colSpan;

  @override
  String toString() => 'VTableMerge($row,$col,$rowSpan,$colSpan)';
}

// ---------------------------------------------------------------------------
// 求解结果
// ---------------------------------------------------------------------------

/// 不可变值对象：一帧的可见行 / 可见列 / 可见格 + 全部度量。
class VTableWindow {
  const VTableWindow._({
    required this.rowCount,
    required this.colCount,
    required this.rowHeights,
    required this.colWidths,
    required this.rowTops,
    required this.colLefts,
    required this.frozenRows,
    required this.frozenCols,
    required this.scrollX,
    required this.scrollY,
    required this.viewportWidth,
    required this.viewportHeight,
    required this.rows,
    required this.cols,
    required this.cells,
    required this.merges,
    required this.firstRow,
    required this.lastRow,
    required this.firstCol,
    required this.lastCol,
    required this.visibleCells,
    required this.pinnedCells,
    required this.scrolledCells,
    required this.mergedHidden,
    required this.badMerges,
    required this.overlapsDropped,
    required this.contentHeight,
    required this.contentWidth,
  });

  /// 空窗口（行/列/格全空，所有计数 0）。
  static const VTableWindow empty = VTableWindow._(
    rowCount: 0,
    colCount: 0,
    rowHeights: <double>[],
    colWidths: <double>[],
    rowTops: <double>[],
    colLefts: <double>[],
    frozenRows: 0,
    frozenCols: 0,
    scrollX: 0,
    scrollY: 0,
    viewportWidth: 0,
    viewportHeight: 0,
    rows: <VTableRow>[],
    cols: <VTableCol>[],
    cells: <VTableCell>[],
    merges: <VTableMerge>[],
    firstRow: 0,
    lastRow: 0,
    firstCol: 0,
    lastCol: 0,
    visibleCells: 0,
    pinnedCells: 0,
    scrolledCells: 0,
    mergedHidden: 0,
    badMerges: 0,
    overlapsDropped: 0,
    contentHeight: 0,
    contentWidth: 0,
  );

  final int rowCount;
  final int colCount;

  /// 规范化后的尺寸（脏值按 0，短数组复用末值，长数组截断）。
  final List<double> rowHeights;
  final List<double> colWidths;

  /// 前缀和：rowTops[i] = 前 i 行高度之和，rowTops[0] == 0，严格非减。
  final List<double> rowTops;
  final List<double> colLefts;

  final int frozenRows;
  final int frozenCols;
  final double scrollX;
  final double scrollY;
  final double viewportWidth;
  final double viewportHeight;

  /// 冻结行在前，滚动行在后；各自按 index 升序。
  final List<VTableRow> rows;

  /// 冻结列在前，滚动列在后。
  final List<VTableCol> cols;

  /// 行优先（rows × cols）排布，每个格子只出现一次。
  final List<VTableCell> cells;

  /// 校验通过并夹紧后的合并块。
  final List<VTableMerge> merges;

  /// 滚动带的半开区间 [firstRow, lastRow) / [firstCol, lastCol)。
  /// 冻结行不重复出现在滚动带里（否则会画两遍且破坏计数恒等式）。
  final int firstRow;
  final int lastRow;
  final int firstCol;
  final int lastCol;

  final int visibleCells;

  /// 沾到冻结带（pinnedRow || pinnedCol）的格子数。
  final int pinnedCells;

  /// 完全落在滚动区（既非冻结行也非冻结列）的格子数。
  final int scrolledCells;

  /// 落在滚动区、被合并块覆盖且不是主格的格子数（恒等式的减项）。
  final int mergedHidden;

  final int badMerges;
  final int overlapsDropped;

  final double contentHeight;
  final double contentWidth;

  bool get isEmpty => cells.isEmpty && rows.isEmpty && cols.isEmpty;

  int get visibleRows => rows.length;
  int get visibleCols => cols.length;
  int get scrolledRowCount => lastRow - firstRow;
  int get scrolledColCount => lastCol - firstCol;

  // -- 几何 ---------------------------------------------------------------

  /// 单格几何（不含合并扩展）。越界返回 [VTableRect.empty]，绝不抛。
  ///
  /// width/height 取该行该列**自身**尺寸，不用相邻差（末行末列没有后继）。
  VTableRect cellRect(int row, int col) {
    if (row < 0 || col < 0 || row >= rowCount || col >= colCount) {
      return VTableRect.empty;
    }
    final double top = rowTops[row] - (row < frozenRows ? 0.0 : scrollY);
    final double left = colLefts[col] - (col < frozenCols ? 0.0 : scrollX);
    return VTableRect(
      left: left,
      top: top,
      width: colWidths[col],
      height: rowHeights[row],
    );
  }

  /// 合并块的整块矩形（主格在 (row,col)），四边已夹在内容边界内。
  VTableRect mergedRect(VTableMerge merge) {
    if (rowCount <= 0 || colCount <= 0) return VTableRect.empty;
    final int row = _clampInt(merge.row, 0, rowCount - 1);
    final int col = _clampInt(merge.col, 0, colCount - 1);
    final int rowEnd = _clampInt(merge.rowEnd, row + 1, rowCount);
    final int colEnd = _clampInt(merge.colEnd, col + 1, colCount);
    return VTableRect(
      left: colLefts[col] - (col < frozenCols ? 0.0 : scrollX),
      top: rowTops[row] - (row < frozenRows ? 0.0 : scrollY),
      width: (colLefts[colEnd - 1] + colWidths[colEnd - 1]) - colLefts[col],
      height: (rowTops[rowEnd - 1] + rowHeights[rowEnd - 1]) - rowTops[row],
    );
  }

  // -- 反查 ---------------------------------------------------------------

  /// 满足 rowTops[i] <= offset 的最后一个 i。
  ///
  /// 零高行不会命中自己：它与后继行 top 相同，二分取到的是**后面的**那一行
  /// （即零高行"让位"给后面第一行）。尾部全是零高行时只能返回 rowCount-1。
  int rowAt(double offset) {
    if (rowCount <= 0) return 0;
    double o = offset;
    if (o.isNaN) {
      o = 0;
    } else if (o.isInfinite) {
      o = o > 0 ? contentHeight : 0;
    }
    if (o < 0) return 0;
    if (o >= contentHeight) return rowCount - 1;
    final int i = _upperBound(rowTops, o) - 1;
    if (i < 0) return 0;
    return i >= rowCount ? rowCount - 1 : i;
  }

  /// 该行**自身** top（不是下一行），越界夹回 [0, contentHeight]。
  double offsetOf(int row) {
    if (rowCount <= 0) return 0;
    final int i = _clampInt(row, 0, rowCount - 1);
    return rowTops[i];
  }

  int colAt(double offset) {
    if (colCount <= 0) return 0;
    double o = offset;
    if (o.isNaN) {
      o = 0;
    } else if (o.isInfinite) {
      o = o > 0 ? contentWidth : 0;
    }
    if (o < 0) return 0;
    if (o >= contentWidth) return colCount - 1;
    final int i = _upperBound(colLefts, o) - 1;
    if (i < 0) return 0;
    return i >= colCount ? colCount - 1 : i;
  }

  double offsetOfCol(int col) {
    if (colCount <= 0) return 0;
    final int i = _clampInt(col, 0, colCount - 1);
    return colLefts[i];
  }

  // -- 列宽拖拽 -----------------------------------------------------------

  /// 返回**新**的宽度数组（不改入参、不可变）；未知 col 返回同一实例。
  ///
  /// 夹紧规则：minWidth < 0 按 0，maxWidth < minWidth 以 minWidth 为准。
  /// 重算 colLefts 用 [withColWidths]（重新走一遍求解，前缀和必然单调）。
  List<double> resizeCol(
    int col,
    double delta, {
    double minWidth = 0,
    double maxWidth = double.infinity,
  }) {
    if (col < 0 || col >= colWidths.length) return colWidths;
    double lo = (minWidth.isNaN || minWidth < 0) ? 0.0 : minWidth;
    if (!lo.isFinite) lo = 0;
    double hi = maxWidth.isNaN ? double.infinity : maxWidth;
    if (hi < lo) hi = lo;
    final double d = delta.isFinite ? delta : 0;
    double w = colWidths[col] + d;
    if (!w.isFinite) w = hi.isFinite ? hi : lo;
    if (w < lo) w = lo;
    if (w > hi) w = hi;
    final List<double> out = List<double>.of(colWidths);
    out[col] = w;
    return List<double>.unmodifiable(out);
  }

  /// 用新的列宽重建窗口（colLefts 重算，仍严格非减）。
  VTableWindow withColWidths(List<double> widths) => solveVTableWindow(
        rowCount: rowCount,
        colCount: colCount,
        rowHeights: rowHeights,
        colWidths: widths,
        viewportWidth: viewportWidth,
        viewportHeight: viewportHeight,
        scrollX: scrollX,
        scrollY: scrollY,
        frozenRows: frozenRows,
        frozenCols: frozenCols,
        merges: merges,
      );

  @override
  String toString() => 'VTableWindow(rows: ${rows.length}, '
      'cols: ${cols.length}, cells: $visibleCells, '
      '[r $firstRow..$lastRow, c $firstCol..$lastCol])';
}

// ---------------------------------------------------------------------------
// 纯函数求解器
// ---------------------------------------------------------------------------

/// 算出当前偏移下该画哪些行列、每个格子画在哪。永不抛异常。
VTableWindow solveVTableWindow({
  required int rowCount,
  required int colCount,
  List<double> rowHeights = const <double>[],
  List<double> colWidths = const <double>[],
  double viewportWidth = 0,
  double viewportHeight = 0,
  double scrollX = 0,
  double scrollY = 0,
  int frozenRows = 0,
  int frozenCols = 0,
  List<VTableMerge> merges = const <VTableMerge>[],
}) {
  final int rc = rowCount > 0 ? rowCount : 0;
  final int cc = colCount > 0 ? colCount : 0;

  // 规则 1：先净化，任何计算之前。
  if (rc == 0 || cc == 0) return VTableWindow.empty;

  final List<double> hs = _normalizeSizes(rowHeights, rc);
  final List<double> ws = _normalizeSizes(colWidths, cc);
  final List<double> tops = _prefixTops(hs);
  final List<double> lefts = _prefixTops(ws);
  final double contentH = tops[rc - 1] + hs[rc - 1];
  final double contentW = lefts[cc - 1] + ws[cc - 1];

  final double vh = (viewportHeight.isFinite && viewportHeight > 0)
      ? viewportHeight
      : 0.0;
  final double vw =
      (viewportWidth.isFinite && viewportWidth > 0) ? viewportWidth : 0.0;
  // NaN / ±Inf 的滚动偏移一律按 0，避免 ±Inf 顺着 top 传播成非有限值。
  final double sy = scrollY.isFinite ? scrollY : 0.0;
  final double sx = scrollX.isFinite ? scrollX : 0.0;

  final int fr = _clampInt(frozenRows, 0, rc);
  final int fc = _clampInt(frozenCols, 0, cc);

  final double frozenH = fr == 0 ? 0.0 : tops[fr - 1] + hs[fr - 1];
  final double frozenW = fc == 0 ? 0.0 : lefts[fc - 1] + ws[fc - 1];
  final double availH = vh - frozenH;
  final double availW = vw - frozenW;

  // 规则 3 + 4：滚动带取窗。firstRow 夹到 >= frozenRows，冻结行不再重复出现。
  int firstRow = _clampInt(_upperBound(tops, sy) - 1, fr, rc);
  int lastRow;
  if (availH <= 0) {
    // 可用区被冻结区吃光：滚动区为空，但冻结区照旧返回（不能返回全 0）。
    lastRow = firstRow;
  } else {
    lastRow = _clampInt(_lowerBound(tops, sy + vh), 0, rc);
    if (lastRow < firstRow) lastRow = firstRow;
  }

  int firstCol = _clampInt(_upperBound(lefts, sx) - 1, fc, cc);
  int lastCol;
  if (availW <= 0) {
    lastCol = firstCol;
  } else {
    lastCol = _clampInt(_lowerBound(lefts, sx + vw), 0, cc);
    if (lastCol < firstCol) lastCol = firstCol;
  }

  // 规则 5：冻结区独立取窗，恒为 [0, frozen)，不随滚动变。
  final List<VTableRow> rows = <VTableRow>[];
  for (int i = 0; i < fr; i++) {
    rows.add(VTableRow(
      index: i,
      contentTop: tops[i],
      top: tops[i],
      height: hs[i],
      pinned: true,
    ));
  }
  for (int i = firstRow; i < lastRow; i++) {
    rows.add(VTableRow(
      index: i,
      contentTop: tops[i],
      top: tops[i] - sy,
      height: hs[i],
      pinned: false,
    ));
  }

  final List<VTableCol> cols = <VTableCol>[];
  for (int i = 0; i < fc; i++) {
    cols.add(VTableCol(
      index: i,
      contentLeft: lefts[i],
      left: lefts[i],
      width: ws[i],
      pinned: true,
    ));
  }
  for (int i = firstCol; i < lastCol; i++) {
    cols.add(VTableCol(
      index: i,
      contentLeft: lefts[i],
      left: lefts[i] - sx,
      width: ws[i],
      pinned: false,
    ));
  }

  // 规则 7：合并块净化。
  final List<VTableMerge> valid = <VTableMerge>[];
  final Map<int, List<int>> anchorsByRow = <int, List<int>>{};
  int badMerges = 0;
  int overlapsDropped = 0;
  for (final VTableMerge m in merges) {
    if (m.rowSpan < 1 ||
        m.colSpan < 1 ||
        m.row < 0 ||
        m.col < 0 ||
        m.row >= rc ||
        m.col >= cc) {
      badMerges++;
      continue;
    }
    final List<int> rowAnchors = anchorsByRow.putIfAbsent(m.row, () => <int>[]);
    if (rowAnchors.contains(m.col)) {
      overlapsDropped++;
      continue;
    }
    rowAnchors.add(m.col);
    // 跨度越出表格边界 → 夹到边界内（不是整块丢弃，也不裁剪窗口外的部分）。
    final int rowEnd = m.rowSpan >= rc - m.row ? rc : m.row + m.rowSpan;
    final int colEnd = m.colSpan >= cc - m.col ? cc : m.col + m.colSpan;
    valid.add(VTableMerge(
      row: m.row,
      col: m.col,
      rowSpan: rowEnd - m.row,
      colSpan: colEnd - m.col,
    ));
  }

  // 规则 6 + 7 + 8：逐格生成，被覆盖的非主格跳过。
  final List<VTableCell> cells = <VTableCell>[];
  int pinnedCells = 0;
  int scrolledCells = 0;

  final List<VTableMerge> sorted = List<VTableMerge>.of(valid)
    ..sort((VTableMerge a, VTableMerge b) {
      final int byRow = a.row.compareTo(b.row);
      return byRow != 0 ? byRow : a.col.compareTo(b.col);
    });
  int cursor = 0;
  final List<VTableMerge> active = <VTableMerge>[];

  for (final VTableRow row in rows) {
    final int r = row.index;
    while (cursor < sorted.length && sorted[cursor].row <= r) {
      active.add(sorted[cursor]);
      cursor++;
    }
    if (active.isNotEmpty) {
      active.removeWhere((VTableMerge m) => m.rowEnd <= r);
    }
    for (final VTableCol col in cols) {
      final int c = col.index;
      VTableMerge? cover;
      bool isAnchor = false;
      for (final VTableMerge m in active) {
        if (c >= m.col && c < m.colEnd) {
          cover = m;
          isAnchor = m.row == r && m.col == c;
          break;
        }
      }
      if (cover != null && !isAnchor) continue; // 非主格一律不画

      final bool pinnedRow = r < fr;
      final bool pinnedCol = c < fc;
      VTableRect rect;
      int rowSpan = 1;
      int colSpan = 1;
      if (cover != null) {
        rowSpan = cover.rowSpan;
        colSpan = cover.colSpan;
        rect = _mergedRectOf(
          cover: cover,
          tops: tops,
          lefts: lefts,
          hs: hs,
          ws: ws,
          fr: fr,
          fc: fc,
          sy: sy,
          sx: sx,
        );
      } else {
        rect = VTableRect(
          left: col.left,
          top: row.top,
          width: col.width,
          height: row.height,
        );
      }

      cells.add(VTableCell(
        row: r,
        col: c,
        rect: rect,
        pinnedRow: pinnedRow,
        pinnedCol: pinnedCol,
        rowSpan: rowSpan,
        colSpan: colSpan,
      ));
      if (pinnedRow || pinnedCol) {
        pinnedCells++;
      } else {
        scrolledCells++;
      }
    }
  }

  // mergedHidden 用矩形交叠独立算一遍（不依赖上面的生成循环，恒等式才验得动）。
  int mergedHidden = 0;
  for (final VTableMerge m in valid) {
    final int rs = math.max(m.row, firstRow);
    final int re = math.min(m.rowEnd, lastRow);
    final int cs = math.max(m.col, firstCol);
    final int ce = math.min(m.colEnd, lastCol);
    if (rs >= re || cs >= ce) continue;
    int area = (re - rs) * (ce - cs);
    if (m.row >= firstRow && m.col >= firstCol) area -= 1; // 主格本身要画
    mergedHidden += area;
  }

  return VTableWindow._(
    rowCount: rc,
    colCount: cc,
    rowHeights: List<double>.unmodifiable(hs),
    colWidths: List<double>.unmodifiable(ws),
    rowTops: List<double>.unmodifiable(tops),
    colLefts: List<double>.unmodifiable(lefts),
    frozenRows: fr,
    frozenCols: fc,
    scrollX: sx,
    scrollY: sy,
    viewportWidth: vw,
    viewportHeight: vh,
    rows: List<VTableRow>.unmodifiable(rows),
    cols: List<VTableCol>.unmodifiable(cols),
    cells: List<VTableCell>.unmodifiable(cells),
    merges: List<VTableMerge>.unmodifiable(valid),
    firstRow: firstRow,
    lastRow: lastRow,
    firstCol: firstCol,
    lastCol: lastCol,
    visibleCells: cells.length,
    pinnedCells: pinnedCells,
    scrolledCells: scrolledCells,
    mergedHidden: mergedHidden,
    badMerges: badMerges,
    overlapsDropped: overlapsDropped,
    contentHeight: contentH,
    contentWidth: contentW,
  );
}

// ---------------------------------------------------------------------------
// 内部工具
// ---------------------------------------------------------------------------

VTableRect _mergedRectOf({
  required VTableMerge cover,
  required List<double> tops,
  required List<double> lefts,
  required List<double> hs,
  required List<double> ws,
  required int fr,
  required int fc,
  required double sy,
  required double sx,
}) {
  final int c0 = cover.col;
  final int c1 = cover.colEnd - 1;
  final int r0 = cover.row;
  final int r1 = cover.rowEnd - 1;
  return VTableRect(
    left: lefts[c0] - (c0 < fc ? 0.0 : sx),
    top: tops[r0] - (r0 < fr ? 0.0 : sy),
    width: (lefts[c1] + ws[c1]) - lefts[c0],
    height: (tops[r1] + hs[r1]) - tops[r0],
  );
}

/// 规则 1：脏值按 0；短数组循环复用末值；长数组忽略多余项。
List<double> _normalizeSizes(List<double> source, int count) {
  if (count <= 0) return const <double>[];
  final List<double> out = List<double>.filled(count, 0);
  if (source.isEmpty) return out;
  final int n = source.length;
  final double lastRaw = source[n - 1];
  for (int i = 0; i < count; i++) {
    final double raw = i < n ? source[i] : lastRaw;
    out[i] = (raw.isFinite && raw > 0) ? raw : 0.0;
  }
  return out;
}

/// 规则 2：前缀和，out[0] == 0，严格非减（尺寸已保证 >= 0）。
List<double> _prefixTops(List<double> sizes) {
  final int n = sizes.length;
  final List<double> out = List<double>.filled(n, 0);
  double acc = 0;
  for (int i = 0; i < n; i++) {
    out[i] = acc;
    acc += sizes[i];
  }
  return out;
}

/// 第一个满足 sorted[i] > v 的下标（v 为 NaN 时返回 0）。
int _upperBound(List<double> sorted, double v) {
  if (v.isNaN) return 0;
  int lo = 0;
  int hi = sorted.length;
  while (lo < hi) {
    final int mid = (lo + hi) >> 1;
    if (sorted[mid] <= v) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

/// 第一个满足 sorted[i] >= v 的下标（v 为 NaN 时返回 0）。
int _lowerBound(List<double> sorted, double v) {
  if (v.isNaN) return 0;
  int lo = 0;
  int hi = sorted.length;
  while (lo < hi) {
    final int mid = (lo + hi) >> 1;
    if (sorted[mid] < v) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

int _clampInt(int v, int lo, int hi) {
  if (lo > hi) return lo;
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}
