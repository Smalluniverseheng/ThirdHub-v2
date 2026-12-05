// file: lib/core/text/ellipsis_planner.dart
import 'dart:math' as math;

enum EllipsisKind { none, tail, middle, head }

class EllipsisSpec {
  const EllipsisSpec({
    required this.maxWidth,
    required this.maxLines,
    this.ellipsis = '…',
    this.kind = EllipsisKind.tail,
    this.headShare = 0.6,
    this.minKeep = 4,
  });

  /// 单行宽（逻辑像素）。
  final double maxWidth;

  /// 最多几行，<= 0 视作 1 行。
  final int maxLines;

  /// 省略号文本，其自身宽度必须先从预算里扣除。
  final String ellipsis;

  /// 期望策略；实际策略可能因为放不下而退化。
  final EllipsisKind kind;

  /// middle 模式头部预算占比。
  final double headShare;

  /// middle 模式头尾各至少保留的码点数。
  final int minKeep;

  /// 总宽度预算 = maxWidth * maxLines（maxLines <= 0 视作 1 行）。
  double get capacity {
    final lines = maxLines <= 0 ? 1 : maxLines;
    final value = maxWidth * lines;
    if (value.isNaN) return 0.0;
    return value;
  }
}

class EllipsisResult {
  const EllipsisResult({
    required this.displayText,
    required this.kind,
    required this.keptHead,
    required this.keptTail,
    required this.dropped,
  });

  final String displayText;

  /// 实际采用的策略（可能因放不下从 middle 退化成 tail）。
  final EllipsisKind kind;

  /// 保留的原文本头码点数；none 分支按入参 UTF-16 长度记。
  final int keptHead;

  /// 保留的原文本尾码点数。
  final int keptTail;

  /// 守恒差额：text.length - keptHead - keptTail（UTF-16 unit 口径）。
  final int dropped;
}

class EllipsisPlanner {
  EllipsisPlanner({required this.spec, required this.measureWidth});

  final EllipsisSpec spec;
  final double Function(String text) measureWidth;

  /// 闭区间二分上限；对 10 万字符也只需 17 步。
  static const int _maxBinarySteps = 32;

  EllipsisResult plan(String text) {
    final capacity = spec.capacity;

    // 规则 1：能不截就不截；空串也走这里，保证 displayText 与入参 identical。
    if (text.isEmpty || measureWidth(text) <= capacity) {
      return EllipsisResult(
        displayText: text,
        kind: EllipsisKind.none,
        keptHead: text.length,
        keptTail: 0,
        dropped: 0,
      );
    }

    // 规则 2：先把省略号自身宽度扣掉；NaN/非正数一律宁可留白。
    final avail = capacity - measureWidth(spec.ellipsis);
    if (!(avail > 0)) {
      return EllipsisResult(
        displayText: text.isEmpty ? text : '',
        kind: EllipsisKind.none,
        keptHead: 0,
        keptTail: 0,
        dropped: text.length,
      );
    }

    // 规则 3/4/5：预算已确定，按策略分配。
    switch (spec.kind) {
      case EllipsisKind.tail:
        return _planTail(text, avail);
      case EllipsisKind.head:
        return _planHead(text, avail);
      case EllipsisKind.middle:
        return _planMiddle(text, avail);
      case EllipsisKind.none:
        // kind=none 但仍超预算时没有"不截"这条路，退化为 tail。
        return _planTail(text, avail);
    }
  }

  EllipsisResult _planTail(String text, double avail) {
    final cut = _fixHeadCut(text, _longestPrefixLength(text, avail));
    final kept = text.substring(0, cut);
    final keptHead = kept.runes.length;
    return EllipsisResult(
      displayText: kept + spec.ellipsis,
      kind: EllipsisKind.tail,
      keptHead: keptHead,
      keptTail: 0,
      dropped: text.length - keptHead,
    );
  }

  EllipsisResult _planHead(String text, double avail) {
    final rawStart = text.length - _longestSuffixLength(text, avail);
    final start = _fixTailStart(text, rawStart);
    final kept = text.substring(start);
    final keptTail = kept.runes.length;
    return EllipsisResult(
      displayText: spec.ellipsis + kept,
      kind: EllipsisKind.head,
      keptHead: 0,
      keptTail: keptTail,
      dropped: text.length - keptTail,
    );
  }

  EllipsisResult _planMiddle(String text, double avail) {
    var share = spec.headShare;
    if (!(share > 0 && share < 1)) share = 0.6;
    final headBudget = math.max(0.0, avail * share);
    final tailBudget = math.max(0.0, avail * (1.0 - share));

    var headEnd = _fixHeadCut(text, _longestPrefixLength(text, headBudget));
    var tailStart = _fixTailStart(
      text,
      text.length - _longestSuffixLength(text, tailBudget),
    );
    if (tailStart < headEnd) tailStart = headEnd;

    final headText = text.substring(0, headEnd);
    final tailText = text.substring(tailStart);
    final keptHead = headText.runes.length;
    final keptTail = tailText.runes.length;

    if (keptHead < spec.minKeep || keptTail < spec.minKeep) {
      return _planTail(text, avail);
    }

    return EllipsisResult(
      displayText: headText + spec.ellipsis + tailText,
      kind: EllipsisKind.middle,
      keptHead: keptHead,
      keptTail: keptTail,
      dropped: text.length - keptHead - keptTail,
    );
  }

  /// 最长前缀长度，闭区间 [0, text.length] 二分，最多 32 次测量调用。
  int _longestPrefixLength(String text, double budget) {
    int lo = 0;
    int hi = text.length;
    for (var step = 0; step < _maxBinarySteps && lo < hi; step++) {
      final mid = lo + (hi - lo + 1) ~/ 2;
      if (measureWidth(text.substring(0, mid)) <= budget) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  /// 最长后缀长度，闭区间 [0, text.length] 二分，最多 32 次测量调用。
  int _longestSuffixLength(String text, double budget) {
    int lo = 0;
    int hi = text.length;
    for (var step = 0; step < _maxBinarySteps && lo < hi; step++) {
      final mid = lo + (hi - lo + 1) ~/ 2;
      if (measureWidth(text.substring(text.length - mid)) <= budget) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
  static bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

  /// 头切点若把高代理单独留在前缀里，回退 1 位（方向：向前文退）。
  int _fixHeadCut(String text, int cut) {
    if (cut > 0 && cut < text.length && _isHighSurrogate(text.codeUnitAt(cut - 1))) {
      return cut - 1;
    }
    return cut;
  }

  /// 尾起点若指向低代理（落在代理对中间），前进 1 位跳过整个码点。
  int _fixTailStart(String text, int start) {
    if (start > 0 && start < text.length && _isLowSurrogate(text.codeUnitAt(start))) {
      return start + 1;
    }
    return start;
  }
}
