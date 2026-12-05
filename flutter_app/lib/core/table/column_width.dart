// file: lib/core/table/column_width.dart
//
// 列宽求解层：纯 Dart、零依赖、无状态。
// 只回答三个问题：给定总宽各列多宽 / 拖边界后各列多宽 / 双击某列按内容多宽。

import 'dart:math' as math;

/// 1/64 像素栅格。
const double _kGrid = 64.0;

/// 迭代收敛判据（远小于 1/64，避免把浮点噪声当成需求）。
const double _kEps = 1e-9;

/// 对齐后允许的 Σ 偏差；超过它才记 [WidthResult.snapped]。
const double _kSnapTolerance = 1.0 / 32.0;

/// 分摊轮数上限，防止脏值导致的死循环。
const int _kMaxRounds = 128;

/// maxWidth 的默认「软无界」，仍是有限值，满足「净化后全部有限」。
const double _kSoftCeiling = 1e9;

/// 手写夹取：禁用 num.clamp，_NaN 一路透传会污染整行。
double _clamp(double value, double low, double high) {
  if (value < low) {
    return low;
  }
  if (value > high) {
    return high;
  }
  return value;
}

/// 四舍五入到 1/64。
double _snap(double value) => (value * _kGrid).round() / _kGrid;

/// 向下取整到 1/64（等比压缩专用，保证不超分）。
double _floorSnap(double value) => (value * _kGrid).floor() / _kGrid;

/// 非负有限值，其余按 0。
double _nonNegative(double value) => value.isFinite && value > 0 ? value : 0.0;

double _sum(List<double> values) {
  var total = 0.0;
  for (final value in values) {
    total += value;
  }
  return total;
}

/// 自动适应时给内容宽补的装饰量：单元格左右内边距 + 排序/筛选图标预留。
class AutoFitInsets {
  const AutoFitInsets({
    this.paddingLeft = 0,
    this.paddingRight = 0,
    this.extra = 0,
  });

  static const AutoFitInsets none = AutoFitInsets();

  final double paddingLeft;
  final double paddingRight;
  final double extra;

  double get total =>
      _nonNegative(paddingLeft) + _nonNegative(paddingRight) + _nonNegative(extra);

  AutoFitInsets normalized() => AutoFitInsets(
        paddingLeft: _nonNegative(paddingLeft),
        paddingRight: _nonNegative(paddingRight),
        extra: _nonNegative(extra),
      );
}

/// 不可变列配置。构造即净化，实例上不存在非法值。
class ColumnSpec {
  const ColumnSpec._({
    required this.baseWidth,
    required this.minWidth,
    required this.maxWidth,
    required this.flex,
    required this.contentWidth,
    required this.sanitized,
  });

  /// 允许传脏值：NaN / 负 min / max < min / 负 flex 都会在这里被修好。
  factory ColumnSpec({
    required double baseWidth,
    double minWidth = 0,
    double maxWidth = _kSoftCeiling,
    double flex = 1,
    double? contentWidth,
  }) {
    var dirty = false;

    double min;
    if (!minWidth.isFinite || minWidth < 0) {
      min = 0;
      dirty = true;
    } else {
      min = minWidth == 0 ? 0.0 : minWidth;
    }

    // +Inf 视为软无界（仍是有限值）；NaN / -Inf 退化成 min。
    double max;
    if (!maxWidth.isFinite) {
      max = maxWidth > 0 ? _kSoftCeiling : min;
      dirty = true;
    } else {
      max = maxWidth;
    }
    if (max < min) {
      max = min;
      dirty = true;
    }

    double base;
    if (!baseWidth.isFinite) {
      base = min;
      dirty = true;
    } else {
      base = _clamp(baseWidth, min, max);
      if (base != baseWidth) {
        dirty = true;
      }
    }

    double weight;
    if (!flex.isFinite || flex < 0) {
      weight = 0;
      dirty = true;
    } else {
      weight = flex == 0 ? 0.0 : flex;
    }

    double? content = contentWidth;
    if (content != null && !content.isFinite) {
      content = null;
      dirty = true;
    }

    return ColumnSpec._(
      baseWidth: base,
      minWidth: min,
      maxWidth: max,
      flex: weight,
      contentWidth: content,
      sanitized: dirty,
    );
  }

  final double baseWidth;
  final double minWidth;
  final double maxWidth;

  /// 0 表示不参与伸缩（固定列），恒等于 [baseWidth]。
  final double flex;

  /// 双击自适应所需的实测内容宽；null 表示未知。
  final double? contentWidth;

  /// 构造期是否发生过净化。
  final bool sanitized;

  bool get isFlexible => flex > 0;

  @override
  String toString() => 'ColumnSpec(base: $baseWidth, min: $minWidth, '
      'max: $maxWidth, flex: $flex, content: $contentWidth)';
}

/// 求解结果。字段只增不改 widths 语义。
class WidthResult {
  WidthResult({
    required List<double> widths,
    this.overflow = false,
    this.underflow = false,
    this.sanitizedCount = 0,
    this.invalidBoundary = false,
    this.noContent = false,
    this.snapped = false,
    this.badInput = false,
  }) : widths = List<double>.unmodifiable(widths);

  final List<double> widths;

  /// 总宽超过 Σmax，允许列宽总和小于总宽（横向滚动）。
  final bool overflow;

  /// 总宽不足 Σmin，已按比例压缩到恰好等于总宽。
  final bool underflow;

  final int sanitizedCount;
  final bool invalidBoundary;
  final bool noContent;

  /// 1/64 对齐后做过 > 1/32 的补差。
  final bool snapped;

  /// totalWidth 非法（NaN / Inf / 负数）。
  final bool badInput;

  bool get isClean =>
      !overflow &&
      !underflow &&
      !invalidBoundary &&
      !noContent &&
      !snapped &&
      !badInput &&
      sanitizedCount == 0;

  @override
  String toString() => 'WidthResult(widths: $widths, overflow: $overflow, '
      'underflow: $underflow, sanitized: $sanitizedCount, '
      'invalidBoundary: $invalidBoundary, noContent: $noContent, '
      'snapped: $snapped, badInput: $badInput)';
}

/// 求解过程中的可变草稿，仅在内部流转，出口一律转成不可变的 [WidthResult]。
class _Layout {
  _Layout({
    required this.widths,
    required this.specs,
    this.sanitizedCount = 0,
    this.overflow = false,
    this.underflow = false,
  });

  final List<double> widths;
  final List<ColumnSpec> specs;
  final int sanitizedCount;
  bool overflow;
  bool underflow;
  bool snapped = false;
}

/// 无状态求解器：同一实例、同一入参，任意次调用结果逐位一致。
class ColumnWidthSolver {
  ColumnWidthSolver(List<ColumnSpec> specs, {this.insets = AutoFitInsets.none})
      : specs = List<ColumnSpec>.unmodifiable(specs);

  final List<ColumnSpec> specs;
  final AutoFitInsets insets;

  int get length => specs.length;

  int get sanitizedCount {
    var count = 0;
    for (final spec in specs) {
      if (spec.sanitized) {
        count++;
      }
    }
    return count;
  }

  /// 每列的「地板」：固定列的地板是 base（它不伸缩），弹性列是 min。
  List<double> get _floors =>
      <double>[for (final spec in specs) spec.isFlexible ? spec.minWidth : spec.baseWidth];

  List<double> get _weights => <double>[for (final spec in specs) spec.flex];

  List<double> get _baseCaps => <double>[for (final spec in specs) spec.baseWidth];

  List<double> get _maxCaps => <double>[for (final spec in specs) spec.maxWidth];

  static bool _validTotal(double value) => value.isFinite && value >= 0;

  /// 三段式求解：min 段 → min..base 段 → base..max 段，每段都用剩余池逐轮摊。
  WidthResult resolve(double totalWidth) {
    final count = specs.length;
    final dirty = sanitizedCount;

    if (count == 0) {
      return WidthResult(
        widths: const <double>[],
        sanitizedCount: dirty,
        badInput: !_validTotal(totalWidth),
      );
    }

    if (!_validTotal(totalWidth)) {
      return WidthResult(widths: _floors, sanitizedCount: dirty, badInput: true);
    }

    if (count == 1) {
      final spec = specs.first;
      final layout = _Layout(
        widths: <double>[_clamp(totalWidth, spec.minWidth, spec.maxWidth)],
        specs: specs,
        sanitizedCount: dirty,
      );
      layout.overflow = totalWidth > spec.maxWidth + _kEps;
      layout.underflow = totalWidth < spec.minWidth - _kEps;
      return _finish(layout, totalWidth: totalWidth, exact: !layout.overflow);
    }

    final floors = _floors;
    final sumFloors = _sum(floors);
    final widths = List<double>.of(floors);
    final layout = _Layout(widths: widths, specs: specs, sanitizedCount: dirty);

    if (totalWidth < sumFloors - _kEps) {
      _compressProportionally(widths, floors, totalWidth);
      layout.underflow = true;
      return _finish(layout, totalWidth: totalWidth, exact: true);
    }

    var pool = totalWidth - sumFloors;
    if (pool > 0) {
      pool -= _waterfill(widths, _baseCaps, _weights, pool);
    }
    if (pool > 0) {
      pool -= _waterfill(widths, _maxCaps, _weights, pool);
    }

    layout.overflow = totalWidth > _sum(_maxCaps) + _kEps;
    layout.underflow = false;
    if (!layout.overflow) {
      _absorbResidual(widths, totalWidth);
    }
    return _finish(layout, totalWidth: totalWidth, exact: !layout.overflow);
  }

  /// 拖动第 [index] 与 [index] + 1 列的边界。[dx] 正负走同一条路径。
  WidthResult dragBoundary(int index, double dx, double totalWidth) {
    final base = resolve(totalWidth);
    return _dragFrom(base, index, dx, totalWidth);
  }

  /// 双击按内容宽自适应：先算目标宽，再用拖动路径把差额摊给邻居。
  WidthResult autoFit(int index, double totalWidth, {AutoFitInsets? insets}) {
    final config = (insets ?? this.insets).normalized();
    final base = resolve(totalWidth);
    if (index < 0 || index >= specs.length || specs.length < 2) {
      return _withFlags(base, invalidBoundary: true);
    }
    final spec = specs[index];
    final content = spec.contentWidth;
    if (content == null) {
      return _withFlags(base, noContent: true);
    }
    if (base.badInput) {
      return base;
    }
    final target = _clamp(content + config.total, spec.minWidth, spec.maxWidth);
    final delta = target - base.widths[index];
    if (!delta.isFinite) {
      return _withFlags(base, badInput: true);
    }
    if (delta == 0) {
      return base;
    }
    return _dragFrom(base, index, delta, totalWidth);
  }

  WidthResult _dragFrom(WidthResult base, int index, double dx, double totalWidth) {
    final count = specs.length;
    if (count < 2 || index < 0 || index >= count - 1) {
      return _withFlags(base, invalidBoundary: true);
    }
    if (!dx.isFinite) {
      return _withFlags(base, invalidBoundary: true, badInput: true);
    }
    if (dx == 0) {
      return base;
    }
    if (base.badInput) {
      return base;
    }
    // 被拖列是固定列：它既不长也不让，整次拖动是空操作。
    if (!specs[index].isFlexible) {
      return base;
    }

    final grow = dx > 0;
    final receiver = grow ? index : index + 1;
    final receiverSpec = specs[receiver];
    final widths = List<double>.of(base.widths);
    final layout = _Layout(
      widths: widths,
      specs: specs,
      sanitizedCount: base.sanitizedCount,
      overflow: base.overflow,
      underflow: base.underflow,
    );

    final need = grow ? dx : -dx;
    final room = receiverSpec.maxWidth - widths[receiver];
    final received = _clamp(need, 0, room > 0 ? room : 0);
    if (received > 0) {
      widths[receiver] += received;
      var remaining = received;
      var donor = grow ? index + 1 : index;
      final step = grow ? 1 : -1;
      while (remaining > _kEps && donor >= 0 && donor < count) {
        final donorSpec = specs[donor];
        if (donorSpec.isFlexible) {
          final giveRoom = widths[donor] - donorSpec.minWidth;
          if (giveRoom > _kEps) {
            final give = math.min(giveRoom, remaining);
            widths[donor] -= give;
            remaining -= give;
          }
        }
        donor += step;
      }
      if (remaining > _kEps) {
        // 全让到底也不够：总宽被撑大，被拖列不再跟着涨。
        layout.overflow = true;
      }
    }

    return _finish(layout, totalWidth: totalWidth, exact: !layout.overflow);
  }

  /// 剩余池按权重逐轮摊，被 cap 截断的份额退回池子给下一轮。
  double _waterfill(
    List<double> widths,
    List<double> caps,
    List<double> weights,
    double pool,
  ) {
    if (pool <= 0) {
      return 0;
    }
    var remaining = pool;
    var rounds = 0;
    while (remaining > _kEps && rounds < _kMaxRounds) {
      rounds++;
      var totalWeight = 0.0;
      var eligible = 0;
      for (var i = 0; i < widths.length; i++) {
        if (weights[i] > 0 && caps[i] - widths[i] > _kEps) {
          totalWeight += weights[i];
          eligible++;
        }
      }
      if (eligible == 0) {
        break;
      }
      final divisor = totalWeight.isFinite && totalWeight > 0 ? totalWeight : 0.0;
      final takes = List<double>.filled(widths.length, 0);
      var sumTake = 0.0;
      var capped = false;
      for (var i = 0; i < widths.length; i++) {
        if (weights[i] <= 0) {
          continue;
        }
        final room = caps[i] - widths[i];
        if (room <= _kEps) {
          continue;
        }
        final share = divisor > 0 ? remaining * (weights[i] / divisor) : remaining / eligible;
        if (share >= room - _kEps) {
          takes[i] = room;
          capped = true;
        } else {
          takes[i] = share;
        }
        sumTake += takes[i];
      }
      if (sumTake <= 0) {
        break;
      }
      for (var i = 0; i < widths.length; i++) {
        if (takes[i] > 0) {
          widths[i] += takes[i];
        }
      }
      remaining -= sumTake;
      if (!capped) {
        remaining = 0;
        break;
      }
    }
    return pool - remaining;
  }

  /// 总宽不足地板：按地板等比压缩，向下取整到 1/64，差额补给剩余空间最大的一列。
  void _compressProportionally(List<double> widths, List<double> floors, double total) {
    final sumFloors = _sum(floors);
    if (sumFloors <= 0) {
      for (var i = 0; i < widths.length; i++) {
        widths[i] = 0;
      }
      return;
    }
    var accumulated = 0.0;
    for (var i = 0; i < widths.length; i++) {
      final value = _floorSnap(floors[i] * total / sumFloors);
      widths[i] = value;
      accumulated += value;
    }
    final deficit = total - accumulated;
    if (deficit <= 0) {
      return;
    }
    var best = 0;
    var bestRoom = -1.0;
    for (var i = 0; i < widths.length; i++) {
      final room = floors[i] - widths[i];
      if (room > bestRoom + _kEps) {
        bestRoom = room;
        best = i;
      }
    }
    widths[best] += deficit;
  }

  /// 浮点残差归位，保证 Σ 与 total 只差 1e-9 以内。
  void _absorbResidual(List<double> widths, double total) {
    final delta = total - _sum(widths);
    if (delta == 0) {
      return;
    }
    final target = _residualTarget(widths, delta);
    widths[target] += delta;
  }

  /// 优先挑「加完还不越界」的最后一列弹性列。
  int _residualTarget(List<double> widths, double delta) {
    var fallback = specs.length - 1;
    var hasFlexible = false;
    for (var i = specs.length - 1; i >= 0; i--) {
      final spec = specs[i];
      if (!spec.isFlexible) {
        continue;
      }
      fallback = i;
      hasFlexible = true;
      final next = widths[i] + delta;
      if (next >= spec.minWidth - _kEps && next <= spec.maxWidth + _kEps) {
        return i;
      }
    }
    return hasFlexible ? fallback : specs.length - 1;
  }

  /// 出口统一处理：对齐到 1/64，再补一次总宽差额。
  WidthResult _finish(
    _Layout layout, {
    required double totalWidth,
    required bool exact,
  }) {
    final widths = layout.widths;
    for (var i = 0; i < widths.length; i++) {
      final value = widths[i];
      widths[i] = value.isFinite && value > 0 ? _snap(value) : 0.0;
    }
    if (exact && widths.isNotEmpty) {
      final current = _sum(widths);
      final target = _residualTarget(widths, totalWidth - current);
      final spec = layout.specs[target];
      final want = totalWidth - (current - widths[target]);
      // 只在补差后仍落在 [min, max] 内才动手，避免把单列 underflow 的 min 拉低。
      if (want.isFinite &&
          want >= 0 &&
          want >= spec.minWidth - _kEps &&
          want <= spec.maxWidth + _kEps) {
        if ((want - widths[target]).abs() > _kSnapTolerance) {
          layout.snapped = true;
        }
        widths[target] = want;
      }
    }
    return WidthResult(
      widths: widths,
      overflow: layout.overflow,
      underflow: layout.underflow,
      sanitizedCount: layout.sanitizedCount,
      snapped: layout.snapped,
    );
  }

  WidthResult _withFlags(
    WidthResult base, {
    bool overflow = false,
    bool underflow = false,
    bool invalidBoundary = false,
    bool noContent = false,
    bool snapped = false,
    bool badInput = false,
  }) {
    return WidthResult(
      widths: base.widths,
      overflow: base.overflow || overflow,
      underflow: base.underflow || underflow,
      sanitizedCount: base.sanitizedCount,
      invalidBoundary: base.invalidBoundary || invalidBoundary,
      noContent: base.noContent || noContent,
      snapped: base.snapped || snapped,
      badInput: base.badInput || badInput,
    );
  }
}
