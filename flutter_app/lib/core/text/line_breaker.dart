// file: lib/core/text/line_breaker.dart

import 'kinsoku.dart';

/// 一行的偏移区间，左闭右开 `[start, end)`，单位为 UTF-16 code unit。
class LineRange {
  const LineRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start;

  @override
  String toString() => 'LineRange($start, $end)';
}

/// 折行结果。[lines] 不可变。
class LineBreakResult {
  LineBreakResult({
    required List<LineRange> lines,
    this.overflowed = false,
    this.forbiddenFallbacks = 0,
  }) : lines = List<LineRange>.unmodifiable(lines);

  /// 每行的 `[start, end)`，按 start 升序、互不重叠。
  final List<LineRange> lines;

  /// 是否出现过「单字超宽」的强制切。
  final bool overflowed;

  /// 触发过多少次禁则回退（初选断点违规、被迫前移）。
  final int forbiddenFallbacks;

  int get lineCount => lines.length;

  @override
  String toString() => 'LineBreakResult(lineCount: $lineCount, '
      'overflowed: $overflowed, forbiddenFallbacks: $forbiddenFallbacks)';
}

/// 纯函数式断行器：只决定「在哪切」，宽度由 [measure] 注入。
class LineBreaker {
  LineBreaker({
    required this.measure,
    this.hardBreakChars = '\n',
    this.maxBacktrack = 8,
  });

  /// 宽度测量函数，调用方自行包 `TextPainter`。
  final double Function(String text) measure;

  /// 无条件断行的字符，本身不计宽、也不进任何行。
  final String hardBreakChars;

  /// 禁则回退的最大扫描步数，防止整段句读时退到行首再退成死循环。
  final int maxBacktrack;

  /// 浮点累加的容差，避免 0.1+0.2 累积误差把「刚好放下」判成溢出。
  static const double _epsilon = 1e-9;

  /// 折行。[maxWidth] <= 0 时整段当一行，不抛异常。
  LineBreakResult breakLines(String text, double maxWidth) {
    if (text.isEmpty) {
      return LineBreakResult(lines: const <LineRange>[]);
    }
    if (maxWidth <= 0) {
      return LineBreakResult(lines: <LineRange>[LineRange(0, text.length)]);
    }

    // 一次折行内共享缓存：同一字符只量一次。
    final _ClusterMeasurer measurer = _ClusterMeasurer(measure);
    final List<LineRange> lines = <LineRange>[];
    bool overflowed = false;
    int fallbacks = 0;
    int paragraphStart = 0;

    for (int i = 0; i <= text.length; i++) {
      if (i < text.length && !_isHardBreak(text[i])) {
        continue;
      }
      if (i > paragraphStart) {
        final _ParagraphResult result =
            _breakParagraph(text, paragraphStart, i, maxWidth, measurer);
        lines.addAll(result.lines);
        overflowed = overflowed || result.overflowed;
        fallbacks += result.forbiddenFallbacks;
      }
      paragraphStart = i + 1;
    }

    return LineBreakResult(
      lines: lines,
      overflowed: overflowed,
      forbiddenFallbacks: fallbacks,
    );
  }

  bool _isHardBreak(String unit) => hardBreakChars.contains(unit);

  _ParagraphResult _breakParagraph(
    String text,
    int start,
    int end,
    double maxWidth,
    _ClusterMeasurer measurer,
  ) {
    final List<LineRange> lines = <LineRange>[];
    bool overflowed = false;
    int fallbacks = 0;
    int lineStart = start;

    while (lineStart < end) {
      int cursor = lineStart;
      int lastFit = lineStart;
      double width = 0;

      // 逐字符累加，直到放下一个字符就会超宽。
      while (cursor < end) {
        final int clusterEnd = _clusterEnd(text, cursor, end);
        final double clusterWidth = measurer.widthOf(text, cursor, clusterEnd);
        if (width + clusterWidth > maxWidth + _epsilon) {
          break;
        }
        width += clusterWidth;
        cursor = clusterEnd;
        lastFit = cursor;
      }

      if (cursor >= end) {
        lines.add(LineRange(lineStart, end));
        break;
      }

      int lineEnd;
      if (lastFit == lineStart) {
        // 第一个字符就超宽：必须切出来，否则原地打转。
        lineEnd = _clusterEnd(text, lineStart, end);
        overflowed = true;
      } else {
        final bool forbidden = Kinsoku.isForbiddenBreak(text, lastFit);
        if (forbidden) {
          fallbacks += 1;
        }
        lineEnd = _resolveBreak(text, lineStart, lastFit);
      }

      // 行尾空白并入本行，避免出现只有空格的空行。
      while (lineEnd < end && _isTrailingSpace(text[lineEnd])) {
        lineEnd += 1;
      }

      lines.add(LineRange(lineStart, lineEnd));
      lineStart = lineEnd;
    }

    return _ParagraphResult(lines, overflowed, fallbacks);
  }

  /// 从 [lastFit] 往前找合规断点；找不到就退回 [lastFit] 强制断。
  int _resolveBreak(String text, int lineStart, int lastFit) {
    if (!Kinsoku.isForbiddenBreak(text, lastFit)) {
      return lastFit;
    }
    int candidate = lastFit;
    int steps = 0;
    while (steps < maxBacktrack) {
      candidate -= 1;
      if (candidate <= lineStart) {
        break;
      }
      if (!Kinsoku.isForbiddenBreak(text, candidate)) {
        return candidate;
      }
      steps += 1;
    }
    return lastFit;
  }

  /// 以 [start] 起始的字符簇结束偏移：代理对算一簇（宽 2 个 code unit）。
  int _clusterEnd(String text, int start, int limit) {
    if (start + 1 < limit &&
        Kinsoku.isHighSurrogate(text.codeUnitAt(start)) &&
        Kinsoku.isLowSurrogate(text.codeUnitAt(start + 1))) {
      return start + 2;
    }
    return start + 1;
  }

  /// 可并入上一行的行尾空白：半角空格、全角空格、水平制表符。
  static bool _isTrailingSpace(String unit) =>
      unit == ' ' || unit == '\u3000' || unit == '\t';
}

/// 单段（不含硬断字符）的折行结果。
class _ParagraphResult {
  const _ParagraphResult(this.lines, this.overflowed, this.forbiddenFallbacks);

  final List<LineRange> lines;
  final bool overflowed;
  final int forbiddenFallbacks;
}

/// 字符簇宽度缓存：同一次折行里同一个簇只调用一次 [measure]。
class _ClusterMeasurer {
  _ClusterMeasurer(this._measure);

  final double Function(String text) _measure;
  final Map<String, double> _cache = <String, double>{};

  /// 量 `text[start, end)` 这一簇的宽度，同串只量一次。
  double widthOf(String text, int start, int end) {
    final String key = text.substring(start, end);
    final double? cached = _cache[key];
    if (cached != null) {
      return cached;
    }
    final double width = _measure(key);
    _cache[key] = width;
    return width;
  }
}
