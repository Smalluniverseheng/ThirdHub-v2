// file: lib/core/theme/contrast_guard.dart
import 'dart:math' as math;

/// 文本/非文本用途。非文本（图标、边框、焦点框）阈值不同于普通文本。
enum UsageClass { text, nonText }

/// 字号分类：大文本为 >= 18pt 或 >= 14pt 且粗体。
enum TextSizeClass { normal, large }

/// WCAG 等级。
enum ContrastLevel { aa, aaa }

/// 明度推移方向；null 表示自动。
enum ForegroundPreference { light, dark }

/// 四舍五入到 1e-6，用于确定性比较。
double _q6(double x) => (x * 1000000.0).round() / 1000000.0;

/// 四舍五入到 1e-3，用于与阈值比较。
double _q3(double x) => (x * 1000.0).round() / 1000.0;

double _clamp01(double x) {
  if (x.isNaN) return 0.0;
  if (x <= 0.0) return 0.0;
  if (x >= 1.0) return 1.0;
  return x;
}

double _cube(double x) => x * x * x;

double _cbrt(double x) {
  if (x == 0.0 || x.isNaN) return 0.0;
  return x < 0.0 ? -math.pow(-x, 1.0 / 3.0).toDouble() : math.pow(x, 1.0 / 3.0).toDouble();
}

/// sRGB 通道线性化：低值走线性段，其余走 2.4 次幂段。
double linearize(double channel) {
  final c = _clamp01(channel);
  if (c <= 0.03928) return c / 12.92;
  return math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

/// [linearize] 的逆函数，分界点取 0.03928 / 12.92 保证往返一致。
double delinearize(double linearChannel) {
  final c = _clamp01(linearChannel);
  if (c <= 0.03928 / 12.92) return c * 12.92;
  return 1.055 * math.pow(c, 1.0 / 2.4).toDouble() - 0.055;
}

/// 零依赖颜色：0~1 浮点，构造时夹取，NaN 归零并记录 notes。
class RgbaColor {
  final double r;
  final double g;
  final double b;
  final double a;
  final List<String> notes;

  factory RgbaColor(double r, double g, double b, [double a = 1.0]) {
    final notes = <String>[];

    double clean(double value, String name) {
      if (value.isNaN) {
        notes.add('$name 为 NaN，已归零');
        return 0.0;
      }
      if (value.isInfinite) {
        final v = value.isNegative ? 0.0 : 1.0;
        notes.add('$name 为无穷大，已夹取为 $v');
        return v;
      }
      if (value < 0.0) {
        notes.add('$name 越界（<0），已夹取为 0');
        return 0.0;
      }
      if (value > 1.0) {
        notes.add('$name 越界（>1），已夹取为 1');
        return 1.0;
      }
      return value.toDouble();
    }

    return RgbaColor._(
      clean(r, 'r'),
      clean(g, 'g'),
      clean(b, 'b'),
      clean(a, 'a'),
      List<String>.unmodifiable(notes),
    );
  }

  RgbaColor._(this.r, this.g, this.b, this.a, this.notes);

  RgbaColor withAlpha(double newAlpha) => RgbaColor._(
        r,
        g,
        b,
        _clamp01(newAlpha),
        notes,
      );

  RgbaColor withNotes(List<String> extra) {
    if (extra.isEmpty) return this;
    final merged = <String>[...notes];
    for (final note in extra) {
      if (!merged.contains(note)) merged.add(note);
    }
    return RgbaColor._(r, g, b, a, List<String>.unmodifiable(merged));
  }

  @override
  bool operator ==(Object other) =>
      other is RgbaColor &&
      _q6(r) == _q6(other.r) &&
      _q6(g) == _q6(other.g) &&
      _q6(b) == _q6(other.b) &&
      _q6(a) == _q6(other.a);

  @override
  int get hashCode => Object.hash(_q6(r), _q6(g), _q6(b), _q6(a));

  @override
  String toString() => 'RgbaColor(${r.toStringAsFixed(4)}, '
      '${g.toStringAsFixed(4)}, ${b.toStringAsFixed(4)}, ${a.toStringAsFixed(4)})';
}

final RgbaColor kWhite = RgbaColor(1.0, 1.0, 1.0, 1.0);
final RgbaColor kBlack = RgbaColor(0.0, 0.0, 0.0, 1.0);

/// 相对亮度：必须在线性化之后加权。
double relativeLuminance(RgbaColor color) =>
    0.2126 * linearize(color.r) +
    0.7152 * linearize(color.g) +
    0.0722 * linearize(color.b);

class _LinearPixel {
  final double r;
  final double g;
  final double b;
  final double a;

  const _LinearPixel(this.r, this.g, this.b, this.a);
}

_LinearPixel _toLinear(RgbaColor c) =>
    _LinearPixel(linearize(c.r), linearize(c.g), linearize(c.b), c.a);

/// Porter-Duff source-over，全部在线性空间完成。
_LinearPixel _composeLinear(_LinearPixel top, _LinearPixel bottom, List<String> notes) {
  final outA = top.a + bottom.a * (1.0 - top.a);
  if (outA <= 1e-12) {
    notes.add('全透明输入已降级为不透明白底');
    return const _LinearPixel(1.0, 1.0, 1.0, 1.0);
  }
  final topW = top.a / outA;
  final bottomW = bottom.a * (1.0 - top.a) / outA;
  return _LinearPixel(
    top.r * topW + bottom.r * bottomW,
    top.g * topW + bottom.g * bottomW,
    top.b * topW + bottom.b * bottomW,
    outA,
  );
}

_LinearPixel _composeColorOver(RgbaColor top, _LinearPixel bottom, List<String> notes) =>
    _composeLinear(_toLinear(top), bottom, notes);

_LinearPixel _composeColors(RgbaColor top, RgbaColor bottom, List<String> notes) =>
    _composeLinear(_toLinear(top), _toLinear(bottom), notes);

RgbaColor _materialize(_LinearPixel p, List<String> extraNotes) {
  final notes = <String>[...extraNotes];
  if (p.a < 1.0 - 1e-12) {
    notes.add('合成结果仍带 alpha，已压在不透明白底上');
  }
  return RgbaColor(
    delinearize(p.r),
    delinearize(p.g),
    delinearize(p.b),
    1.0,
  ).withNotes(notes);
}

/// 把 [fg] 合成到 [bg] 上；[bg] 带 alpha 时先按 [under] 合成。
/// 默认 under 为不透明白。返回的 notes 记录降级/合成行为。
RgbaColor compositeOver(RgbaColor fg, RgbaColor bg, {RgbaColor? under}) {
  final notes = <String>[...fg.notes, ...bg.notes];
  final backdrop = under ?? kWhite;
  _LinearPixel bgLinear;
  if (bg.a < 1.0 - 1e-12) {
    notes.add('背景半透明已按 under 合成');
    bgLinear = _composeColors(bg, backdrop, notes);
  } else {
    bgLinear = _toLinear(bg);
  }
  final result = _composeColorOver(fg, bgLinear, notes);
  return _materialize(result, notes);
}

/// 取得不透明的有效背景：半透明时按 under 合成。
_LinearPixel _effectiveBackground(RgbaColor bg, RgbaColor under, List<String> notes) {
  if (bg.a >= 1.0 - 1e-12) return _toLinear(bg);
  notes.add('背景半透明已按 under 合成');
  var result = _composeColors(bg, under, notes);
  if (result.a < 1.0 - 1e-12) {
    result = _composeLinear(result, _toLinear(kWhite), notes);
  }
  return result;
}

double _ratioFromLinear(RgbaColor fg, _LinearPixel bgLinear, List<String> notes) {
  _LinearPixel fgLinear = _toLinear(fg);
  if (fg.a < 1.0 - 1e-12) {
    fgLinear = _composeLinear(fgLinear, bgLinear, notes);
  } else if (fgLinear.a < 1.0 - 1e-12) {
    fgLinear = _composeLinear(fgLinear, _toLinear(kWhite), notes);
  }
  final fgY = 0.2126 * fgLinear.r + 0.7152 * fgLinear.g + 0.0722 * fgLinear.b;
  final bgY = 0.2126 * bgLinear.r + 0.7152 * bgLinear.g + 0.0722 * bgLinear.b;
  final hi = math.max(fgY, bgY);
  final lo = math.min(fgY, bgY);
  final ratio = (hi + 0.05) / (lo + 0.05);
  return ratio.isNaN ? 1.0 : math.max(1.0, ratio);
}

double _ratioWithNotes(RgbaColor fg, RgbaColor bg, RgbaColor under, List<String> notes) {
  final bgLinear = _effectiveBackground(bg, under, notes);
  return _ratioFromLinear(fg, bgLinear, notes);
}

/// 对比度：大小自动交换，任何情况下 >= 1。
double contrastRatio(RgbaColor a, RgbaColor b, {RgbaColor? under}) {
  final notes = <String>[];
  return _ratioWithNotes(a, b, under ?? kWhite, notes);
}

/// AA/AAA × text/nonText × normal/large 阈值表。
double requiredRatio(UsageClass usage, TextSizeClass sizeClass, ContrastLevel level) {
  if (usage == UsageClass.nonText) {
    return level == ContrastLevel.aa ? 3.0 : 4.5;
  }
  if (sizeClass == TextSizeClass.large) {
    return level == ContrastLevel.aa ? 3.0 : 4.5;
  }
  return level == ContrastLevel.aa ? 4.5 : 7.0;
}

/// 判定结果。ratio 与阈值比较时统一舍到 1e-3。
class ContrastVerdict {
  final double ratio;
  final bool passesAa;
  final bool passesAaa;
  final double required;
  final double margin;
  final List<String> notes;

  ContrastVerdict({
    required this.ratio,
    required this.passesAa,
    required this.passesAaa,
    required this.required,
    required this.margin,
    List<String> notes = const <String>[],
  }) : notes = List<String>.unmodifiable(notes);

  bool passesFor(ContrastLevel level) =>
      level == ContrastLevel.aa ? passesAa : passesAaa;

  @override
  String toString() => 'ContrastVerdict(ratio=${ratio.toStringAsFixed(3)}, '
      'required=${required.toStringAsFixed(1)}, aa=$passesAa, aaa=$passesAaa)';
}

ContrastVerdict evaluate(
  RgbaColor fg,
  RgbaColor bg, {
  UsageClass usage = UsageClass.text,
  TextSizeClass sizeClass = TextSizeClass.normal,
  ContrastLevel level = ContrastLevel.aa,
  RgbaColor? under,
}) {
  final notes = <String>[...fg.notes, ...bg.notes];
  final ratio = _ratioWithNotes(fg, bg, under ?? kWhite, notes);
  final requiredAa = requiredRatio(usage, sizeClass, ContrastLevel.aa);
  final requiredAaa = requiredRatio(usage, sizeClass, ContrastLevel.aaa);
  final required = requiredRatio(usage, sizeClass, level);
  return ContrastVerdict(
    ratio: ratio,
    passesAa: _q3(ratio) >= requiredAa,
    passesAaa: _q3(ratio) >= requiredAaa,
    required: required,
    margin: ratio - required,
    notes: notes,
  );
}

/// OKLab（D65），L/a/b 均为双精度。
class Oklab {
  final double L;
  final double a;
  final double b;

  const Oklab(this.L, this.a, this.b);

  double get chroma => math.sqrt(a * a + b * b);

  /// 色相角（度），范围 [0, 360)。
  double get hueDegrees {
    final h = math.atan2(b, a) * 180.0 / math.pi;
    return h < 0.0 ? h + 360.0 : h;
  }

  Oklab withLightness(double lightness) => Oklab(lightness, a, b);

  Oklab scaledChroma(double k) => Oklab(L, a * k, b * k);

  double distanceTo(Oklab other) => math.sqrt(
        (L - other.L) * (L - other.L) +
            (a - other.a) * (a - other.a) +
            (b - other.b) * (b - other.b),
      );

  @override
  bool operator ==(Object other) =>
      other is Oklab &&
      _q6(L) == _q6(other.L) &&
      _q6(a) == _q6(other.a) &&
      _q6(b) == _q6(other.b);

  @override
  int get hashCode => Object.hash(_q6(L), _q6(a), _q6(b));

  @override
  String toString() =>
      'Oklab(${L.toStringAsFixed(4)}, ${a.toStringAsFixed(4)}, ${b.toStringAsFixed(4)})';
}

Oklab toOklab(RgbaColor color) {
  final r = linearize(color.r);
  final g = linearize(color.g);
  final b = linearize(color.b);
  final l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
  final m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
  final s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;
  final l_ = _cbrt(l);
  final m_ = _cbrt(m);
  final s_ = _cbrt(s);
  return Oklab(
    0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
    1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
    0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_,
  );
}

List<double> _linearFromOklab(Oklab lab) {
  final l_ = lab.L + 0.3963377774 * lab.a + 0.2158037573 * lab.b;
  final m_ = lab.L - 0.1055613458 * lab.a - 0.0638541728 * lab.b;
  final s_ = lab.L - 0.0894841775 * lab.a - 1.2914855480 * lab.b;
  final l = _cube(l_);
  final m = _cube(m_);
  final s = _cube(s_);
  return <double>[
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
  ];
}

bool _inGamut(List<double> linear) => linear.every(
      (v) => v >= -1e-7 && v <= 1.0 + 1e-7,
    );

/// OKLab → sRGB。越界时二分降低 chroma（保持 a/b 比例即色相），
/// 绝不对 RGB 三分量直接 clamp。
RgbaColor fromOklab(Oklab lab) {
  final l = _clamp01(lab.L);
  var a = lab.a;
  var b = lab.b;
  var linear = _linearFromOklab(Oklab(l, a, b));
  if (!_inGamut(linear)) {
    var low = 0.0;
    var high = 1.0;
    for (var i = 0; i < 12; i++) {
      final k = (low + high) / 2.0;
      if (_inGamut(_linearFromOklab(Oklab(l, a * k, b * k)))) {
        low = k;
      } else {
        high = k;
      }
    }
    a = a * low;
    b = b * low;
    linear = _linearFromOklab(Oklab(l, a, b));
  }
  return RgbaColor(
    delinearize(linear[0]),
    delinearize(linear[1]),
    delinearize(linear[2]),
    1.0,
  );
}

/// 自动前景色建议。
class Suggestion {
  final RgbaColor color;
  final double achievedContrast;
  final bool reaches;
  final double shift;
  final bool bestEffort;
  final List<String> notes;

  Suggestion({
    required this.color,
    required this.achievedContrast,
    required this.reaches,
    required this.shift,
    required this.bestEffort,
    List<String> notes = const <String>[],
  }) : notes = List<String>.unmodifiable(notes);

  @override
  String toString() => 'Suggestion(color=$color, ratio='
      '${achievedContrast.toStringAsFixed(3)}, reaches=$reaches, '
      'shift=${shift.toStringAsFixed(3)}, bestEffort=$bestEffort)';
}

class _Candidate {
  final RgbaColor color;
  final double ratio;
  final double shift;

  const _Candidate(this.color, this.ratio, this.shift);
}

/// 保色相、只动 OKLab 的 L 轴找刚好够用的前景色。
/// [foreground] 为待调整的前景（默认不透明白），其 alpha 会被保留。
Suggestion suggestForeground(
  RgbaColor bg, {
  RgbaColor? foreground,
  UsageClass usage = UsageClass.text,
  TextSizeClass sizeClass = TextSizeClass.normal,
  ContrastLevel level = ContrastLevel.aa,
  ForegroundPreference? prefer,
  RgbaColor? under,
  int maxSteps = 24,
  double maxShift = 0.35,
}) {
  final notes = <String>[...bg.notes];
  final base = foreground ?? kWhite;
  notes.addAll(base.notes);
  final bgLinear = _effectiveBackground(bg, under ?? kWhite, notes);
  final required = requiredRatio(usage, sizeClass, level);
  final baseLab = toOklab(base);
  final candidates = <_Candidate>[];

  void addCandidate(RgbaColor color) {
    final ratio = _ratioFromLinear(color, bgLinear, notes);
    final shift = toOklab(color).distanceTo(baseLab);
    candidates.add(_Candidate(color, ratio, shift));
  }

  addCandidate(base);

  final directions = <ForegroundPreference>[];
  if (prefer == null || prefer == ForegroundPreference.light) {
    directions.add(ForegroundPreference.light);
  }
  if (prefer == null || prefer == ForegroundPreference.dark) {
    directions.add(ForegroundPreference.dark);
  }

  // 黑白两个端点候选：达标且位移小时优先，用来避开不必要的色相推移。
  if (directions.contains(ForegroundPreference.light)) {
    addCandidate(kWhite.withAlpha(base.a));
  }
  if (directions.contains(ForegroundPreference.dark)) {
    addCandidate(kBlack.withAlpha(base.a));
  }

  final steps = maxSteps < 0 ? 0 : maxSteps;
  for (final direction in directions) {
    final baseL = _clamp01(baseLab.L);
    double lo;
    double hi;
    if (direction == ForegroundPreference.light) {
      lo = baseL;
      hi = 1.0;
    } else {
      lo = 0.0;
      hi = baseL;
    }
    if (hi - lo < 1e-9) continue;

    for (var step = 0; step < steps; step++) {
      final mid = (lo + hi) / 2.0;
      final candidate =
          fromOklab(baseLab.withLightness(mid)).withAlpha(base.a);
      addCandidate(candidate);
      final ratio = candidates.last.ratio;
      final reachesNow = _q3(ratio) >= required;
      if (direction == ForegroundPreference.light) {
        if (reachesNow) {
          hi = mid;
        } else {
          lo = mid;
        }
      } else {
        if (reachesNow) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      if ((ratio - required).abs() <= 0.02 || (hi - lo) < 1e-4) break;
    }
  }

  final reaching = candidates.where((c) => _q3(c.ratio) >= required).toList();
  _Candidate best;
  if (reaching.isNotEmpty) {
    reaching.sort((x, y) {
      final byShift = x.shift.compareTo(y.shift);
      return byShift != 0 ? byShift : y.ratio.compareTo(x.ratio);
    });
    best = reaching.first;
  } else {
    candidates.sort((x, y) {
      final byRatio = y.ratio.compareTo(x.ratio);
      return byRatio != 0 ? byRatio : x.shift.compareTo(y.shift);
    });
    best = candidates.first;
    notes.add('未达到目标对比度，已返回过程中最好的候选');
  }

  final reaches = _q3(best.ratio) >= required;
  final tooFar = best.shift > maxShift;
  if (tooFar) {
    notes.add('OKLab 位移超过 maxShift，标记为 bestEffort');
  }
  if (steps == 0) {
    notes.add('maxSteps 为 0，仅比较端点候选');
  }

  return Suggestion(
    color: best.color,
    achievedContrast: best.ratio,
    reaches: reaches,
    shift: best.shift,
    bestEffort: !reaches || tooFar,
    notes: notes,
  );
}

class AuditEntry {
  final RgbaColor foreground;
  final ContrastVerdict verdict;
  final bool needsChange;
  final Suggestion? suggestion;

  const AuditEntry({
    required this.foreground,
    required this.verdict,
    required this.needsChange,
    this.suggestion,
  });
}

class AuditResult {
  final List<AuditEntry> entries;
  final int failedCount;
  final List<String> notes;

  AuditResult({
    required this.entries,
    required this.failedCount,
    List<String> notes = const <String>[],
  }) : notes = List<String>.unmodifiable(notes);
}

/// 批量审查：每个前景给出判定、是否改色与（必要时）建议。
AuditResult auditAll(
  RgbaColor bg,
  List<RgbaColor> fgs, {
  UsageClass usage = UsageClass.text,
  TextSizeClass sizeClass = TextSizeClass.normal,
  ContrastLevel level = ContrastLevel.aa,
  RgbaColor? under,
}) {
  final entries = <AuditEntry>[];
  final notes = <String>[...bg.notes];
  for (final fg in fgs) {
    final verdict = evaluate(
      fg,
      bg,
      usage: usage,
      sizeClass: sizeClass,
      level: level,
      under: under,
    );
    final needsChange = !verdict.passesFor(level);
    Suggestion? suggestion;
    if (needsChange) {
      suggestion = suggestForeground(
        bg,
        foreground: fg,
        usage: usage,
        sizeClass: sizeClass,
        level: level,
        under: under,
      );
    }
    entries.add(AuditEntry(
      foreground: fg,
      verdict: verdict,
      needsChange: needsChange,
      suggestion: suggestion,
    ));
  }
  return AuditResult(
    entries: List<AuditEntry>.unmodifiable(entries),
    failedCount: entries.where((e) => e.needsChange).length,
    notes: notes,
  );
}
