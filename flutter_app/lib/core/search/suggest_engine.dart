// file: lib/core/search/suggest_engine.dart
//
// TH-142 搜索建议前缀补全 + 拼音首字母匹配引擎。
// 纯 Dart：不 import Flutter、不 import dart:io、不用 DateTime / Timer / 正则。

/// 查询长度硬上限，超过即整包返回空（防 O(n·m) 打爆）。
const int kMaxQueryLength = 32;

/// 候选权重上限：把权重对分数的贡献压在 [0, 100]，保证它无法跨越命中类型的分档。
const double kMaxWeight = 100.0;

/// 命中类型。`strength` 越大越强：prefix > substring > pinyin > none。
enum SuggestMatchType {
  none(0),
  pinyin(1),
  substring(2),
  prefix(3);

  const SuggestMatchType(this.strength);

  /// 类型强度，用于排序第二关键字与同 id 合并时"取最强"。
  final int strength;
}

/// 左闭右开区间 `[start, end)`，单位是**原文的 UTF-16 code unit 偏移**。
class SuggestRange {
  const SuggestRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start;

  bool get isEmpty => end <= start;

  bool get isValid => start >= 0 && end > start;

  @override
  bool operator ==(Object other) =>
      other is SuggestRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => '[$start,$end)';
}

/// 边界修正结果：修正后的区间 + 被修正的端点数（0/1/2）。
class SnappedRange {
  const SnappedRange(this.range, this.fixed);

  final SuggestRange range;
  final int fixed;

  @override
  String toString() => '${range.toString()}/fixed=$fixed';
}

/// 一条建议候选的录入。`weight` 由调用方给，参与打分但被夹到 [0, 100]。
class SuggestCandidate {
  const SuggestCandidate(this.id, this.text, {this.weight = 0.0});

  final String id;
  final String text;
  final double weight;

  @override
  String toString() => 'SuggestCandidate($id, $text, $weight)';
}

/// 一条命中结果。不可变。
class SuggestHit {
  const SuggestHit({
    required this.id,
    required this.text,
    required this.normalized,
    required this.type,
    required this.score,
    required this.ranges,
    required this.ambiguousText,
    required this.boundaryFixed,
  });

  final String id;

  /// 原文（未归一化），前端按它渲染。
  final String text;

  /// 归一化文本，排序与去重都用它。
  final String normalized;

  final SuggestMatchType type;

  final double score;

  /// 升序、互不重叠、相邻已合并的原文区间。
  final List<SuggestRange> ranges;

  /// 同归一化文本存在多个不同 id 时为 true。
  final bool ambiguousText;

  /// 被"代理对外扩"修正过的端点数量。
  final int boundaryFixed;

  SuggestHit copyWith({
    List<SuggestRange>? ranges,
    bool? ambiguousText,
    int? boundaryFixed,
  }) {
    return SuggestHit(
      id: id,
      text: text,
      normalized: normalized,
      type: type,
      score: score,
      ranges: ranges ?? this.ranges,
      ambiguousText: ambiguousText ?? this.ambiguousText,
      boundaryFixed: boundaryFixed ?? this.boundaryFixed,
    );
  }

  @override
  String toString() =>
      'SuggestHit(id: $id, text: $text, normalized: $normalized, '
      'type: ${type.name}, score: $score, ranges: ${ranges.join(",")}, '
      'ambiguous: $ambiguousText, boundaryFixed: $boundaryFixed)';
}

/// 一次排名的完整报告（纯值对象，不改引擎状态）。
class SuggestRankReport {
  const SuggestRankReport({
    required this.hits,
    required this.normalizedQuery,
    required this.emptyQuery,
    required this.queryTooLong,
    required this.truncated,
    required this.matchedCount,
    required this.totalCandidates,
    required this.badInputs,
    required this.ambiguousTextCount,
  });

  /// 已排序、已截断的结果。
  final List<SuggestHit> hits;

  final String normalizedQuery;

  /// 查询为空或只有空白。
  final bool emptyQuery;

  /// 查询长度 > [kMaxQueryLength]。
  final bool queryTooLong;

  /// 因 `maxResults` 截断。
  final bool truncated;

  /// 截断前的命中条数。
  final int matchedCount;

  final int totalCandidates;

  /// 权重为 NaN 的候选数量。
  final int badInputs;

  /// ambiguousText 为 true 的条数。
  final int ambiguousTextCount;

  bool get isEmpty => hits.isEmpty;

  @override
  String toString() =>
      'SuggestRankReport(hits: ${hits.length}/$matchedCount, '
      'query: "$normalizedQuery", empty: $emptyQuery, tooLong: $queryTooLong, '
      'truncated: $truncated, badInputs: $badInputs, ambiguous: $ambiguousTextCount)';
}

/// 归一化文本 + 每个归一化 unit 到原文 unit 的映射。
class _NormalizedText {
  const _NormalizedText(this.text, this.from, this.to);

  final String text;

  /// 归一化 unit 下标 → 原文起始 unit 下标。
  final List<int> from;

  /// 归一化 unit 下标 → 原文结束 unit 下标（不含）。
  final List<int> to;
}

/// 拼音首字母索引：整串 + 每个字在串上的跨度。
class _PinyinIndex {
  const _PinyinIndex(this.seq, this.runs);

  final String seq;
  final List<_PinyinRun> runs;
}

class _PinyinRun {
  const _PinyinRun(this.charStart, this.charEnd, this.seqStart, this.seqEnd);

  final int charStart;
  final int charEnd;
  final int seqStart;
  final int seqEnd;
}

/// 建议引擎。只有 [beginQuery] / [accept] 会改状态，其余方法都是纯函数。
class SuggestEngine {
  SuggestEngine({
    this.maxResults = 10,
    Map<String, String>? initials,
  }) : _initials = Map<String, String>.unmodifiable(
          initials ?? const <String, String>{},
        );

  /// 截断上限，`<= 0` 表示一条都不返回。
  final int maxResults;

  /// 拼音表：字 → 首字母（可多字母，如 'zh'）。缺省字按字本身处理。
  final Map<String, String> _initials;

  int _generation = 0;
  String _currentQuery = '';
  List<SuggestHit> _results = const <SuggestHit>[];
  int _resultsGeneration = 0;
  int _staleResults = 0;

  int get generation => _generation;

  String get currentQuery => _currentQuery;

  List<SuggestHit> get results => List<SuggestHit>.unmodifiable(_results);

  int get resultsGeneration => _resultsGeneration;

  int get staleResults => _staleResults;

  Map<String, String> get initials => _initials;

  // ---------------------------------------------------------------- 归一化

  /// 全角转半角 + **只**折叠 ASCII 大写。不使用 locale 相关的 toLowerCase。
  static String normalize(String input) {
    final normalized = _normalizeWithMap(input);
    return normalized.text;
  }

  /// 归一化并保留"归一化 unit → 原文 unit"的映射，用于把区间映射回原文。
  static _NormalizedText _normalizeWithMap(String input) {
    final buffer = StringBuffer();
    final from = <int>[];
    final to = <int>[];
    for (var i = 0; i < input.length; i++) {
      var unit = input.codeUnitAt(i);
      if (unit >= 0xFF01 && unit <= 0xFF5E) {
        unit -= 0xFEE0;
      } else if (unit == 0x3000) {
        unit = 0x20;
      }
      if (unit >= 0x41 && unit <= 0x5A) {
        unit += 0x20;
      }
      buffer.writeCharCode(unit);
      from.add(i);
      to.add(i + 1);
    }
    return _NormalizedText(buffer.toString(), from, to);
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

  static bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

  /// 下标 [index] 是否正好切在一个 2-unit 字符中间。
  static bool splitsSurrogatePair(String text, int index) {
    if (index <= 0 || index >= text.length) {
      return false;
    }
    return _isLowSurrogate(text.codeUnitAt(index)) &&
        _isHighSurrogate(text.codeUnitAt(index - 1));
  }

  /// 把端点夹进 `[0, length]`，并把切在代理对中间的端点**向外**扩到整字符边界。
  static SnappedRange snapToBoundary(String text, SuggestRange range) {
    var start = range.start;
    var end = range.end;
    var fixed = 0;

    if (start < 0) {
      start = 0;
      fixed += 1;
    }
    if (end > text.length) {
      end = text.length;
      fixed += 1;
    }
    if (end < start) {
      end = start;
    }
    if (splitsSurrogatePair(text, start)) {
      start -= 1;
      fixed += 1;
    }
    if (splitsSurrogatePair(text, end)) {
      end += 1;
      fixed += 1;
    }
    if (start < 0) {
      start = 0;
    }
    if (end > text.length) {
      end = text.length;
    }
    return SnappedRange(SuggestRange(start, end), fixed);
  }

  /// 升序、去重叠、相邻合并。左闭右开，`prev.end == next.start` 视为相邻。
  static List<SuggestRange> mergeRanges(List<SuggestRange> ranges) {
    final valid = <SuggestRange>[];
    for (final range in ranges) {
      if (range.isValid) {
        valid.add(range);
      }
    }
    valid.sort((SuggestRange a, SuggestRange b) {
      final byStart = a.start.compareTo(b.start);
      return byStart != 0 ? byStart : a.end.compareTo(b.end);
    });
    final merged = <SuggestRange>[];
    for (final range in valid) {
      if (merged.isEmpty) {
        merged.add(range);
        continue;
      }
      final last = merged[merged.length - 1];
      if (range.start <= last.end) {
        final end = range.end > last.end ? range.end : last.end;
        merged[merged.length - 1] = SuggestRange(last.start, end);
      } else {
        merged.add(range);
      }
    }
    return List<SuggestRange>.unmodifiable(merged);
  }

  /// 手写夹取，不用 clamp 内建（它会透传 NaN）。NaN 归 0。
  static double clampWeight(double value) {
    if (value.isNaN) {
      return 0.0;
    }
    if (value < 0.0) {
      return 0.0;
    }
    if (value > kMaxWeight) {
      return kMaxWeight;
    }
    return value;
  }

  // ------------------------------------------------------------------ 打分

  /// 类型分档：1000 一档，副加分总和上限 400，故类型强度不可能被副分翻转。
  static double baseScore(SuggestMatchType type) {
    switch (type) {
      case SuggestMatchType.prefix:
        return 3000.0;
      case SuggestMatchType.substring:
        return 2000.0;
      case SuggestMatchType.pinyin:
        return 1000.0;
      case SuggestMatchType.none:
        return 0.0;
    }
  }

  /// 位置分：越靠前越高，上限 200，每靠后 1 个 unit 减 4，最低 0。
  static double positionBonus(int position) {
    if (position <= 0) {
      return 200.0;
    }
    final value = 200.0 - 4.0 * position;
    return value > 0.0 ? value : 0.0;
  }

  /// 简短分：`100 * queryLen / textLen`，越短越高，上限 100。整数除法保证可复现。
  static double brevityBonus(int queryLength, int textLength) {
    if (textLength <= 0 || queryLength <= 0) {
      return 0.0;
    }
    var value = (100 * queryLength) ~/ textLength;
    if (value > 100) {
      value = 100;
    }
    return value.toDouble();
  }

  static double scoreFor({
    required SuggestMatchType type,
    required int position,
    required int queryLength,
    required int textLength,
    required double weight,
  }) {
    return baseScore(type) +
        positionBonus(position) +
        brevityBonus(queryLength, textLength) +
        clampWeight(weight);
  }

  // ------------------------------------------------------------------ 匹配

  /// 纯函数：给一条候选算命中结果，未命中返回 null。
  SuggestHit? match(SuggestCandidate candidate, String query) {
    return matchWith(candidate, query, _initials);
  }

  /// 纯函数（静态版，显式注入拼音表）。
  static SuggestHit? matchWith(
    SuggestCandidate candidate,
    String query,
    Map<String, String> initials,
  ) {
    final normalizedQuery = normalize(query);
    if (normalizedQuery.isEmpty || normalizedQuery.trim().isEmpty) {
      return null;
    }
    if (normalizedQuery.length > kMaxQueryLength) {
      return null;
    }
    final normalized = _normalizeWithMap(candidate.text);
    final text = normalized.text;
    if (text.isEmpty) {
      return null;
    }

    SuggestMatchType type = SuggestMatchType.none;
    var position = 0;
    var rawRanges = <SuggestRange>[];

    if (text.startsWith(normalizedQuery)) {
      type = SuggestMatchType.prefix;
      position = 0;
      rawRanges = <SuggestRange>[SuggestRange(0, normalizedQuery.length)];
    } else {
      final substringRanges = _substringRanges(text, normalizedQuery);
      if (substringRanges.isNotEmpty) {
        type = SuggestMatchType.substring;
        position = substringRanges.first.start;
        rawRanges = substringRanges;
      } else {
        final index = _buildPinyin(candidate.text, initials);
        final pinyinRanges = _pinyinRanges(index, normalizedQuery);
        if (pinyinRanges.isNotEmpty) {
          type = SuggestMatchType.pinyin;
          position = pinyinRanges.first.start;
          rawRanges = pinyinRanges;
        }
      }
    }

    if (type == SuggestMatchType.none) {
      return null;
    }

    final mapped = <SuggestRange>[];
    var boundaryFixed = 0;
    for (final range in rawRanges) {
      final original = _toOriginal(normalized, range);
      final snapped = snapToBoundary(candidate.text, original);
      boundaryFixed += snapped.fixed;
      if (snapped.range.isValid) {
        mapped.add(snapped.range);
      }
    }
    if (mapped.isEmpty) {
      return null;
    }

    return SuggestHit(
      id: candidate.id,
      text: candidate.text,
      normalized: text,
      type: type,
      score: scoreFor(
        type: type,
        position: position,
        queryLength: normalizedQuery.length,
        textLength: text.length,
        weight: candidate.weight,
      ),
      ranges: mergeRanges(mapped),
      ambiguousText: false,
      boundaryFixed: boundaryFixed,
    );
  }

  static List<SuggestRange> _substringRanges(String text, String query) {
    final ranges = <SuggestRange>[];
    var from = 0;
    while (from + query.length <= text.length) {
      final at = text.indexOf(query, from);
      if (at < 0) {
        break;
      }
      ranges.add(SuggestRange(at, at + query.length));
      from = at + query.length;
    }
    return ranges;
  }

  static _PinyinIndex _buildPinyin(
    String text,
    Map<String, String> initials,
  ) {
    final buffer = StringBuffer();
    final runs = <_PinyinRun>[];
    var charIndex = 0;
    var seqLength = 0;
    for (final rune in text.runes) {
      final char = String.fromCharCode(rune);
      final charLength = char.length;
      final mapped = initials[char];
      final initial = normalize(mapped ?? char);
      buffer.write(initial);
      runs.add(
        _PinyinRun(
          charIndex,
          charIndex + charLength,
          seqLength,
          seqLength + initial.length,
        ),
      );
      seqLength += initial.length;
      charIndex += charLength;
    }
    return _PinyinIndex(buffer.toString(), runs);
  }

  /// 首字母序列上的**连续**匹配（坑三）：允许在任意字处开始，但一旦开始必须逐字连续，
  /// 不接受"跳字"的子序列命中。
  static List<SuggestRange> _pinyinRanges(_PinyinIndex index, String query) {
    final seq = index.seq;
    if (seq.isEmpty || query.isEmpty) {
      return const <SuggestRange>[];
    }
    final ranges = <SuggestRange>[];
    var from = 0;
    while (from + query.length <= seq.length) {
      final at = seq.indexOf(query, from);
      if (at < 0) {
        break;
      }
      final end = at + query.length;
      for (final run in index.runs) {
        if (run.seqStart < end && run.seqEnd > at) {
          ranges.add(SuggestRange(run.charStart, run.charEnd));
        }
      }
      from = end;
    }
    return ranges;
  }

  static SuggestRange _toOriginal(_NormalizedText normalized, SuggestRange range) {
    final startIndex = range.start;
    final endIndex = range.end - 1;
    if (startIndex < 0 ||
        endIndex < 0 ||
        startIndex >= normalized.from.length ||
        endIndex >= normalized.to.length) {
      return const SuggestRange(0, 0);
    }
    return SuggestRange(normalized.from[startIndex], normalized.to[endIndex]);
  }

  // ------------------------------------------------------------------ 排序

  /// 全序比较：分数降序 → 类型强度降序 → 归一化长度升序 → 归一化字典序 → id 升序。
  /// 因为 id 唯一且是最后一键，结果与输入顺序无关，不依赖 List.sort 的稳定性。
  static int compareHits(SuggestHit a, SuggestHit b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) {
      return byScore;
    }
    final byType = b.type.strength.compareTo(a.type.strength);
    if (byType != 0) {
      return byType;
    }
    final byLength = a.normalized.length.compareTo(b.normalized.length);
    if (byLength != 0) {
      return byLength;
    }
    final byText = a.normalized.compareTo(b.normalized);
    if (byText != 0) {
      return byText;
    }
    return a.id.compareTo(b.id);
  }

  // ------------------------------------------------------------------ 排名

  /// 纯函数：列表 → 去重 → 排序 → 截断。不改引擎状态。
  SuggestRankReport rank(List<SuggestCandidate> candidates, String query) {
    final normalizedQuery = normalize(query);
    if (normalizedQuery.isEmpty || normalizedQuery.trim().isEmpty) {
      return SuggestRankReport(
        hits: const <SuggestHit>[],
        normalizedQuery: normalizedQuery,
        emptyQuery: true,
        queryTooLong: false,
        truncated: false,
        matchedCount: 0,
        totalCandidates: candidates.length,
        badInputs: 0,
        ambiguousTextCount: 0,
      );
    }
    if (normalizedQuery.length > kMaxQueryLength) {
      return SuggestRankReport(
        hits: const <SuggestHit>[],
        normalizedQuery: normalizedQuery,
        emptyQuery: false,
        queryTooLong: true,
        truncated: false,
        matchedCount: 0,
        totalCandidates: candidates.length,
        badInputs: 0,
        ambiguousTextCount: 0,
      );
    }

    var badInputs = 0;
    final byId = <String, SuggestHit>{};
    for (final candidate in candidates) {
      if (candidate.weight.isNaN) {
        badInputs += 1;
      }
      final hit = matchWith(candidate, query, _initials);
      if (hit == null) {
        continue;
      }
      final existing = byId[hit.id];
      byId[hit.id] = existing == null ? hit : _pickBetter(existing, hit);
    }

    final byText = <String, List<String>>{};
    for (final hit in byId.values) {
      byText.putIfAbsent(hit.normalized, () => <String>[]).add(hit.id);
    }
    final ambiguous = <String>{
      for (final entry in byText.entries)
        if (entry.value.length > 1) entry.key,
    };

    final hits = <SuggestHit>[];
    for (final hit in byId.values) {
      hits.add(
        ambiguous.contains(hit.normalized)
            ? hit.copyWith(ambiguousText: true)
            : hit,
      );
    }
    hits.sort(compareHits);

    final matchedCount = hits.length;
    final limit = maxResults <= 0 ? 0 : maxResults;
    final truncated = matchedCount > limit;
    final kept = truncated ? hits.sublist(0, limit) : hits;

    var ambiguousCount = 0;
    for (final hit in kept) {
      if (hit.ambiguousText) {
        ambiguousCount += 1;
      }
    }

    return SuggestRankReport(
      hits: List<SuggestHit>.unmodifiable(kept),
      normalizedQuery: normalizedQuery,
      emptyQuery: false,
      queryTooLong: false,
      truncated: truncated,
      matchedCount: matchedCount,
      totalCandidates: candidates.length,
      badInputs: badInputs,
      ambiguousTextCount: ambiguousCount,
    );
  }

  /// 同 id 合并：分数高者胜；同分取类型更强；再同则取更短、更小字典序，保证与输入顺序无关。
  static SuggestHit _pickBetter(SuggestHit a, SuggestHit b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) {
      return byScore > 0 ? b : a;
    }
    if (a.type.strength != b.type.strength) {
      return b.type.strength > a.type.strength ? b : a;
    }
    if (a.normalized.length != b.normalized.length) {
      return a.normalized.length < b.normalized.length ? a : b;
    }
    final byText = a.normalized.compareTo(b.normalized);
    if (byText != 0) {
      return byText < 0 ? a : b;
    }
    return a;
  }

  // ------------------------------------------------------------------ 状态

  /// 开启一轮查询，返回严格自增的 generation。只改 generation 与 query。
  int beginQuery(String text) {
    _generation += 1;
    _currentQuery = text;
    return _generation;
  }

  /// 只有 generation 与当前一致才写入；否则整包丢弃并计 staleResults。
  bool accept(int generation, List<SuggestHit> results) {
    if (generation != _generation) {
      _staleResults += 1;
      return false;
    }
    _results = List<SuggestHit>.unmodifiable(results);
    _resultsGeneration = generation;
    return true;
  }

  /// 便捷路径：beginQuery → rank → accept。
  SuggestRankReport runQuery(
    List<SuggestCandidate> candidates,
    String text,
  ) {
    final gen = beginQuery(text);
    final report = rank(candidates, text);
    accept(gen, report.hits);
    return report;
  }
}
