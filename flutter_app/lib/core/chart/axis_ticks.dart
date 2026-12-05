// file: lib/core/chart/axis_ticks.dart
//
// 纯 Dart 坐标轴刻度规划器。
// 输入数据区间与可用宽度，输出：刻度位置数组 + 抽稀后的标签数组 + 抽稀计数。
// 规则对应 TH-128 的 12 条语义，逐条见函数内注释。

import 'dart:math' as math;

/// 标签宽度估算函数签名（规则 7：可注入，验收用固定值构造重叠场景）。
typedef LabelWidthEstimator = double Function(String text);

/// 默认估算：每字符宽度 x 字符数 + 两侧 padding。
/// 全角字符算 1 份，半角算 0.55 份（CJK 比数字宽，统一按半角会低估导致重叠）。
double defaultLabelWidth(String text) {
  const double halfWidthUnit = 0.55;
  const double fullWidthUnit = 1.0;
  const double unitWidthPx = 8.0;
  const double paddingPx = 12.0;
  double units = 0;
  for (final int rune in text.runes) {
    // 0x2E80 以上基本为 CJK / 全角区段，粗略但稳定、确定性。
    units += rune > 0x2E7F ? fullWidthUnit : halfWidthUnit;
  }
  return units * unitWidthPx + paddingPx;
}

/// 抽稀后保留的单个标签（规则 11：index 指向 ticks 里的真实下标）。
class AxisTickLabel {
  const AxisTickLabel({
    required this.index,
    required this.value,
    required this.text,
    required this.align,
  });

  /// 该标签在 ticks 数组中的真实下标（抽稀后下标不连续是正常的）。
  final int index;

  /// 对应的刻度值（与 ticks[index] 一致）。
  final double value;

  /// 显示文本（规则 6）。
  final String text;

  /// 对齐建议（规则 9）：'start' | 'center' | 'end'。
  final String align;
}

/// 不可变结果对象。
class AxisTicksResult {
  AxisTicksResult({
    required List<double> ticks,
    required List<AxisTickLabel> labels,
    required this.lo,
    required this.hi,
    required this.step,
    required this.decimals,
    required this.labelsDropped,
    this.reason,
  })  : ticks = List<double>.unmodifiable(ticks),
        labels = List<AxisTickLabel>.unmodifiable(labels);

  /// 刻度位置数组（规则 4：闭区间两端都含、严格递增、全部落在 [lo, hi]）。
  final List<double> ticks;

  /// 抽稀后的标签数组（规则 8：labels.length <= ticks.length）。
  final List<AxisTickLabel> labels;

  /// 外扩后的区间下界（规则 3：lo <= min）。
  final double lo;

  /// 外扩后的区间上界（规则 3：hi >= max）。
  final double hi;

  /// nice 步长（规则 2：{1,2,5} x 10^n 中 >= rawStep 的最小值）。
  final double step;

  /// 步长的十进制精度（规则 5）。
  final int decimals;

  /// 被抽稀掉的标签数（规则 8：labelsDropped = tickCount - keptCount）。
  final int labelsDropped;

  /// 失败原因；正常为 null，非法输入为 'invalid-input'（规则 1）。
  final String? reason;

  int get tickCount => ticks.length;
  int get labelCount => labels.length;
  bool get isEmpty => ticks.isEmpty;
}

/// 规划入口。永不抛（规则 12）。
AxisTicksResult planAxisTicks({
  required double min,
  required double max,
  int targetTicks = 5,
  double availableWidth = 0,
  double labelGap = 8,
  LabelWidthEstimator labelWidthOf = defaultLabelWidth,
}) {
  // ---- 规则 1：输入净化（先于一切计算）----
  if (min.isNaN || min.isInfinite || max.isNaN || max.isInfinite) {
    return AxisTicksResult(
      ticks: const <double>[],
      labels: const <AxisTickLabel>[],
      lo: 0,
      hi: 0,
      step: 0,
      decimals: 0,
      labelsDropped: 0,
      reason: 'invalid-input',
    );
  }

  double loIn = min;
  double hiIn = max;
  if (loIn > hiIn) {
    // min > max 自动交换（不报错）。
    final double tmp = loIn;
    loIn = hiIn;
    hiIn = tmp;
  }

  if (loIn == hiIn) {
    // 退化：以该值为中心扩展，d = |v| * 0.05，v == 0 时 d = 1。
    final double v = loIn;
    double d = v.abs() * 0.05;
    if (d == 0) {
      d = 1;
    }
    loIn = v - d;
    hiIn = v + d;
  }

  final int target = targetTicks <= 0 ? 5 : targetTicks;
  final int divisions = math.max(target - 1, 1);

  // ---- 规则 2：nice 步长 ----
  double rawStep = (hiIn - loIn) / divisions;
  if (!rawStep.isFinite || rawStep <= 0) {
    // 兜底：按量纲估算，再走同一套上取。
    rawStep = math.max(math.max(loIn.abs(), hiIn.abs()), 1) / divisions;
  }
  final double step = _niceStep(rawStep);

  // ---- 规则 5：decimals 由量化后的 step 决定 ----
  final int decimals = _decimalsForStep(step);
  final double stepQ = _quantize(step, decimals);

  // ---- 规则 3：区间外扩（含浮点误差兜底）----
  double lo = (loIn / stepQ).floorToDouble() * stepQ;
  double hi = (hiIn / stepQ).ceilToDouble() * stepQ;
  if (lo > loIn) {
    lo -= stepQ; // floor 受浮点误差影响时的兜底
  }
  if (hi < hiIn) {
    hi += stepQ;
  }

  // ---- 规则 5：量化只允许往外偏，量化后仍要满足 lo <= min、hi >= max ----
  lo = _quantize(lo, decimals);
  hi = _quantize(hi, decimals);
  if (lo > loIn) {
    lo = _quantize(lo - stepQ, decimals);
  }
  if (hi < hiIn) {
    hi = _quantize(hi + stepQ, decimals);
  }

  // ---- 规则 4：刻度数组（闭区间两端都含；hi - lo == 0 时返单点数组）----
  final int count = 1 + ((hi - lo) / stepQ).round();
  final List<double> ticks = <double>[];
  if (count <= 1) {
    ticks.add(_quantize(lo, decimals));
  } else {
    for (int i = 0; i < count; i++) {
      final double t = _quantize(lo + i * stepQ, decimals);
      // 量化后极端情况下与前一格相等（不应发生，防御性跳过，保证严格递增）。
      if (ticks.isEmpty || t > ticks.last) {
        ticks.add(t);
      }
    }
  }

  // ---- 规则 6：标签文本 ----
  final List<String> texts =
      ticks.map((double t) => _formatLabel(t, decimals, stepQ)).toList();

  // ---- 规则 8：避让（只抽稀标签，不动刻度）----
  int keepEvery = 1;
  if (availableWidth.isFinite &&
      !availableWidth.isNaN &&
      availableWidth > 0 &&
      ticks.length > 1) {
    final double tickSpacing = availableWidth / (ticks.length - 1);
    double maxLabelWidth = 0;
    for (final String text in texts) {
      final double w = labelWidthOf(text);
      if (w > maxLabelWidth) {
        maxLabelWidth = w;
      }
    }
    final double minGap = maxLabelWidth + labelGap;
    if (tickSpacing < minGap) {
      keepEvery = (minGap / tickSpacing).ceil();
      if (keepEvery < 1) {
        keepEvery = 1;
      }
    }
  }

  // ---- 规则 8 + 规则 9：保留首尾 + 均匀取中间，并标注对齐 ----
  final List<int> kept = <int>[];
  for (int i = 0; i < ticks.length; i++) {
    if (i % keepEvery == 0 || i == ticks.length - 1) {
      kept.add(i);
    }
  }
  final List<AxisTickLabel> labels = <AxisTickLabel>[];
  for (int k = 0; k < kept.length; k++) {
    final int i = kept[k];
    String align = 'center';
    if (kept.length == 1) {
      align = 'center';
    } else if (k == 0) {
      align = 'start';
    } else if (k == kept.length - 1) {
      align = 'end';
    }
    labels.add(AxisTickLabel(
      index: i,
      value: ticks[i],
      text: texts[i],
      align: align,
    ));
  }
  final int labelsDropped = ticks.length - labels.length;

  return AxisTicksResult(
    ticks: ticks,
    labels: labels,
    lo: lo,
    hi: hi,
    step: stepQ,
    decimals: decimals,
    labelsDropped: labelsDropped,
    reason: null,
  );
}

/// 规则 2：取 {1, 2, 5} x 10^n 中 >= rawStep 的最小值（上取，不是就近）。
/// 负指数必须走得到：rawStep = 0.002 -> n = -3 -> 0.002。
double _niceStep(double rawStep) {
  final double base = (rawStep.isFinite && rawStep > 0) ? rawStep : 1.0;
  // epsilon 修正：log10(0.1) 可能算出 -1.0000000000000002 导致 floor 错一位。
  final int n = (math.log(base) / math.ln10 + 1e-9).floor();
  final double p = math.pow(10, n).toDouble();
  for (final int m in const <int>[1, 2, 5]) {
    final double candidate = m * p;
    // 相对容差：rawStep 几乎总带浮点噪声（0.1+0.2 除以 3 得 0.10000000000000001），
    // 裸 `>=` 会把"恰好 1x10^n"判成需要升档，步长凭空翻倍（0.1 -> 0.2）。
    if (base <= candidate * (1 + 1e-12)) {
      return candidate;
    }
  }
  // base 落在 (5 * 10^n, 10^(n+1)]，取 10 * 10^n = 1 * 10^(n+1)。
  return 10 * p;
}

/// 规则 5：decimals = max(0, -floor(log10(step)))。
int _decimalsForStep(double step) {
  if (!step.isFinite || step <= 0) {
    return 0;
  }
  final int n = (math.log(step) / math.ln10 + 1e-9).floor();
  return n < 0 ? -n : 0;
}

/// 规则 5：量化到 decimals 位小数，0.30000000000000004 -> 0.3；负零 -> 0。
double _quantize(double value, int decimals) {
  if (!value.isFinite) {
    return value;
  }
  final double q = double.parse(value.toStringAsFixed(decimals));
  // 负零（-0.0）必须收口成 0（规则 6 的文本层也依赖这里）。
  return q == 0 ? 0.0 : q;
}

/// 规则 6：标签文本。
/// decimals > 0 -> 定小数位；decimals == 0 -> 整数（不带 .0）。
/// 绝对值 >= 10000 且 step >= 1000 且 step 整（1000 的倍数）时可用 K/M/G，
/// 且仅当该值能整除后缀单位时才缩写，否则写全数字。
String _formatLabel(double value, int decimals, double step) {
  if (decimals > 0) {
    return value.toStringAsFixed(decimals);
  }
  final int v = value.round();
  final int absStep = step.round().abs();
  final bool absStepIsRound = absStep >= 1000 && absStep % 1000 == 0;
  if (v.abs() >= 10000 && step >= 1000 && absStepIsRound) {
    if (absStep % 1000000000 == 0 && v % 1000000000 == 0) {
      return '${v ~/ 1000000000}G';
    }
    if (absStep % 1000000 == 0 && v % 1000000 == 0) {
      return '${v ~/ 1000000}M';
    }
    if (v % 1000 == 0) {
      return '${v ~/ 1000}K';
    }
  }
  return '$v';
}
