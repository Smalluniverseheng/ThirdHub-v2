// file: lib/core/search/highlight_span.dart

/// 一段命中高亮。[start, end) 为 UTF-16 下标，必须满足 0 <= start < end <= text.length。
class HighlightSpan {
  const HighlightSpan(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HighlightSpan && other.start == start && other.end == end);

  @override
  int get hashCode => start.hashCode ^ (end.hashCode * 31);

  @override
  String toString() => 'HighlightSpan($start, $end)';
}

/// 把区间列表整理成升序、互不重叠的规范形。
///
/// 口径写死：相交或相接（prev.end == cur.start）一律合并。
/// 相邻两段高亮在视觉上连成一片，不合并会在两条背景色之间留下 1px 缝。
/// 完全相同的区间合并后只保留一个。
///
/// 纯函数：不修改 raw；返回 List.unmodifiable。
/// 丢弃 start < 0 / end <= start / start >= limit 的非法区间（静默，不抛）。
/// end > limit 的区间裁到 limit；裁完若 end <= start 同样丢弃。
List<HighlightSpan> normalizeSpans(List<HighlightSpan> raw, {required int limit}) {
  if (limit <= 0) {
    return List<HighlightSpan>.unmodifiable(const <HighlightSpan>[]);
  }

  final valid = <HighlightSpan>[];
  for (final span in raw) {
    if (span.start < 0 || span.end <= span.start || span.start >= limit) {
      continue;
    }
    final clippedEnd = span.end > limit ? limit : span.end;
    if (clippedEnd <= span.start) {
      continue;
    }
    valid.add(HighlightSpan(span.start, clippedEnd));
  }

  if (valid.isEmpty) {
    return List<HighlightSpan>.unmodifiable(const <HighlightSpan>[]);
  }

  valid.sort((a, b) {
    final byStart = a.start.compareTo(b.start);
    return byStart != 0 ? byStart : a.end.compareTo(b.end);
  });

  final merged = <HighlightSpan>[];
  var current = valid.first;
  for (var i = 1; i < valid.length; i++) {
    final next = valid[i];
    if (next.start <= current.end) {
      if (next.end > current.end) {
        current = HighlightSpan(current.start, next.end);
      }
    } else {
      merged.add(current);
      current = next;
    }
  }
  merged.add(current);

  return List<HighlightSpan>.unmodifiable(merged);
}
