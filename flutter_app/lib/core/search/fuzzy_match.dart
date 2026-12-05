// file: lib/core/search/fuzzy_match.dart
import 'dart:collection';

/// 码点类型别名：本层所有位置计算都以此为单位。
typedef Rune = int;

/// 左闭右开区间。索引由调用方决定（内部为 rune 域，输出为 UTF-16 域）。
class MatchRange {
  final int start;
  final int end;

  const MatchRange(this.start, this.end);

  @override
  bool operator ==(Object other) =>
      other is MatchRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'MatchRange($start, $end)';
}

/// 一次匹配的完整结果。ranges 一定是 UTF-16 下标、升序、不相邻、不重叠。
class MatchResult {
  final String text;
  final double score;
  final bool matched;
  final List<MatchRange> ranges;
  final List<String> notes;
  final int index;

  MatchResult({
    required this.text,
    this.score = 0.0,
    this.matched = false,
    List<MatchRange> ranges = const <MatchRange>[],
    List<String> notes = const <String>[],
    this.index = 0,
  })  : ranges = List<MatchRange>.unmodifiable(ranges),
        notes = List<String>.unmodifiable(notes);

  @override
  String toString() =>
      'MatchResult(index: $index, matched: $matched, score: $score, '
      'ranges: $ranges, notes: $notes)';
}

/// 打分参数。分隔符是码点集合；连续加分最多计 [maxAdjacentBonusCount] 条相邻边（封顶 4）。
class FuzzyScoring {
  final double bonusAdjacent;
  final double bonusWordStart;
  final double penaltyByPosition;
  final double penaltyByLength;
  final int maxAdjacentBonusCount;
  final Set<int> separators;

  FuzzyScoring({
    this.bonusAdjacent = 3.0,
    this.bonusWordStart = 2.0,
    this.penaltyByPosition = 0.01,
    this.penaltyByLength = 0.01,
    this.maxAdjacentBonusCount = 4,
    Set<int>? separators,
  }) : separators = UnmodifiableSetView<int>(
            separators == null
                ? const <int>{
                    32, 9, 10, 13, 45, 95, 46, 47, 12288, 12289, 65292,
                    12290, 65307, 65306,
                  }
                : Set<int>.from(separators));
}

const double _negInf = double.negativeInfinity;
const int _bigRank = 1 << 30;

int _clampInt(int value, int low, int high) =>
    value < low ? low : (value > high ? high : value);

void _addNote(List<String> notes, String note) {
  if (!notes.contains(note)) {
    notes.add(note);
  }
}

String _hexRune(int r) => r.toRadixString(16).toUpperCase().padLeft(4, '0');

/// 逐 rune 折叠：先尝试单 rune 的 lowercase，结果若不是单 rune 则保留原字符。
/// 这样折叠后的码点序列与原文 rune 序列严格一一对应（例如 'İ' 折叠成
/// 'i' + U+0307 两个码点，会破坏下标对应，故保留原样）。
String foldRune(Rune r) {
  final original = String.fromCharCode(r);
  final lowered = original.toLowerCase();
  if (lowered.runes.length == 1) {
    return lowered;
  }
  return original;
}

List<String> _foldRunes(String text, List<String> notes) {
  final out = <String>[];
  for (final r in text.runes) {
    final original = String.fromCharCode(r);
    final lowered = original.toLowerCase();
    if (lowered.runes.length == 1) {
      out.add(lowered);
    } else {
      out.add(original);
      _addNote(notes, 'U+${_hexRune(r)} lower-expands; kept original rune');
    }
  }
  return out;
}

/// rune 域区间 -> UTF-16 域区间。emoji / 部分汉字在 UTF-16 中占 2 个码元，
/// 因此必须按 UTF-16 码元长度累加，不能直接用 rune 下标 substring。
List<MatchRange> runeRangeToUtf16(String? text, List<MatchRange> runeRanges) {
  final source = text ?? '';
  final runes = source.runes.toList();
  final prefix = List<int>.filled(runes.length + 1, 0);
  for (var i = 0; i < runes.length; i++) {
    prefix[i + 1] = prefix[i] + (runes[i] > 0xFFFF ? 2 : 1);
  }
  final out = <MatchRange>[];
  for (final r in runeRanges) {
    final s = _clampInt(r.start, 0, runes.length);
    final e = _clampInt(r.end, s, runes.length);
    if (s >= e) {
      continue;
    }
    out.add(MatchRange(prefix[s], prefix[e]));
  }
  return out;
}

/// rune 域子序列判定，折叠后比较。时间 O(n + m)（含折叠），空间 O(n + m)。
bool isSubsequence(String? q, String? t) {
  final notes = <String>[];
  final qf = _foldRunes(q ?? '', notes);
  final tf = _foldRunes(t ?? '', notes);
  if (qf.isEmpty) {
    return true;
  }
  var i = 0;
  for (final c in tf) {
    if (c == qf[i]) {
      i++;
      if (i == qf.length) {
        return true;
      }
    }
  }
  return false;
}

/// 合并相邻/重叠区间，输出升序、两两至少隔一个 rune。
List<MatchRange> _mergeRanges(List<MatchRange> input) {
  final sorted = List<MatchRange>.from(input)
    ..sort((a, b) => a.start == b.start ? a.end.compareTo(b.end) : a.start.compareTo(b.start));
  final out = <MatchRange>[];
  for (final r in sorted) {
    if (r.start >= r.end) {
      continue;
    }
    if (out.isEmpty || r.start > out.last.end) {
      out.add(MatchRange(r.start, r.end));
    } else if (r.end > out.last.end) {
      out[out.length - 1] = MatchRange(out.last.start, r.end);
    }
  }
  return out;
}

/// 把命中下标列表变成左闭右开区间；连续下标合并为一个区间（UI 不会出现缝隙）。
List<MatchRange> toRanges(List<int> positions) {
  final sorted = List<int>.from(positions)..sort();
  final out = <MatchRange>[];
  if (sorted.isEmpty) {
    return out;
  }
  var s = sorted.first;
  var e = s + 1;
  for (var i = 1; i < sorted.length; i++) {
    final p = sorted[i];
    if (p <= e) {
      if (p + 1 > e) {
        e = p + 1;
      }
    } else {
      out.add(MatchRange(s, e));
      s = p;
      e = p + 1;
    }
  }
  out.add(MatchRange(s, e));
  return out;
}

bool _lexLess(List<int> a, List<int> b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) {
      return a[i] < b[i];
    }
  }
  return a.length < b.length;
}

double _positionScore(int j, List<String> tf, FuzzyScoring sc) {
  var s = -sc.penaltyByPosition * j.toDouble();
  if (j == 0 || sc.separators.contains(tf[j - 1].runes.first)) {
    s += sc.bonusWordStart;
  }
  return s;
}

/// 给定位置序列的算术分数（rune 域），供测试与调用方复核。
double scorePositions(List<int> positions, String? text,
    {FuzzyScoring? scoring}) {
  final sc = scoring ?? FuzzyScoring();
  final notes = <String>[];
  final tf = _foldRunes(text ?? '', notes);
  if (positions.isEmpty || tf.isEmpty) {
    return 0.0;
  }
  var score = -sc.penaltyByLength * tf.length.toDouble();
  var prev = positions.first - 1;
  var links = 0;
  final cap = _clampInt(sc.maxAdjacentBonusCount, 0, 4);
  for (var i = 0; i < positions.length; i++) {
    final p = positions[i];
    if (p < 0 || p >= tf.length || (i > 0 && p <= positions[i - 1])) {
      return 0.0;
    }
    if (i > 0) {
      if (p == prev + 1) {
        if (links < cap) {
          score += sc.bonusAdjacent;
        }
        links++;
      }
    }
    score += _positionScore(p, tf, sc);
    prev = p;
  }
  return score;
}

class _DPResult {
  final List<int> positions;
  final double score;

  const _DPResult(this.positions, this.score);
}

/// 核心 DP：在 [lo, hi) 范围内为 qf 找全部可行解里分数最高的一组位置。
///
/// 状态 (i, c, j)：已匹配 qf[0..i]、最后一位落在 j、已计入 c 条相邻边时的最优分。
/// 转移只需两类最大值：k < j-1 的前缀最大（不相邻），以及 k == j-1（相邻）；
/// 因此主体时间 O(5 * n * m) = O(n * m)，父指针空间 O(5 * n * m)。
/// 平票的"位置字典序更靠前"用每层计数排序维护 rank，额外 O(n) 每层，
/// 总时间仍为 O(n * m)，不依赖 Map/Set 迭代顺序。
_DPResult? _bestPositionsInRange(
  List<String> qf,
  List<String> tf,
  int lo,
  int hi,
  FuzzyScoring sc,
) {
  final m = qf.length;
  final n = tf.length;
  if (m == 0) {
    return const _DPResult(<int>[], 0.0);
  }
  if (lo < 0) {
    lo = 0;
  }
  if (hi > n) {
    hi = n;
  }
  if (hi - lo < m) {
    return null;
  }
  final cap = _clampInt(sc.maxAdjacentBonusCount, 0, 4);
  final width = cap + 1;
  final size = width * n;

  var score = List<double>.filled(size, _negInf);
  var curRank = List<int>.filled(size, -1);
  final parentPos = List<int>.filled(m * size, -1);
  final parentC = List<int>.filled(m * size, 0);
  final lengthPenalty = -sc.penaltyByLength * n.toDouble();

  // 第 0 层：单个位置，字典序就是 j 升序。
  var prevRankCount = 0;
  for (var j = lo; j < hi; j++) {
    if (tf[j] == qf[0]) {
      final idx = j;
      score[idx] = _positionScore(j, tf, sc) + lengthPenalty;
      curRank[idx] = prevRankCount++;
    }
  }
  if (prevRankCount == 0) {
    return null;
  }

  for (var i = 1; i < m; i++) {
    // 前缀最大值：pref[c][j] = max score[c][k], k <= j（k 必须 >= lo）。
    final prefScore = List<double>.filled(size, _negInf);
    final prefRank = List<int>.filled(size, _bigRank);
    final prefPos = List<int>.filled(size, -1);
    for (var c = 0; c < width; c++) {
      var bestS = _negInf;
      var bestR = _bigRank;
      var bestP = -1;
      for (var j = lo; j < hi; j++) {
        final idx = c * n + j;
        final s = score[idx];
        if (s > bestS || (s == bestS && curRank[idx] < bestR)) {
          bestS = s;
          bestR = curRank[idx];
          bestP = j;
        }
        prefScore[idx] = bestS;
        prefRank[idx] = bestR;
        prefPos[idx] = bestP;
      }
    }

    final nextScore = List<double>.filled(size, _negInf);
    final nextPredRank = List<int>.filled(size, _bigRank);
    final nextRank = List<int>.filled(size, -1);

    for (var j = lo; j < hi; j++) {
      if (tf[j] != qf[i]) {
        continue;
      }
      for (var c = 0; c < width; c++) {
        var bestS = _negInf;
        var bestR = _bigRank;
        var bestP = -1;
        var bestPC = 0;

        void consider(double s, int rank, int p, int pc) {
          if (s > bestS || (s == bestS && rank < bestR)) {
            bestS = s;
            bestR = rank;
            bestP = p;
            bestPC = pc;
          }
        }

        // 不相邻：前一位 <= j-2，位置加分与 k 无关，直接取前缀最优。
        if (j - 2 >= lo) {
          final pidx = c * n + (j - 2);
          if (prefScore[pidx] > _negInf / 2) {
            consider(prefScore[pidx], prefRank[pidx], prefPos[pidx], c);
          }
        }
        // 相邻：c 从 c-1 递增（计入 bonusAdjacent，最多 cap 条边）。
        if (c >= 1 && j - 1 >= lo) {
          final pidx = (c - 1) * n + (j - 1);
          if (score[pidx] > _negInf / 2) {
            consider(score[pidx] + sc.bonusAdjacent, curRank[pidx], j - 1, c - 1);
          }
        }
        // 封顶后继续相邻命中，但不再加分。
        if (c == cap && j - 1 >= lo) {
          final pidx = c * n + (j - 1);
          if (score[pidx] > _negInf / 2) {
            consider(score[pidx], curRank[pidx], j - 1, c);
          }
        }

        if (bestP >= 0) {
          final idx = c * n + j;
          final s = bestS + _positionScore(j, tf, sc);
          nextScore[idx] = s;
          nextPredRank[idx] = bestR;
          final base = (i * width + c) * n + j;
          parentPos[base] = bestP;
          parentC[base] = bestPC;
        }
      }
    }

    // 计数排序：以 (前驱字典序 rank, j) 决定本层序列的字典序，O(n) 每层。
    final head = List<int>.filled(prevRankCount, -1);
    final tail = List<int>.filled(prevRankCount, -1);
    final nextNode = List<int>.filled(size, -1);
    for (var j = lo; j < hi; j++) {
      for (var c = 0; c < width; c++) {
        final idx = c * n + j;
        if (nextScore[idx] > _negInf / 2) {
          final pr = nextPredRank[idx];
          if (pr < 0 || pr >= prevRankCount) {
            continue;
          }
          if (head[pr] < 0) {
            head[pr] = idx;
            tail[pr] = idx;
          } else {
            nextNode[tail[pr]] = idx;
            tail[pr] = idx;
          }
        }
      }
    }
    var r = 0;
    for (var pr = 0; pr < prevRankCount; pr++) {
      var node = head[pr];
      while (node >= 0) {
        nextRank[node] = r++;
        node = nextNode[node];
      }
    }
    score = nextScore;
    curRank = nextRank;
    prevRankCount = r;
    if (prevRankCount == 0) {
      return null;
    }
  }

  var bestS = _negInf;
  var bestR = _bigRank;
  var bestC = 0;
  var bestJ = -1;
  for (var c = 0; c < width; c++) {
    for (var j = lo; j < hi; j++) {
      final idx = c * n + j;
      final s = score[idx];
      if (s > bestS || (s == bestS && curRank[idx] < bestR)) {
        bestS = s;
        bestR = curRank[idx];
        bestC = c;
        bestJ = j;
      }
    }
  }
  if (bestJ < 0) {
    return null;
  }

  final positions = List<int>.filled(m, 0);
  var j = bestJ;
  var c = bestC;
  for (var i = m - 1; i >= 0; i--) {
    positions[i] = j;
    if (i == 0) {
      break;
    }
    final base = (i * width + c) * n + j;
    j = parentPos[base];
    c = parentC[base];
    if (j < 0) {
      return null;
    }
  }
  return _DPResult(List<int>.unmodifiable(positions), bestS);
}

/// 全部可行解里分数最高的位置序列；无解返回空列表。下标为 rune 域、严格递增。
List<int> bestPositions(String? q, String? t, {FuzzyScoring? scoring}) {
  final sc = scoring ?? FuzzyScoring();
  final notes = <String>[];
  final qf = _foldRunes(q ?? '', notes);
  final tf = _foldRunes(t ?? '', notes);
  if (qf.isEmpty || tf.isEmpty || qf.length > tf.length) {
    return const <int>[];
  }
  return _bestPositionsInRange(qf, tf, 0, tf.length, sc)?.positions ??
      const <int>[];
}

List<String> _splitTerms(String query) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) {
    return const <String>[];
  }
  return trimmed.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
}

/// 多词 AND：每个词都要命中。相邻词之间必须隔着一个可配置分隔符，
/// 所以 "big apple" 命中 "the big apple"，但不命中连写的 "bigapple"。
MatchResult matchMulti(String? query, String? text,
    {FuzzyScoring? scoring, int index = 0}) {
  final sc = scoring ?? FuzzyScoring();
  final rawText = text ?? '';
  final notes = <String>[];
  final tf = _foldRunes(rawText, notes);
  final terms = _splitTerms(query ?? '');

  MatchResult unmatched(String why) {
    _addNote(notes, why);
    return MatchResult(
        text: rawText, matched: false, score: 0.0, index: index, notes: notes);
  }

  if (terms.isEmpty) {
    return MatchResult(text: rawText, matched: true, score: 0.0, index: index);
  }
  if (tf.isEmpty) {
    return unmatched('empty text');
  }

  final foldedTerms = <List<String>>[];
  for (final term in terms) {
    foldedTerms.add(_foldRunes(term, notes));
  }
  final allPositions = <int>[];
  var total = 0.0;
  var lastEnd = -1;

  for (var k = 0; k < foldedTerms.length; k++) {
    final qf = foldedTerms[k];
    if (qf.length > tf.length - (lastEnd + 1)) {
      return unmatched('term $k longer than remaining text');
    }
    _DPResult? best;
    if (k == 0 || lastEnd < 0) {
      best = _bestPositionsInRange(qf, tf, 0, tf.length, sc);
    } else {
      // 后续词必须紧跟在一个分隔符之后，枚举分隔符位置并取最优。
      for (var s = lastEnd + 2; s < tf.length; s++) {
        if (!sc.separators.contains(tf[s - 1].runes.first)) {
          continue;
        }
        final cand = _bestPositionsInRange(qf, tf, s, tf.length, sc);
        if (cand == null) {
          continue;
        }
        if (best == null ||
            cand.score > best.score ||
            (cand.score == best.score &&
                _lexLess(cand.positions, best.positions))) {
          best = cand;
        }
      }
      if (best == null) {
        return unmatched('term $k has no separator-delimited match');
      }
    }
    if (best == null) {
      return unmatched('term $k not matched');
    }
    total += best.score;
    allPositions.addAll(best.positions);
    lastEnd = best.positions.last;
  }

  final runeRanges = _mergeRanges(toRanges(allPositions));
  return MatchResult(
    text: rawText,
    score: total,
    matched: true,
    ranges: runeRangeToUtf16(rawText, runeRanges),
    notes: notes,
    index: index,
  );
}

/// 单词入口（与 matchMulti 语义一致）。
MatchResult match(String? query, String? text,
        {FuzzyScoring? scoring, int index = 0}) =>
    matchMulti(query, text, scoring: scoring, index: index);

/// 排序：分数降序 -> text rune 长度升序 -> 首个区间起点升序 -> 原始下标升序。
int compareResults(MatchResult a, MatchResult b) {
  final byScore = b.score.compareTo(a.score);
  if (byScore != 0) {
    return byScore;
  }
  final byLength = a.text.runes.length.compareTo(b.text.runes.length);
  if (byLength != 0) {
    return byLength;
  }
  final sa = a.ranges.isEmpty ? _bigRank : a.ranges.first.start;
  final sb = b.ranges.isEmpty ? _bigRank : b.ranges.first.start;
  final byStart = sa.compareTo(sb);
  if (byStart != 0) {
    return byStart;
  }
  return a.index.compareTo(b.index);
}
