// file: lib/core/layout/grid_metrics.dart
//
// 网格列表「索引 ↔ 偏移」双向换算。纯 Dart，只依赖 dart:core 与 dart:math。
// 严禁引入 package:flutter：本文件要能在纯 dart 环境里单测。
//
// 设计前提：所有换算都是纯函数式的——同样的 spec + groups + index，
// 无论调用多少次、按什么顺序调用，结果完全相同（无状态、无缓存副作用）。
import 'dart:math' as math;

/// 网格的静态尺寸描述。全部尺寸单位与 Flutter 的逻辑像素一致。
class GridSpec {
  const GridSpec({
    required this.crossAxisCount,
    required this.mainAxisExtent,
    this.crossAxisSpacing = 0.0,
    this.mainAxisSpacing = 0.0,
    this.headerExtent = 0.0,
    this.paddingTop = 0.0,
    this.paddingBottom = 0.0,
  })  : assert(crossAxisCount > 0, 'crossAxisCount 必须 > 0'),
        assert(mainAxisExtent >= 0, 'mainAxisExtent 不能为负');

  /// 每行格子数。
  final int crossAxisCount;

  /// 单行高度（行与行之间等高的那一维）。
  final double mainAxisExtent;

  /// 列间距（只影响宽度，不影响纵向换算，保留是为了布局层直接用）。
  final double crossAxisSpacing;

  /// 行间距。
  final double mainAxisSpacing;

  /// 分组头高度，0 表示无分组头。
  final double headerExtent;

  final double paddingTop;
  final double paddingBottom;

  /// 标准库没有「安全除法」这类工具，这里用 max(1, x) 兜底，
  /// 保证即使外部传了非法 0 也不会在 ~/ 上抛 IntegerDivisionByZeroException。
  int get safeCrossAxisCount => crossAxisCount > 0 ? crossAxisCount : 1;

  GridSpec copyWith({
    int? crossAxisCount,
    double? mainAxisExtent,
    double? crossAxisSpacing,
    double? mainAxisSpacing,
    double? headerExtent,
    double? paddingTop,
    double? paddingBottom,
  }) {
    return GridSpec(
      crossAxisCount: crossAxisCount ?? this.crossAxisCount,
      mainAxisExtent: mainAxisExtent ?? this.mainAxisExtent,
      crossAxisSpacing: crossAxisSpacing ?? this.crossAxisSpacing,
      mainAxisSpacing: mainAxisSpacing ?? this.mainAxisSpacing,
      headerExtent: headerExtent ?? this.headerExtent,
      paddingTop: paddingTop ?? this.paddingTop,
      paddingBottom: paddingBottom ?? this.paddingBottom,
    );
  }
}

/// 一个分组。分组头高度可被单独覆盖（有的分组标题是双行）。
class GridGroup {
  const GridGroup({required this.itemCount, this.headerExtentOverride})
      : assert(itemCount >= 0, 'itemCount 不能为负');

  /// 该组条目数（不是行数）。
  final int itemCount;

  /// 为空时回落到 [GridSpec.headerExtent]。
  final double? headerExtentOverride;
}

/// 一个条目占据的纵向区间 [start, end)。
class OffsetSpan {
  const OffsetSpan(this.start, this.end);

  final double start;
  final double end;

  double get extent => end - start;

  @override
  String toString() => 'OffsetSpan($start, $end)';
}

/// 全局索引 ↔ 纵向偏移的核心换算器。
///
/// 内部维护 [mapper]（前缀和 + 二分），它是构造时一次性建好的，
/// 之后只读，所以本类对外的行为与调用顺序、调用次数完全无关。
class GridMetrics {
  GridMetrics({required this.spec, required List<GridGroup> groups})
      : groups = List<GridGroup>.unmodifiable(groups),
        mapper = GridIndexMapper(groups);

  final GridSpec spec;
  final List<GridGroup> groups;

  /// 全局索引 → 组索引/组内索引。拖滚动条时用得到。
  final GridIndexMapper mapper;

  static double _nonNegative(double v) => (v > 0) ? v : 0.0;

  int get _columns => spec.safeCrossAxisCount;

  int _rowsOfItemCount(int itemCount) {
    if (itemCount <= 0) return 0;
    final int c = _columns;
    // 末行不满也算一整行：向上取整。用整数运算避免 double 累积误差。
    return (itemCount + c - 1) ~/ c;
  }

  /// 第 [groupIndex] 组的实际头部高度（含 override，非法值归零）。
  double headerExtentOf(int groupIndex) {
    if (groupIndex < 0 || groupIndex >= groups.length) return 0.0;
    final double? override = groups[groupIndex].headerExtentOverride;
    final double raw = override ?? spec.headerExtent;
    return _nonNegative(raw);
  }

  /// 该组的行数：ceil(itemCount / crossAxisCount)，末行不满也算一整行。
  /// 越界返回 0，不抛异常。
  int rowCountOfGroup(int groupIndex) {
    if (groupIndex < 0 || groupIndex >= groups.length) return 0;
    return _rowsOfItemCount(groups[groupIndex].itemCount);
  }

  int get totalRows {
    int sum = 0;
    for (int i = 0; i < groups.length; i++) {
      sum += _rowsOfItemCount(groups[i].itemCount);
    }
    return sum;
  }

  int get totalItemCount {
    int sum = 0;
    for (int i = 0; i < groups.length; i++) {
      sum += groups[i].itemCount;
    }
    return sum;
  }

  /// 内容总高度 = paddingTop + Σ(头 + 行数*行高) + 组间 mainAxisSpacing + paddingBottom。
  /// 空组（itemCount == 0）不占位、不占头、不产生间距——否则 contentExtent 会虚高，
  /// 直接表现就是滚动条拖到底还能再往下滚一截（或反向回弹）。
  double get contentExtent {
    double cursor = _nonNegative(spec.paddingTop);
    bool firstNonEmpty = true;
    for (int i = 0; i < groups.length; i++) {
      final int rows = rowCountOfGroup(i);
      if (rows <= 0) continue;
      if (!firstNonEmpty) cursor += _nonNegative(spec.mainAxisSpacing);
      cursor += headerExtentOf(i) + rows * _nonNegative(spec.mainAxisExtent);
      firstNonEmpty = false;
    }
    cursor += _nonNegative(spec.paddingBottom);
    return _nonNegative(cursor);
  }

  double _clampOffset(double v, double content) {
    if (v.isNaN) return 0.0;
    if (v <= 0) return 0.0;
    if (v >= content) return content;
    return v;
  }

  /// 全局索引对应的纵向偏移（该条目所在行的顶部）。
  ///
  /// 必须把前面所有组的「头 + 行 + 组间距」全部累加进去：只按
  /// index / columns * rowHeight 算会漏掉所有组头，跳 5000 行时偏出上千像素。
  /// 越界一律钳到 [0, contentExtent]，不抛异常。
  double offsetOfIndex(int globalIndex) {
    final int total = totalItemCount;
    // 空列表（groups 为空或全部 itemCount == 0）没有可定位的内容。
    if (total <= 0) return 0.0;

    final double content = contentExtent;
    if (globalIndex >= total) return content;

    double cursor = _nonNegative(spec.paddingTop);
    if (globalIndex < 0) return _clampOffset(cursor, content);

    int remaining = globalIndex;
    bool firstNonEmpty = true;
    for (int i = 0; i < groups.length; i++) {
      final int rows = rowCountOfGroup(i);
      if (rows <= 0) continue;
      if (!firstNonEmpty) cursor += _nonNegative(spec.mainAxisSpacing);
      cursor += headerExtentOf(i);
      final int count = groups[i].itemCount;
      if (remaining < count) {
        final int row = remaining ~/ _columns;
        return _clampOffset(
          cursor + row * _nonNegative(spec.mainAxisExtent),
          content,
        );
      }
      cursor += rows * _nonNegative(spec.mainAxisExtent);
      remaining -= count;
      firstNonEmpty = false;
    }
    // 理论上不可达（remaining 一定会在某一组内被消化），兜底返回内容末尾。
    return content;
  }

  /// 反向换算：给定纵向偏移，返回该位置上的全局索引。
  ///
  /// 落在组头区间（或组前间距）时返回**该组第一项**：拖拽/跳转的语义是
  /// 「把这段内容滚到可见区」，返回上一组末项会让列表停在头上方的空白处，
  /// 用户看到的是「点了没反应」。
  int indexAtOffset(double offset) {
    final int total = totalItemCount;
    if (total <= 0) return 0;

    final double content = contentExtent;
    final double target = _clampOffset(offset, content);

    double cursor = _nonNegative(spec.paddingTop);
    int base = 0;
    bool firstNonEmpty = true;
    for (int i = 0; i < groups.length; i++) {
      final int rows = rowCountOfGroup(i);
      if (rows <= 0) continue;
      if (!firstNonEmpty) cursor += _nonNegative(spec.mainAxisSpacing);

      final double header = headerExtentOf(i);
      if (target < cursor + header) {
        // 落在组头（或组前的间距）里 → 返回该组首项。
        return base;
      }
      cursor += header;

      final double rowExtent = _nonNegative(spec.mainAxisExtent);
      final double block = rows * rowExtent;
      if (target < cursor + block) {
        int row;
        if (rowExtent <= 0) {
          // 行高为 0 时除法没有意义（0/0 得到 NaN，floor() 会抛），直接取第 0 行。
          row = 0;
        } else {
          row = ((target - cursor) / rowExtent).floor();
        }
        if (row < 0) row = 0;
        if (row > rows - 1) row = rows - 1;
        int local = row * _columns;
        final int count = groups[i].itemCount;
        if (local > count - 1) local = count - 1;
        if (local < 0) local = 0;
        return base + local;
      }

      cursor += block;
      base += groups[i].itemCount;
      firstNonEmpty = false;
    }
    return total - 1;
  }

  /// 条目占据的纵向区间，供 ensureVisible / 滚动条定位使用。
  /// 空列表返回 (0, 0)；越界索引钳到首/尾条目。
  OffsetSpan spanOfIndex(int globalIndex) {
    final int total = totalItemCount;
    if (total <= 0) return const OffsetSpan(0.0, 0.0);

    final int clamped = globalIndex < 0 ? 0 : (globalIndex >= total ? total - 1 : globalIndex);
    final double content = contentExtent;
    final double start = offsetOfIndex(clamped);
    final double rowExtent = _nonNegative(spec.mainAxisExtent);
    final double rawEnd = start + rowExtent;
    // 标准库没有 clampDouble，用 min 替代；再保证 end >= start。
    final double end = math.min(rawEnd, math.max(content, start));
    return OffsetSpan(start, end);
  }

  @override
  String toString() =>
      'GridMetrics(rows: $totalRows, items: $totalItemCount, extent: $contentExtent)';
}

/// 全局索引 ↔ (组索引, 组内索引) 的映射器。
///
/// 内部是前缀和数组 + 二分查找。为什么不线性扫：5 万项的列表在滚动时
/// 每次重建都是 O(n)，一帧内扫 5 万次会直接掉帧；二分是 O(log n)，
/// 一次滚动里调用几百次也不过是几百次 17 步的循环。
class GridIndexMapper {
  GridIndexMapper(List<GridGroup> groups) {
    rebuild(groups);
  }

  /// _prefixEnd[i] = 前 i 组（含第 i 组）条目数之和，即第 i 组的「排他末位」。
  List<int> _prefixEnd = const <int>[];
  int _total = 0;
  int _groupCount = 0;

  int get totalItemCount => _total;
  int get groupCount => _groupCount;

  /// 插入/删除分组后显式重建前缀和。
  void rebuild(List<GridGroup> groups) {
    final List<int> ends = List<int>.filled(groups.length, 0, growable: false);
    int acc = 0;
    for (int i = 0; i < groups.length; i++) {
      final int c = groups[i].itemCount > 0 ? groups[i].itemCount : 0;
      acc += c;
      ends[i] = acc;
    }
    _prefixEnd = ends;
    _total = acc;
    _groupCount = groups.length;
  }

  int _clampIndex(int globalIndex) {
    if (globalIndex < 0) return 0;
    if (globalIndex >= _total) return _total - 1;
    return globalIndex;
  }

  /// 全局索引所属组。空列表返回 -1。
  int globalToGroup(int globalIndex) {
    if (_groupCount <= 0 || _total <= 0) return -1;
    final int i = _clampIndex(globalIndex);

    // 二分：找第一个满足 _prefixEnd[mid] > i 的组。
    int lo = 0;
    int hi = _groupCount - 1;
    int ans = _groupCount - 1;
    while (lo <= hi) {
      final int mid = (lo + hi) >> 1;
      if (_prefixEnd[mid] > i) {
        ans = mid;
        hi = mid - 1;
      } else {
        lo = mid + 1;
      }
    }
    return ans;
  }

  /// 全局索引在本组内的局部索引。空列表返回 0。
  int globalToLocal(int globalIndex) {
    final int g = globalToGroup(globalIndex);
    if (g < 0) return 0;
    final int i = _clampIndex(globalIndex);
    final int base = (g == 0) ? 0 : _prefixEnd[g - 1];
    final int local = i - base;
    return local < 0 ? 0 : local;
  }

  /// 第 [groupIndex] 组的首项全局索引（拖拽「跳到这一屏」用）。
  /// 空列表返回 0；越界钳到最后一组的组首。
  int globalIndexOfGroup(int groupIndex) {
    if (_groupCount <= 0 || _total <= 0) return 0;
    int g = groupIndex;
    if (g < 0) g = 0;
    if (g > _groupCount - 1) g = _groupCount - 1;
    return (g == 0) ? 0 : _prefixEnd[g - 1];
  }

  @override
  String toString() => 'GridIndexMapper(groups: $_groupCount, items: $_total)';
}
