// file: lib/core/text/selection_range.dart

import 'paragraph_block.dart';

/// 文档级字符区间（UTF-16 code unit）。构造时即纠正 start > end 与负偏移。
class GlobalRange {
  const GlobalRange(int a, int b)
      : start = a <= b ? (a < 0 ? 0 : a) : (b < 0 ? 0 : b),
        end = a <= b ? (b < 0 ? 0 : b) : (a < 0 ? 0 : a);

  final int start;
  final int end;

  bool get isEmpty => start == end;
  int get length => end - start;

  GlobalRange clampTo(int length) {
    final int max = length < 0 ? 0 : length;
    final int s = start < max ? (start < 0 ? 0 : start) : max;
    final int e = end < max ? (end < 0 ? 0 : end) : max;
    return GlobalRange(s, e);
  }

  GlobalRange merge(GlobalRange other) {
    final int s = start < other.start ? start : other.start;
    final int e = end > other.end ? end : other.end;
    return GlobalRange(s, e);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is GlobalRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'GlobalRange($start, $end)';
}

/// 全局选区与块局部区间之间的纯函数换算。
class SelectionMath {
  const SelectionMath._();

  /// 块内局部区间 -> 全局区间；空区间返回 null。
  static GlobalRange? fromBlockRange(
    TextBlock block,
    int localStart,
    int localEnd,
  ) {
    final int length = block.charLength;
    int s = localStart < 0 ? 0 : (localStart > length ? length : localStart);
    int e = localEnd < 0 ? 0 : (localEnd > length ? length : localEnd);
    if (s > e) {
      final int tmp = s;
      s = e;
      e = tmp;
    }
    if (s == e) return null;
    return GlobalRange(block.charOffset + s, block.charOffset + e);
  }

  /// 全局区间在该块内的局部区间；不相交或空选区返回 (-1, -1)。
  static (int, int) toBlockLocal(TextBlock block, GlobalRange range) {
    final int blockStart = block.charOffset;
    final int blockEnd = block.charOffset + block.charLength;
    final int s = range.start > blockStart ? range.start : blockStart;
    final int e = range.end < blockEnd ? range.end : blockEnd;
    if (s >= e) return (-1, -1);
    return (s - blockStart, e - blockStart);
  }

  /// 把跨块选区拆成按文档顺序排列的每块局部区间。
  static List<({int block, int start, int end})> split(
    GlobalRange range,
    List<TextBlock> blocks,
  ) {
    final List<({int block, int start, int end})> result =
        <({int block, int start, int end})>[];
    if (blocks.isEmpty || range.isEmpty) return result;
    for (final TextBlock block in blocks) {
      final (int start, int end) = toBlockLocal(block, range);
      if (start == -1) continue;
      result.add((block: block.index, start: start, end: end));
    }
    return result;
  }
}
