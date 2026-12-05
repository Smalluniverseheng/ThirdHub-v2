// file: lib/core/text/bidi_layout.dart
/// 纯 Dart、零依赖的 run 粒度双向文本布局层。
///
/// 设计取舍（只写影响语义的部分）：
///  * 不实现完整 UBA，只在 run 粒度重排；run 内字符序恒不变。
///  * 分类器收到的是 Unicode 标量值：BMP 码元即自身，代理对合并成 > 0xFFFF 的值，
///    因此代理对不会被拆到两个方向里。
///  * 核心层不读系统时钟；性能计时由调用方注入的 nowUs 完成（自检库与测试采用此路径）。
///  * 所有夹取手写 if，不使用 clamp（避免 NaN 透传）。

/// 字符方向分类结果。调用方可以细分，但对外必须归到这三类。
enum BidiClass { ltr, rtl, neutral }

/// 段落基础方向。非法输入统一降级为 ltr 并置 degraded。
enum BidiBase { ltr, rtl }

/// 光标在 run 交界处的亲和性。
enum CaretAffinity { upstream, downstream }

/// 视觉行首字符所贴的边。
enum BidiSide { left, right }

/// 方向分类器；参数是 Unicode 标量值（见文件头说明）。
typedef DirClassify = BidiClass Function(int codeUnit);

/// run 宽度回调。纯逻辑层不量像素，宽度完全由调用方注入。
typedef RunWidth = num Function(BidiRun run);

/// 一个方向一致的 UTF-16 区间 [start, end)。
class BidiRun {
  final int start;
  final int end;
  final BidiClass dir;
  final bool moved;
  final int logicalIndex;

  const BidiRun({
    required this.start,
    required this.end,
    required this.dir,
    this.moved = false,
    this.logicalIndex = 0,
  });

  int get length => end - start;

  BidiRun copyWith({bool? moved, int? logicalIndex}) => BidiRun(
        start: start,
        end: end,
        dir: dir,
        moved: moved ?? this.moved,
        logicalIndex: logicalIndex ?? this.logicalIndex,
      );

  @override
  bool operator ==(Object other) =>
      other is BidiRun &&
      other.start == start &&
      other.end == end &&
      other.dir == dir &&
      other.moved == moved &&
      other.logicalIndex == logicalIndex;

  @override
  int get hashCode => Object.hash(start, end, dir, moved, logicalIndex);

  @override
  String toString() => 'BidiRun($start,$end,${dir.name},moved:$moved,logical:$logicalIndex)';
}

/// 带亲和性的光标换算结果。index 是 UTF-16 下标。
class BidiCaret {
  final int index;
  final CaretAffinity affinity;
  final bool snapped;

  const BidiCaret({
    required this.index,
    required this.affinity,
    this.snapped = false,
  });

  @override
  bool operator ==(Object other) =>
      other is BidiCaret &&
      other.index == index &&
      other.affinity == affinity &&
      other.snapped == snapped;

  @override
  int get hashCode => Object.hash(index, affinity, snapped);

  @override
  String toString() => 'BidiCaret($index,${affinity.name},snapped:$snapped)';
}

/// 可变诊断累加器。需要跨多次换算累计 snappedCount 时传入同一个实例。
class BidiDiag {
  int snappedCount = 0;
  bool degraded = false;

  @override
  String toString() => 'BidiDiag(snapped:$snappedCount,degraded:$degraded)';
}

/// 不可变布局报告。runs 是视觉顺序，logicalRuns 是逻辑顺序。
class BidiReport {
  final String text;
  final String visualText;
  final List<BidiRun> runs;
  final List<BidiRun> logicalRuns;
  final List<int> visualStartByLogicalRun;
  final int reorderCount;
  final int snappedCount;
  final List<BidiRun> overflowRuns;
  final bool degraded;
  final BidiBase base;
  final int textLength;

  const BidiReport({
    required this.text,
    required this.visualText,
    required this.runs,
    required this.logicalRuns,
    required this.visualStartByLogicalRun,
    required this.reorderCount,
    required this.snappedCount,
    required this.overflowRuns,
    required this.degraded,
    required this.base,
    required this.textLength,
  });

  BidiReport copyWith({List<BidiRun>? overflowRuns}) => BidiReport(
        text: text,
        visualText: visualText,
        runs: runs,
        logicalRuns: logicalRuns,
        visualStartByLogicalRun: visualStartByLogicalRun,
        reorderCount: reorderCount,
        snappedCount: snappedCount,
        overflowRuns: overflowRuns ?? this.overflowRuns,
        degraded: degraded,
        base: base,
        textLength: textLength,
      );

  @override
  bool operator ==(Object other) =>
      other is BidiReport &&
      other.text == text &&
      other.visualText == visualText &&
      _runListsEqual(other.runs, runs) &&
      _runListsEqual(other.logicalRuns, logicalRuns) &&
      _intListsEqual(other.visualStartByLogicalRun, visualStartByLogicalRun) &&
      other.reorderCount == reorderCount &&
      other.snappedCount == snappedCount &&
      _runListsEqual(other.overflowRuns, overflowRuns) &&
      other.degraded == degraded &&
      other.base == base &&
      other.textLength == textLength;

  @override
  int get hashCode => Object.hash(
        text,
        visualText,
        runs.length,
        logicalRuns.length,
        reorderCount,
        snappedCount,
        overflowRuns.length,
        degraded,
        base,
        textLength,
      );

  @override
  String toString() =>
      'BidiReport(runs:${runs.length},reordered:$reorderCount,snapped:$snappedCount,'
      'overflow:${overflowRuns.length},degraded:$degraded,base:${base.name})';
}

/// reorder 的纯结果。
class ReorderResult {
  final List<BidiRun> visualRuns;
  final List<int> visualStartByLogicalRun;
  final int reorderCount;

  const ReorderResult({
    required this.visualRuns,
    required this.visualStartByLogicalRun,
    required this.reorderCount,
  });
}

/// 一条视觉行。
class BidiLine {
  final List<BidiRun> runs;
  final BidiSide visualStartSide;
  final num width;

  const BidiLine({
    required this.runs,
    required this.visualStartSide,
    required this.width,
  });

  @override
  bool operator ==(Object other) =>
      other is BidiLine &&
      _runListsEqual(other.runs, runs) &&
      other.visualStartSide == visualStartSide &&
      other.width == width;

  @override
  int get hashCode => Object.hash(runs.length, visualStartSide, width);

  @override
  String toString() => 'BidiLine(${runs.length} runs,width:$width,side:${visualStartSide.name})';
}

/// 软换行结果。
class BidiLinesResult {
  final List<BidiLine> lines;
  final BidiReport report;

  const BidiLinesResult({required this.lines, required this.report});

  @override
  bool operator ==(Object other) =>
      other is BidiLinesResult &&
      other.report == report &&
      _lineListsEqual(other.lines, lines);

  @override
  int get hashCode => Object.hash(lines.length, report);

  @override
  String toString() => 'BidiLinesResult(${lines.length} lines,$report)';
}

bool _runListsEqual(List<BidiRun> a, List<BidiRun> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _intListsEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _lineListsEqual(List<BidiLine> a, List<BidiLine> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 极简默认分类器：ASCII 拉丁 = LTR，阿拉伯/希伯来主要区间 = RTL，其余 = neutral。
/// 这是近似实现，不覆盖完整 Unicode 双向属性表；生产环境应注入自己的分类器。
BidiClass defaultClassify(int codeUnit) {
  final c = codeUnit;
  if (c >= 0x41 && c <= 0x5A) return BidiClass.ltr;
  if (c >= 0x61 && c <= 0x7A) return BidiClass.ltr;
  if (c >= 0x0590 && c <= 0x05FF) return BidiClass.rtl;
  if (c >= 0x0600 && c <= 0x06FF) return BidiClass.rtl;
  if (c >= 0x0750 && c <= 0x077F) return BidiClass.rtl;
  if (c >= 0x08A0 && c <= 0x08FF) return BidiClass.rtl;
  if (c >= 0xFB1D && c <= 0xFB4F) return BidiClass.rtl;
  if (c >= 0xFB50 && c <= 0xFDFF) return BidiClass.rtl;
  if (c >= 0xFE70 && c <= 0xFEFF) return BidiClass.rtl;
  return BidiClass.neutral;
}

BidiClass _dirOfBase(BidiBase base) =>
    base == BidiBase.rtl ? BidiClass.rtl : BidiClass.ltr;

/// UTF-16 下标处的 Unicode 标量值；代理对合并，孤立代理按原码元返回。
int codePointAt(String text, int index) {
  final high = text.codeUnitAt(index);
  if (high >= 0xD800 && high <= 0xDBFF && index + 1 < text.length) {
    final low = text.codeUnitAt(index + 1);
    if (low >= 0xDC00 && low <= 0xDFFF) {
      return 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
    }
  }
  return high;
}

/// 接受 enum / 0|1 / 'ltr'|'rtl'，其余降级为 ltr。
BidiBase resolveBase(Object? base, {BidiDiag? diag}) {
  if (base == BidiBase.ltr || base == 0 || base == 'ltr' || base == 'LTR') {
    return BidiBase.ltr;
  }
  if (base == BidiBase.rtl || base == 1 || base == 'rtl' || base == 'RTL') {
    return BidiBase.rtl;
  }
  diag?.degraded = true;
  return BidiBase.ltr;
}

/// 按逻辑顺序切 run。中性连续段整体归属前一个强方向，无前驱则归属段落基础方向。
List<BidiRun> runsOf(
  String text, {
  Object? base = BidiBase.ltr,
  DirClassify? classify,
  BidiDiag? diag,
}) {
  final d = diag ?? BidiDiag();
  final b = resolveBase(base, diag: d);
  final baseDir = _dirOfBase(b);
  if (text.isEmpty) {
    return List<BidiRun>.unmodifiable(const <BidiRun>[]);
  }
  final classifier = classify ?? defaultClassify;
  final out = <BidiRun>[];
  BidiClass? lastStrong;
  BidiClass? currentDir;
  int start = 0;
  int i = 0;
  while (i < text.length) {
    final cp = codePointAt(text, i);
    BidiClass cls;
    try {
      cls = classifier(cp);
    } catch (_) {
      d.degraded = true;
      return List<BidiRun>.unmodifiable(<BidiRun>[
        BidiRun(start: 0, end: text.length, dir: baseDir, logicalIndex: 0),
      ]);
    }
    if (cls != BidiClass.ltr && cls != BidiClass.rtl) {
      cls = BidiClass.neutral;
    }
    final resolved = cls == BidiClass.neutral ? (lastStrong ?? baseDir) : cls;
    if (cls != BidiClass.neutral) {
      lastStrong = cls;
    }
    if (currentDir == null) {
      currentDir = resolved;
      start = i;
    } else if (currentDir != resolved) {
      out.add(BidiRun(start: start, end: i, dir: currentDir, logicalIndex: out.length));
      currentDir = resolved;
      start = i;
    }
    i += cp > 0xFFFF ? 2 : 1;
  }
  if (currentDir != null) {
    out.add(BidiRun(
      start: start,
      end: text.length,
      dir: currentDir,
      logicalIndex: out.length,
    ));
  }
  return List<BidiRun>.unmodifiable(out);
}

/// run 位置重排：与基础方向同向的 run 留在原槽位，反向 run 在槽位间逆序。
/// run 内部字符顺序不变。
ReorderResult reorder(
  List<BidiRun> runs, {
  Object? base = BidiBase.ltr,
  BidiDiag? diag,
}) {
  final d = diag ?? BidiDiag();
  final b = resolveBase(base, diag: d);
  if (runs.isEmpty) {
    return ReorderResult(
      visualRuns: List<BidiRun>.unmodifiable(const <BidiRun>[]),
      visualStartByLogicalRun: List<int>.unmodifiable(const <int>[]),
      reorderCount: 0,
    );
  }
  final sameDir = _dirOfBase(b);
  final opposite = <BidiRun>[];
  for (final r in runs) {
    if (r.dir != sameDir) {
      opposite.add(r);
    }
  }
  final reversedOpposite = opposite.reversed.toList(growable: false);
  int pointer = 0;
  final visual = <BidiRun>[];
  for (final r in runs) {
    if (r.dir == sameDir) {
      visual.add(r.copyWith(moved: false, logicalIndex: r.logicalIndex));
    } else {
      final picked = reversedOpposite[pointer++];
      visual.add(picked.copyWith(
        moved: picked.start != r.start,
        logicalIndex: picked.logicalIndex,
      ));
    }
  }
  final starts = List<int>.filled(runs.length, 0);
  int acc = 0;
  for (final vr in visual) {
    final li = vr.logicalIndex;
    if (li >= 0 && li < starts.length) {
      starts[li] = acc;
    }
    acc += vr.length;
  }
  int moved = 0;
  for (final vr in visual) {
    if (vr.moved) moved++;
  }
  return ReorderResult(
    visualRuns: List<BidiRun>.unmodifiable(visual),
    visualStartByLogicalRun: List<int>.unmodifiable(starts),
    reorderCount: moved,
  );
}

String _visualTextOf(String text, List<BidiRun> visual) {
  final buf = StringBuffer();
  for (final r in visual) {
    if (r.start >= 0 && r.end <= text.length && r.end >= r.start) {
      buf.write(text.substring(r.start, r.end));
    }
  }
  return buf.toString();
}

/// 主入口：切 run + 重排 + 诊断。
/// caretProbe 可选，批量换算逻辑下标并把其中的吸附次数写进 report.snappedCount。
BidiReport layout(
  String text, {
  Object? base = BidiBase.ltr,
  DirClassify? classify,
  BidiDiag? diag,
  List<int>? caretProbe,
}) {
  final d = diag ?? BidiDiag();
  final b = resolveBase(base, diag: d);
  final logical = runsOf(text, base: b, classify: classify, diag: d);
  final re = reorder(logical, base: b, diag: d);
  final visualText = _visualTextOf(text, re.visualRuns);
  int snapped = 0;
  if (caretProbe != null && caretProbe.isNotEmpty) {
    final probe = BidiReport(
      text: text,
      visualText: visualText,
      runs: re.visualRuns,
      logicalRuns: logical,
      visualStartByLogicalRun: re.visualStartByLogicalRun,
      reorderCount: re.reorderCount,
      snappedCount: 0,
      overflowRuns: List<BidiRun>.unmodifiable(const <BidiRun>[]),
      degraded: d.degraded,
      base: b,
      textLength: text.length,
    );
    for (final x in caretProbe) {
      if (logicalToVisual(x, probe, diag: d).snapped) {
        snapped++;
      }
    }
  }
  return BidiReport(
    text: text,
    visualText: visualText,
    runs: re.visualRuns,
    logicalRuns: logical,
    visualStartByLogicalRun: re.visualStartByLogicalRun,
    reorderCount: re.reorderCount,
    snappedCount: snapped,
    overflowRuns: List<BidiRun>.unmodifiable(const <BidiRun>[]),
    degraded: d.degraded,
    base: b,
    textLength: text.length,
  );
}

/// 逻辑下标 → 视觉下标。落在代理对中间时吸附到码点起点并累计 snappedCount。
/// preferUpstream 为真且位于 run 起点时，返回前一个 run 在视觉上的末尾。
BidiCaret logicalToVisual(
  int index,
  BidiReport report, {
  bool preferUpstream = false,
  BidiDiag? diag,
}) {
  final d = diag ?? BidiDiag();
  final n = report.textLength;
  var x = index;
  if (x < 0) x = 0;
  if (x > n) x = n;
  var snapped = false;
  if (x > 0 && x < n) {
    final hi = report.text.codeUnitAt(x - 1);
    final lo = report.text.codeUnitAt(x);
    if (hi >= 0xD800 && hi <= 0xDBFF && lo >= 0xDC00 && lo <= 0xDFFF) {
      x -= 1;
      snapped = true;
      d.snappedCount++;
    }
  }
  if (n == 0 || x >= n) {
    return BidiCaret(
      index: n,
      affinity: CaretAffinity.downstream,
      snapped: snapped,
    );
  }
  final logical = report.logicalRuns;
  for (var i = 0; i < logical.length; i++) {
    final r = logical[i];
    if (x < r.start || x >= r.end) continue;
    final local = x - r.start;
    final vs = report.visualStartByLogicalRun[i];
    if (preferUpstream && local == 0 && x > 0 && i > 0) {
      final up = logical[i - 1];
      final upStart = report.visualStartByLogicalRun[i - 1];
      return BidiCaret(
        index: upStart + up.length,
        affinity: CaretAffinity.upstream,
        snapped: snapped,
      );
    }
    return BidiCaret(
      index: vs + local,
      affinity: preferUpstream ? CaretAffinity.upstream : CaretAffinity.downstream,
      snapped: snapped,
    );
  }
  return BidiCaret(
    index: n,
    affinity: CaretAffinity.downstream,
    snapped: snapped,
  );
}

/// 视觉下标 → 逻辑下标。默认取后一个 run 的开头；preferUpstream 取前一个 run 的末尾。
BidiCaret visualToLogical(
  int index,
  BidiReport report, {
  bool preferUpstream = false,
  BidiDiag? diag,
}) {
  final d = diag ?? BidiDiag();
  final n = report.textLength;
  var v = index;
  if (v < 0) v = 0;
  if (v > n) v = n;
  var snapped = false;
  if (v > 0 && v < n) {
    final hi = report.visualText.codeUnitAt(v - 1);
    final lo = report.visualText.codeUnitAt(v);
    if (hi >= 0xD800 && hi <= 0xDBFF && lo >= 0xDC00 && lo <= 0xDFFF) {
      v -= 1;
      snapped = true;
      d.snappedCount++;
    }
  }
  if (v >= n) {
    return BidiCaret(
      index: n,
      affinity: CaretAffinity.downstream,
      snapped: snapped,
    );
  }
  final visual = report.runs;
  var acc = 0;
  for (var i = 0; i < visual.length; i++) {
    final r = visual[i];
    if (v >= acc && v < acc + r.length) {
      final local = v - acc;
      if (preferUpstream && local == 0 && i > 0) {
        return BidiCaret(
          index: visual[i - 1].end,
          affinity: CaretAffinity.upstream,
          snapped: snapped,
        );
      }
      return BidiCaret(
        index: r.start + local,
        affinity: preferUpstream ? CaretAffinity.upstream : CaretAffinity.downstream,
        snapped: snapped,
      );
    }
    acc += r.length;
  }
  return BidiCaret(
    index: n,
    affinity: CaretAffinity.downstream,
    snapped: snapped,
  );
}

/// 软换行：只在 run 边界断开，按视觉顺序累加宽度。
/// 单个 run 超宽时独占一行并记入 overflowRuns，绝不从中间切开。
BidiLinesResult breakLines(
  String text, {
  required num maxWidth,
  required RunWidth widthOf,
  Object? base = BidiBase.ltr,
  DirClassify? classify,
  BidiDiag? diag,
}) {
  final d = diag ?? BidiDiag();
  final report = layout(text, base: base, classify: classify, diag: d);
  final side = report.base == BidiBase.rtl ? BidiSide.right : BidiSide.left;
  var limit = maxWidth;
  if (limit != limit) limit = 0;
  if (limit < 0) limit = 0;
  final lines = <BidiLine>[];
  final overflow = <BidiRun>[];
  var current = <BidiRun>[];
  var currentWidth = 0.0;
  for (final r in report.runs) {
    var w = 0.0;
    try {
      final raw = widthOf(r);
      if (raw == raw) w = raw.toDouble();
      if (w < 0) w = 0;
    } catch (_) {
      d.degraded = true;
      w = 0;
    }
    if (w > limit) {
      if (current.isNotEmpty) {
        lines.add(BidiLine(
          runs: List<BidiRun>.unmodifiable(current),
          visualStartSide: side,
          width: currentWidth,
        ));
        current = <BidiRun>[];
        currentWidth = 0;
      }
      lines.add(BidiLine(
        runs: List<BidiRun>.unmodifiable(<BidiRun>[r]),
        visualStartSide: side,
        width: w,
      ));
      overflow.add(r);
      continue;
    }
    if (current.isNotEmpty && currentWidth + w > limit) {
      lines.add(BidiLine(
        runs: List<BidiRun>.unmodifiable(current),
        visualStartSide: side,
        width: currentWidth,
      ));
      current = <BidiRun>[];
      currentWidth = 0;
    }
    current.add(r);
    currentWidth += w;
  }
  if (current.isNotEmpty) {
    lines.add(BidiLine(
      runs: List<BidiRun>.unmodifiable(current),
      visualStartSide: side,
      width: currentWidth,
    ));
  }
  return BidiLinesResult(
    lines: List<BidiLine>.unmodifiable(lines),
    report: report.copyWith(
      overflowRuns: List<BidiRun>.unmodifiable(overflow),
    ),
  );
}
