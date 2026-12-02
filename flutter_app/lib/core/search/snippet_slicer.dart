// file: lib/core/search/snippet_slicer.dart

import 'highlight_span.dart';

/// 省略号位置标记：哪一侧被截断了。
class SnippetEllipsis {
  const SnippetEllipsis({required this.leading, required this.trailing});

  /// 前面有截断 → 在显示文本前放 ellipsisChar。
  final bool leading;

  /// 后面有截断 → 在显示文本后放 ellipsisChar。
  final bool trailing;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SnippetEllipsis &&
          other.leading == leading &&
          other.trailing == trailing);

  @override
  int get hashCode => leading.hashCode ^ (trailing.hashCode * 31);

  @override
  String toString() => 'SnippetEllipsis(leading: $leading, trailing: $trailing)';
}

/// 一条摘要结果。text 是最终显示文本，spans 已平移到 text 坐标系。
class Snippet {
  const Snippet({
    required this.text,
    required this.spans,
    required this.ellipsis,
  });

  /// 最终显示文本（已含省略号）。
  final String text;

  /// 平移到 text 坐标系后的高亮区间，已 normalize。
  final List<HighlightSpan> spans;

  final SnippetEllipsis ellipsis;

  /// 便于用例断言：把高亮部分用 [] 括起来的字符串。
  /// 相邻高亮之间不会重复插入括号（合并后只保留一段）。
  String debugMarked() {
    final buffer = StringBuffer();
    var cursor = 0;
    for (final span in spans) {
      if (span.start > cursor) {
        buffer.write(text.substring(cursor, span.start));
      }
      buffer.write('[');
      buffer.write(text.substring(span.start, span.end));
      buffer.write(']');
      cursor = span.end;
    }
    if (cursor < text.length) {
      buffer.write(text.substring(cursor));
    }
    return buffer.toString();
  }
}

/// 纯函数式摘要切片器：只依赖 dart:core，不碰 Widget / IO / 时间。
class SnippetSlicer {
  const SnippetSlicer({
    this.contextBefore = 12,
    this.contextAfter = 24,
    this.ellipsisChar = '…',
  });

  /// 窗口前文的最大 UTF-16 code unit 数（>= 0）。
  final int contextBefore;

  /// 窗口后文的最大 UTF-16 code unit 数（>= 0）。
  final int contextAfter;

  /// 省略号占位符。按实际 UTF-16 长度参与区间平移。
  final String ellipsisChar;

  int get _ellipsisLen => ellipsisChar.length;

  /// 以 normalize 后第一个 span 的 start 为锚点开窗。
  /// spans 可为空：无命中时返回纯截断。
  Snippet slice(String source, List<HighlightSpan> spans) {
    final units = source.codeUnits;
    final safeLen = _safeSourceEnd(units);

    if (safeLen == 0 || source.trim().isEmpty) {
      return Snippet(
        text: '',
        spans: List<HighlightSpan>.unmodifiable(const <HighlightSpan>[]),
        ellipsis: const SnippetEllipsis(leading: false, trailing: false),
      );
    }

    // 越界 span 先归一：end > source.length 裁到 source.length。
    final normalized = normalizeSpans(spans, limit: source.length);

    if (normalized.isEmpty) {
      var winStart = 0;
      var winEnd = _snapEnd(
        _clampInt(contextBefore + contextAfter, 0, safeLen),
        units,
        safeLen,
      );
      winStart = _snapStart(winStart, units);
      if (winStart > winEnd) {
        winStart = winEnd;
      }
      return Snippet(
        text: source.substring(winStart, winEnd),
        spans: List<HighlightSpan>.unmodifiable(const <HighlightSpan>[]),
        ellipsis: SnippetEllipsis(
          leading: winStart > 0,
          trailing: winEnd < safeLen,
        ),
      );
    }

    final anchorSpan = normalized.first;
    final anchor = anchorSpan.start;
    final budget = contextBefore + anchorSpan.length + contextAfter;

    var winStart = anchor - contextBefore;
    if (winStart < 0) {
      winStart = 0;
    }
    var winEnd = winStart + budget;
    if (winEnd > safeLen) {
      winEnd = safeLen;
    }

    // 左对齐修正：右端已到文末时，尽量把窗口吃满预算，但 winStart >= 0。
    if (winEnd == safeLen) {
      final candidate = safeLen - budget;
      if (candidate >= 0 && candidate < winStart) {
        winStart = candidate;
      }
    }

    winStart = _snapStart(winStart, units);
    winEnd = _snapEnd(winEnd, units, safeLen);
    if (winStart > winEnd) {
      winStart = winEnd;
    }

    // 与窗口相交但未完整包含的 span：在 2 倍预算内整体并入，否则整体丢弃。
    // 绝不产生半截高亮。
    final maxWindow = budget * 2;
    for (final span in normalized) {
      if (span.end <= winStart || span.start >= winEnd) {
        continue;
      }
      if (span.start >= winStart && span.end <= winEnd) {
        continue;
      }
      if (span.end > safeLen) {
        continue;
      }
      var nextStart = span.start < winStart ? span.start : winStart;
      var nextEnd = span.end > winEnd ? span.end : winEnd;
      nextStart = _snapStart(nextStart, units);
      nextEnd = _snapEnd(nextEnd, units, safeLen);
      if (nextEnd - nextStart <= maxWindow) {
        if (nextStart < winStart) {
          winStart = nextStart;
        }
        if (nextEnd > winEnd) {
          winEnd = nextEnd;
        }
      }
    }

    // 并入后再兜一次快照，禁止窗口边界落在代理对中间。
    winEnd = _snapEnd(winEnd, units, safeLen);
    winStart = _snapStart(winStart, units);
    if (winStart > winEnd) {
      winStart = winEnd;
    }

    // 先按纯文本切片，再把 span 平移 -winStart；省略号最后才拼。
    final translated = <HighlightSpan>[];
    for (final span in normalized) {
      if (span.start >= winStart && span.end <= winEnd) {
        translated.add(
          HighlightSpan(span.start - winStart, span.end - winStart),
        );
      }
    }

    final plain = source.substring(winStart, winEnd);
    final leading = winStart > 0;
    final trailing = winEnd < safeLen;
    final shift = leading ? _ellipsisLen : 0;

    final buffer = StringBuffer();
    if (leading) {
      buffer.write(ellipsisChar);
    }
    buffer.write(plain);
    if (trailing) {
      buffer.write(ellipsisChar);
    }

    // leading 省略号占据 _ellipsisLen 个 code unit，所有 span 整体右移。
    // trailing 省略号在末尾，不影响已有 span。
    final finalSpans = <HighlightSpan>[];
    for (final span in translated) {
      finalSpans.add(HighlightSpan(span.start + shift, span.end + shift));
    }

    return Snippet(
      text: buffer.toString(),
      spans: List<HighlightSpan>.unmodifiable(finalSpans),
      ellipsis: SnippetEllipsis(leading: leading, trailing: trailing),
    );
  }
}

// ---------- 仅 dart:core 的纯工具函数 ----------

int _clampInt(int value, int min, int max) {
  if (value < min) return min;
  if (value > max) return max;
  return value;
}

bool _isHigh(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

bool _isLow(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

/// 去掉末尾孤立代理后的有效长度。
/// 末尾孤立高代理直接丢弃；末尾孤立低代理（前面不是高代理）也丢弃。
int _safeSourceEnd(List<int> units) {
  var end = units.length;
  while (end > 0) {
    final last = units[end - 1];
    if (_isHigh(last)) {
      end -= 1;
      continue;
    }
    if (_isLow(last)) {
      if (end >= 2 && _isHigh(units[end - 2])) {
        break;
      }
      end -= 1;
      continue;
    }
    break;
  }
  return end;
}

/// 起点落在低代理上：前面有高代理则回退 1 保住整对；
/// 孤立低代理则前进 1 跳过，避免窗口内出现孤立代理。
int _snapStart(int pos, List<int> units) {
  if (pos <= 0) return 0;
  if (pos >= units.length) return units.length;
  final unit = units[pos];
  if (_isLow(unit)) {
    if (pos > 0 && _isHigh(units[pos - 1])) {
      return pos - 1;
    }
    return pos + 1;
  }
  return pos;
}

/// 终点若切在代理对中间（units[pos] 是低代理且 units[pos-1] 是高代理），
/// 前进 1 把低代理纳入；若窗口内末尾留下孤立高代理，回退 1 丢掉它。
int _snapEnd(int pos, List<int> units, int safeLen) {
  if (pos >= safeLen) return safeLen;
  if (pos <= 0) return 0;
  if (_isLow(units[pos]) && _isHigh(units[pos - 1])) {
    return pos + 1 > safeLen ? safeLen : pos + 1;
  }
  if (_isHigh(units[pos - 1])) {
    return pos - 1;
  }
  return pos;
}
