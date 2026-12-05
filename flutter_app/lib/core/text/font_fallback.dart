// file: lib/core/text/font_fallback.dart
import 'dart:core';

/// 一个候选字体：名字、是否 emoji 字体、以及闭区间覆盖表。
///
/// 构造时即丢弃 start > end 的脏区间、排序并合并相邻/重叠区间；
/// 构造完成后区间表不可变，查询走二分（O(log k)）。
class FontFace {
  FontFace({
    required String name,
    required List<(int start, int end)> intervals,
    this.isEmoji = false,
  })  : name = name.trim(),
        _intervals = _normalize(intervals),
        badIntervalCount = _countBad(intervals);

  /// 去空白后的字体名；空白名会被求解器丢弃。
  final String name;
  final bool isEmoji;

  final List<(int start, int end)> _intervals;

  /// 构造时丢弃的非法区间数量（start > end）。
  final int badIntervalCount;

  /// 只读覆盖区间（闭区间，已排序合并）。
  List<(int start, int end)> get intervals => _intervals;

  static const int _maxInt = 0x7fffffffffffffff;

  static int _countBad(List<(int start, int end)> intervals) {
    var count = 0;
    for (final iv in intervals) {
      if (iv.$1 > iv.$2) count++;
    }
    return count;
  }

  static List<(int start, int end)> _normalize(
      List<(int start, int end)> intervals) {
    final valid = <(int start, int end)>[];
    for (final iv in intervals) {
      if (iv.$1 > iv.$2) continue;
      valid.add(iv);
    }
    if (valid.isEmpty) return List.unmodifiable(<(int start, int end)>[]);
    valid.sort((a, b) {
      final byStart = a.$1.compareTo(b.$1);
      return byStart != 0 ? byStart : a.$2.compareTo(b.$2);
    });
    final merged = <(int start, int end)>[valid.first];
    for (var i = 1; i < valid.length; i++) {
      final iv = valid[i];
      final last = merged[merged.length - 1];
      final touches = iv.$1 <= last.$2 ||
          (last.$2 < _maxInt && iv.$1 == last.$2 + 1);
      if (touches) {
        if (iv.$2 > last.$2) {
          merged[merged.length - 1] = (last.$1, iv.$2);
        }
      } else {
        merged.add(iv);
      }
    }
    return List.unmodifiable(merged);
  }

  /// 该字体是否覆盖码点 [cp]（二分查找）。
  bool covers(int cp) {
    var lo = 0;
    var hi = _intervals.length - 1;
    while (lo <= hi) {
      final mid = lo + ((hi - lo) >> 1);
      final iv = _intervals[mid];
      if (cp < iv.$1) {
        hi = mid - 1;
      } else if (cp > iv.$2) {
        lo = mid + 1;
      } else {
        return true;
      }
    }
    return false;
  }

  @override
  bool operator ==(Object other) =>
      other is FontFace &&
      other.name == name &&
      other.isEmoji == isEmoji &&
      other.badIntervalCount == badIntervalCount &&
      _sameIntervals(other._intervals, _intervals);

  static bool _sameIntervals(
      List<(int start, int end)> a, List<(int start, int end)> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].$1 != b[i].$1 || a[i].$2 != b[i].$2) return false;
    }
    return true;
  }

  @override
  int get hashCode {
    var h = Object.hash(name, isEmoji, _intervals.length, badIntervalCount);
    for (final iv in _intervals) {
      h = Object.hash(h, iv.$1, iv.$2);
    }
    return h;
  }

  @override
  String toString() =>
      'FontFace(name:$name, isEmoji:$isEmoji, intervals:$_intervals, '
      'badIntervals:$badIntervalCount)';
}

/// 一段连续、同字体的文本。同时携带码点域与 UTF-16 码元域的左右开区间。
class FallbackRun {
  const FallbackRun({
    required this.startCodePoint,
    required this.endCodePoint,
    required this.startUtf16,
    required this.endUtf16,
    required this.font,
  });

  final int startCodePoint;
  final int endCodePoint;
  final int startUtf16;
  final int endUtf16;

  /// 为 null 表示该簇一个字体都覆盖不了（上层画豆腐块）。
  final String? font;

  int get codePointCount => endCodePoint - startCodePoint;
  int get utf16Length => endUtf16 - startUtf16;
  bool get isMissing => font == null;

  @override
  bool operator ==(Object other) =>
      other is FallbackRun &&
      other.startCodePoint == startCodePoint &&
      other.endCodePoint == endCodePoint &&
      other.startUtf16 == startUtf16 &&
      other.endUtf16 == endUtf16 &&
      other.font == font;

  @override
  int get hashCode =>
      Object.hash(startCodePoint, endCodePoint, startUtf16, endUtf16, font);

  @override
  String toString() => 'FallbackRun(cp[$startCodePoint,$endCodePoint), '
      'utf16[$startUtf16,$endUtf16), font:$font)';
}

/// 求解过程的可诊断计数。字段固定，toString 逐字段确定。
class FontFallbackDiagnostics {
  const FontFallbackDiagnostics({
    required this.badFonts,
    required this.duplicateFonts,
    required this.badIntervals,
    required this.loneSurrogates,
    required this.truncated,
    required this.totalCodePoints,
    required this.sourceCodePoints,
    required this.totalClusters,
    required this.coveredClusters,
    required this.missingClusters,
  });

  final int badFonts;
  final int duplicateFonts;
  final int badIntervals;
  final int loneSurrogates;
  final bool truncated;

  /// 实际参与求解的码点数（截断后），等于 runs 覆盖的码点总数。
  final int totalCodePoints;

  /// 净化（孤立代理替换）后、截断前的码点数。
  final int sourceCodePoints;
  final int totalClusters;
  final int coveredClusters;
  final int missingClusters;

  @override
  bool operator ==(Object other) =>
      other is FontFallbackDiagnostics &&
      other.badFonts == badFonts &&
      other.duplicateFonts == duplicateFonts &&
      other.badIntervals == badIntervals &&
      other.loneSurrogates == loneSurrogates &&
      other.truncated == truncated &&
      other.totalCodePoints == totalCodePoints &&
      other.sourceCodePoints == sourceCodePoints &&
      other.totalClusters == totalClusters &&
      other.coveredClusters == coveredClusters &&
      other.missingClusters == missingClusters;

  @override
  int get hashCode => Object.hash(
        badFonts,
        duplicateFonts,
        badIntervals,
        loneSurrogates,
        truncated,
        totalCodePoints,
        sourceCodePoints,
        totalClusters,
        coveredClusters,
        missingClusters,
      );

  @override
  String toString() => 'FontFallbackDiagnostics('
      'badFonts:$badFonts, duplicateFonts:$duplicateFonts, '
      'badIntervals:$badIntervals, loneSurrogates:$loneSurrogates, '
      'truncated:$truncated, totalCodePoints:$totalCodePoints, '
      'sourceCodePoints:$sourceCodePoints, totalClusters:$totalClusters, '
      'coveredClusters:$coveredClusters, missingClusters:$missingClusters)';
}

/// 求解结果。runs 为不可变列表；_text 是孤立代理已替换为 U+FFFD 的文本。
class FontFallbackResult {
  const FontFallbackResult._(this.runs, this.diagnostics, this._text);

  final List<FallbackRun> runs;
  final FontFallbackDiagnostics diagnostics;
  final String _text;

  /// 取回该段原文（净化后的文本），缺失段也能取回，用于画豆腐块。
  String textOf(FallbackRun run) =>
      _text.substring(run.startUtf16, run.endUtf16);

  @override
  String toString() => 'FontFallbackResult(runs:$runs, '
      'diagnostics:$diagnostics)';
}

/// 一个簇：起止为码点域下标（左闭右开）。
/// paintable 为参与覆盖统计的码点：排除 FE0E/FE0F（不可见）与 ZWJ（连接符）。
class _Cluster {
  const _Cluster(
    this.start,
    this.end,
    this.hasFe0f,
    this.hasFe0e,
    this.paintable,
  );

  final int start;
  final int end;
  final bool hasFe0f;
  final bool hasFe0e;
  final List<int> paintable;
}

/// 纯函数入口：给定候选字体链与文本，算出分段、双下标与诊断。永不抛异常。
FontFallbackResult resolveFontFallback(
  String text, {
  required List<FontFace> candidates,
  int maxCodePoints = 500000,
}) {
  try {
    return _resolve(text, candidates, maxCodePoints);
  } catch (_) {
    // 任何未预料到的脏输入都不向外抛，退化为一段空的缺失段。
    const emptyRun = FallbackRun(
      startCodePoint: 0,
      endCodePoint: 0,
      startUtf16: 0,
      endUtf16: 0,
      font: null,
    );
    const diag = FontFallbackDiagnostics(
      badFonts: 0,
      duplicateFonts: 0,
      badIntervals: 0,
      loneSurrogates: 0,
      truncated: true,
      totalCodePoints: 0,
      sourceCodePoints: 0,
      totalClusters: 0,
      coveredClusters: 0,
      missingClusters: 0,
    );
    return FontFallbackResult._(
        List<FallbackRun>.unmodifiable(<FallbackRun>[emptyRun]), diag, '');
  }
}

FontFallbackResult _resolve(
  String text,
  List<FontFace> candidates,
  int maxCodePoints,
) {
  // 1) 按码点遍历：孤立代理替换为 U+FFFD，同时记录每个码点的 UTF-16 偏移。
  final codePoints = <int>[];
  final utf16Offsets = <int>[];
  var loneSurrogates = 0;
  var utf16Cursor = 0;
  for (final rune in text.runes) {
    final cp = (rune >= 0xD800 && rune <= 0xDFFF) ? 0xFFFD : rune;
    if (cp != rune) loneSurrogates++;
    codePoints.add(cp);
    utf16Offsets.add(utf16Cursor);
    utf16Cursor += cp > 0xFFFF ? 2 : 1;
  }
  utf16Offsets.add(utf16Cursor);
  final sanitized = String.fromCharCodes(codePoints);

  // 2) 划分簇：基码点 + 组合符 / 变体选择符 / ZWJ 及其后一个码点。
  final allClusters = <_Cluster>[];
  var i = 0;
  while (i < codePoints.length) {
    var hasFe0f = false;
    var hasFe0e = false;
    final paintable = <int>[];

    void absorb(int cp) {
      if (cp == 0xFE0F) {
        hasFe0f = true;
      } else if (cp == 0xFE0E) {
        hasFe0e = true;
      } else if (cp != 0x200D) {
        paintable.add(cp);
      }
    }

    final start = i;
    absorb(codePoints[i]);
    i++;
    while (i < codePoints.length) {
      final cp = codePoints[i];
      if ((cp >= 0x0300 && cp <= 0x036F) ||
          cp == 0xFE0E ||
          cp == 0xFE0F) {
        absorb(cp);
        i++;
        continue;
      }
      if (cp == 0x200D) {
        absorb(cp);
        i++;
        if (i < codePoints.length) {
          absorb(codePoints[i]);
          i++;
        }
        continue;
      }
      break;
    }
    allClusters.add(_Cluster(
      start,
      i,
      hasFe0f,
      hasFe0e,
      List<int>.unmodifiable(paintable),
    ));
  }

  // 3) 截断只能落在簇边界：放不下整簇就停在这一簇之前。
  var usedCodePoints = 0;
  var truncated = false;
  var keptCount = 0;
  for (final cluster in allClusters) {
    final length = cluster.end - cluster.start;
    if (usedCodePoints + length > maxCodePoints) {
      truncated = true;
      break;
    }
    keptCount++;
    usedCodePoints += length;
  }

  // 4) 字体链清洗：空名丢弃、重名只留首个；脏区间计数覆盖全部输入字体。
  var badFonts = 0;
  var duplicateFonts = 0;
  var badIntervals = 0;
  for (final face in candidates) {
    badIntervals += face.badIntervalCount;
  }
  final chain = <FontFace>[];
  final seenNames = <String>{};
  for (final face in candidates) {
    if (face.name.isEmpty) {
      badFonts++;
      continue;
    }
    if (!seenNames.add(face.name)) {
      duplicateFonts++;
      continue;
    }
    chain.add(face);
  }

  // 5) 逐簇选字体 + 段合并。相邻同字体（含同为 null）立即合并。
  final runs = <FallbackRun>[];
  var coveredClusters = 0;
  var missingClusters = 0;
  var cpCursor = 0;
  var utf16Pos = 0;

  List<int>? cachedPaintable;
  var cachedFe0f = false;
  var cachedFe0e = false;
  String? cachedFont;

  for (var ci = 0; ci < keptCount; ci++) {
    final cluster = allClusters[ci];
    String? chosen;

    final sameAsCached = cachedPaintable != null &&
        _sameInts(cachedPaintable, cluster.paintable) &&
        cachedFe0f == cluster.hasFe0f &&
        cachedFe0e == cluster.hasFe0e;
    if (sameAsCached) {
      chosen = cachedFont;
    } else {
      chosen = _chooseFont(chain, cluster);
      cachedPaintable = cluster.paintable;
      cachedFe0f = cluster.hasFe0f;
      cachedFe0e = cluster.hasFe0e;
      cachedFont = chosen;
    }

    if (chosen == null) {
      missingClusters++;
    } else {
      coveredClusters++;
    }

    final cpEnd = cluster.end;
    final utf16End = utf16Offsets[cpEnd];
    if (runs.isNotEmpty && runs.last.font == chosen) {
      final last = runs[runs.length - 1];
      runs[runs.length - 1] = FallbackRun(
        startCodePoint: last.startCodePoint,
        endCodePoint: cpEnd,
        startUtf16: last.startUtf16,
        endUtf16: utf16End,
        font: chosen,
      );
    } else {
      runs.add(FallbackRun(
        startCodePoint: cpCursor,
        endCodePoint: cpEnd,
        startUtf16: utf16Pos,
        endUtf16: utf16End,
        font: chosen,
      ));
    }
    cpCursor = cpEnd;
    utf16Pos = utf16End;
  }

  if (runs.isEmpty) {
    runs.add(const FallbackRun(
      startCodePoint: 0,
      endCodePoint: 0,
      startUtf16: 0,
      endUtf16: 0,
      font: null,
    ));
  }

  final diagnostics = FontFallbackDiagnostics(
    badFonts: badFonts,
    duplicateFonts: duplicateFonts,
    badIntervals: badIntervals,
    loneSurrogates: loneSurrogates,
    truncated: truncated,
    totalCodePoints: usedCodePoints,
    sourceCodePoints: codePoints.length,
    totalClusters: keptCount,
    coveredClusters: coveredClusters,
    missingClusters: missingClusters,
  );
  return FontFallbackResult._(
    List<FallbackRun>.unmodifiable(runs),
    diagnostics,
    sanitized,
  );
}

bool _sameInts(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 规则 6 + 规则 7 的簇级选字体：
/// 全覆盖优先；FE0F 在全覆盖者中优先 emoji；FE0E 在全覆盖者中排除 emoji；
/// 无全覆盖者时取覆盖数最多者，平票取链上更靠前者；全 0 则为 null。
String? _chooseFont(List<FontFace> chain, _Cluster cluster) {
  if (chain.isEmpty) return null;

  var bestCount = -1;
  var bestIndex = 0;
  var firstFull = -1;
  var firstFullEmoji = -1;
  var firstFullNonEmoji = -1;

  for (var k = 0; k < chain.length; k++) {
    final face = chain[k];
    var count = 0;
    for (final cp in cluster.paintable) {
      if (face.covers(cp)) count++;
    }
    if (count > bestCount) {
      bestCount = count;
      bestIndex = k;
    }
    if (count == cluster.paintable.length) {
      if (firstFull < 0) firstFull = k;
      if (face.isEmoji) {
        if (firstFullEmoji < 0) firstFullEmoji = k;
      } else if (firstFullNonEmoji < 0) {
        firstFullNonEmoji = k;
      }
    }
  }

  if (cluster.hasFe0f && firstFullEmoji >= 0) {
    return chain[firstFullEmoji].name;
  }
  if (cluster.hasFe0e && firstFullNonEmoji >= 0) {
    return chain[firstFullNonEmoji].name;
  }
  if (firstFull >= 0) return chain[firstFull].name;
  if (bestCount > 0) return chain[bestIndex].name;
  return null;
}
