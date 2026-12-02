// file: lib/core/text/paragraph_block.dart

/// 不可变的正文块。偏移量一律按 UTF-16 code unit 计，与 String.length 对齐。
class TextBlock {
  const TextBlock({
    required this.index,
    required this.text,
    required this.charOffset,
    required this.charLength,
    this.isHeading = false,
  });

  final int index;
  final String text;
  final int charOffset;
  final int charLength;
  final bool isHeading;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TextBlock &&
          other.index == index &&
          other.text == text &&
          other.charOffset == charOffset &&
          other.charLength == charLength &&
          other.isHeading == isHeading;

  @override
  int get hashCode =>
      Object.hash(index, text, charOffset, charLength, isHeading);

  @override
  String toString() =>
      'TextBlock(index: $index, offset: $charOffset, length: $charLength, isHeading: $isHeading)';
}

/// 把整篇正文切成连续、无重叠、可逐字符还原的 [TextBlock]。
class TextBlockSplitter {
  const TextBlockSplitter({this.targetChars = 800, this.maxChars = 1200});

  final int targetChars;
  final int maxChars;

  List<TextBlock> call(String text) =>
      split(text, targetChars: targetChars, maxChars: maxChars);

  static List<TextBlock> split(
    String text, {
    int targetChars = 800,
    int maxChars = 1200,
  }) {
    final int limit = maxChars < 2 ? 2 : maxChars;
    final int target = targetChars < 1
        ? 1
        : (targetChars > limit ? limit : targetChars);
    final int length = text.length;
    if (length == 0) return const <TextBlock>[];

    final List<int> paragraphBreaks = <int>[];
    final List<int> lineBreaks = <int>[];
    final List<int> punctuationBreaks = <int>[];
    _collectBreaks(text, paragraphBreaks, lineBreaks, punctuationBreaks);

    final List<TextBlock> blocks = <TextBlock>[];
    int start = 0;
    int index = 0;
    while (start < length) {
      final int windowEnd = start + limit > length ? length : start + limit;
      final int aim = start + target;

      int? cut = _pick(paragraphBreaks, start, windowEnd, aim);
      cut ??= _pick(lineBreaks, start, windowEnd, aim);
      cut ??= _pick(punctuationBreaks, start, windowEnd, aim);
      cut ??= windowEnd;
      cut = _safeCut(text, start, cut);

      final String chunk = text.substring(start, cut);
      blocks.add(
        TextBlock(
          index: index,
          text: chunk,
          charOffset: start,
          charLength: chunk.length,
          isHeading: _looksLikeHeading(chunk),
        ),
      );
      index += 1;
      start = cut;
    }
    return blocks;
  }

  /// 收集三类可切点：段落分隔之后、单行换行之后、标点之后。
  static void _collectBreaks(
    String text,
    List<int> paragraphBreaks,
    List<int> lineBreaks,
    List<int> punctuationBreaks,
  ) {
    final int length = text.length;
    int i = 0;
    while (i < length) {
      final int unit = text.codeUnitAt(i);
      if (unit == 10) {
        int? secondNewline;
        final int j = i + 1;
        if (j < length &&
            text.codeUnitAt(j) == 13 &&
            j + 1 < length &&
            text.codeUnitAt(j + 1) == 10) {
          secondNewline = j + 1;
        } else if (j < length && text.codeUnitAt(j) == 10) {
          secondNewline = j;
        }
        if (secondNewline != null) {
          paragraphBreaks.add(secondNewline + 1);
          i = secondNewline + 1;
        } else {
          lineBreaks.add(i + 1);
          i += 1;
        }
        continue;
      }
      if (_isPunctuation(unit)) punctuationBreaks.add(i + 1);
      i += 1;
    }
  }

  static bool _isPunctuation(int unit) =>
      unit == 0x3002 || // 。
      unit == 0xFF01 || // ！
      unit == 0xFF1F || // ？
      unit == 0xFF1B || // ；
      unit == 0x2026; // …

  /// 在 (start, windowEnd] 内优先取不超过 aim 的最右切点，否则取最左的越界切点。
  static int? _pick(List<int> positions, int start, int windowEnd, int aim) {
    if (positions.isEmpty) return null;
    int k = _lowerBound(positions, start + 1);
    if (k >= positions.length || positions[k] > windowEnd) return null;

    int? beforeAim;
    int? afterAim;
    while (k < positions.length && positions[k] <= windowEnd) {
      final int position = positions[k];
      if (position <= aim) {
        beforeAim = position;
        k += 1;
      } else {
        afterAim = position;
        break;
      }
    }
    return beforeAim ?? afterAim;
  }

  static int _lowerBound(List<int> sorted, int value) {
    int lo = 0;
    int hi = sorted.length;
    while (lo < hi) {
      final int mid = lo + ((hi - lo) >> 1);
      if (sorted[mid] < value) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// 硬截断可能落在代理对中间；回退一个 code unit 保证 emoji 不被切坏。
  static int _safeCut(String text, int start, int proposed) {
    int cut = proposed;
    if (cut > start && cut < text.length) {
      final int previous = text.codeUnitAt(cut - 1);
      final int next = text.codeUnitAt(cut);
      if (previous >= 0xD800 &&
          previous <= 0xDBFF &&
          next >= 0xDC00 &&
          next <= 0xDFFF) {
        cut -= 1;
      }
    }
    if (cut <= start) cut = start + 1;
    return cut;
  }

  static bool _looksLikeHeading(String chunk) {
    int i = 0;
    while (i < chunk.length) {
      final int unit = chunk.codeUnitAt(i);
      if (unit == 32 ||
          unit == 9 ||
          unit == 10 ||
          unit == 13 ||
          unit == 0x3000) {
        i += 1;
      } else {
        break;
      }
    }
    return i + 1 < chunk.length &&
        chunk.codeUnitAt(i) == 35 &&
        (chunk.codeUnitAt(i + 1) == 32 || chunk.codeUnitAt(i + 1) == 9);
  }
}
