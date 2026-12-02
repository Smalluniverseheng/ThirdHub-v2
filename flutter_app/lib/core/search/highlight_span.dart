// file: lib/core/search/highlight_span.dart

import 'package:flutter/material.dart';

/// 命中区间 [start, end)。
class _Hit {
  const _Hit(this.start, this.end);
  final int start;
  final int end;
}

/// 构建关键词高亮 TextSpan 列表（纯函数，不碰 widget）。
///
/// - 大小写不敏感匹配；重叠/相邻命中合并成一段，不产生重叠 span。
/// - 关键词为空 / 空串 / 纯空白时返回单段 [base]。
/// - span 数达到 [maxSpans] 时放弃后续切分，剩余部分作为一段 [base] 输出。
/// - 不产生空字符串 span（`TextSpan(text: '')` 会干扰选区）。
List<TextSpan> buildHighlightSpans({
  required String text,
  required List<String> keywords,
  required TextStyle base,
  required TextStyle hit,
  int maxSpans = 200,
}) {
  final normalized = <String>[];
  for (final kw in keywords) {
    final trimmed = kw.trim();
    if (trimmed.isEmpty) continue;
    normalized.add(trimmed.toLowerCase());
  }
  if (normalized.isEmpty || text.isEmpty) {
    return [TextSpan(text: text, style: base)];
  }

  final lower = text.toLowerCase();
  final hits = <_Hit>[];
  for (final kw in normalized) {
    var from = 0;
    while (true) {
      final idx = lower.indexOf(kw, from);
      if (idx < 0) break;
      hits.add(_Hit(idx, idx + kw.length));
      from = idx + 1;
    }
  }
  if (hits.isEmpty) {
    return [TextSpan(text: text, style: base)];
  }

  hits.sort((a, b) => a.start.compareTo(b.start));
  final merged = <_Hit>[];
  for (final h in hits) {
    if (merged.isEmpty) {
      merged.add(h);
      continue;
    }
    final last = merged.last;
    if (h.start <= last.end) {
      if (h.end > last.end) {
        merged[merged.length - 1] = _Hit(last.start, h.end);
      }
    } else {
      merged.add(h);
    }
  }

  final spans = <TextSpan>[];
  var cursor = 0;
  for (final m in merged) {
    if (spans.length >= maxSpans) break;
    if (m.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, m.start), style: base));
      cursor = m.start;
      if (spans.length >= maxSpans) break;
    }
    spans.add(TextSpan(text: text.substring(m.start, m.end), style: hit));
    cursor = m.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor), style: base));
  }
  return spans;
}
