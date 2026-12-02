// file: lib/core/keynav/traversal_planner.dart
import 'focus_box.dart';

enum FocusDirection { up, down, left, right }

/// 方向导航的打分权重（可注入，默认值见注释）。
class NavWeights {
  const NavWeights({
    this.crossAxisWeight = 0.5, // 次轴偏移的惩罚系数
    this.overlapBonus = 0.8, // 主轴正对（有重叠）时的折扣
    this.centerFallbackWeight = 0.25, // 无重叠时改看中心线偏移的系数
  });

  final double crossAxisWeight;
  final double overlapBonus;
  final double centerFallbackWeight;
}

/// 自己实现的中位数：空表返回 0，偶数个取中间两者平均，单位与输入一致。
double _median(List<double> values) {
  if (values.isEmpty) return 0.0;
  final List<double> sorted = List<double>.of(values);
  sorted.sort((double a, double b) => a.compareTo(b));
  final int mid = sorted.length ~/ 2;
  if (sorted.length.isOdd) return sorted[mid];
  return (sorted[mid - 1] + sorted[mid]) / 2.0;
}

double _finiteOr(double value, double fallback) =>
    value.isFinite ? value : fallback;

class _Candidate {
  const _Candidate({
    required this.id,
    required this.score,
    required this.primary,
    required this.cross,
    required this.readingIndex,
    required this.inputIndex,
  });

  final String id;
  final double score;
  final double primary;
  final double cross;
  final int readingIndex;
  final int inputIndex;
}

/// 得分相同时的确定性顺序：得分 → 主轴距离 → 次轴偏移 → 阅读序 → 输入下标。
int _compareCandidates(_Candidate a, _Candidate b) {
  int cmp = a.score.compareTo(b.score);
  if (cmp != 0) return cmp;
  cmp = a.primary.compareTo(b.primary);
  if (cmp != 0) return cmp;
  cmp = a.cross.compareTo(b.cross);
  if (cmp != 0) return cmp;
  cmp = a.readingIndex.compareTo(b.readingIndex);
  if (cmp != 0) return cmp;
  return a.inputIndex.compareTo(b.inputIndex);
}

class TraversalPlanner {
  /// 构造时就把输入整理干净：剔除不 sane / 不可聚焦 / 重复 id 的项。
  /// [bandToleranceRatio] 决定"算不算同一行"，见阅读序规则。
  TraversalPlanner(
    Iterable<FocusBox> boxes, {
    this.bandToleranceRatio = 0.6,
    this.weights = const NavWeights(),
  })  : _boxes = sanitize(boxes) {
    _byId = <String, FocusBox>{};
    for (final FocusBox box in _boxes) {
      _byId[box.id] = box;
    }
    _readingIndex = <String, int>{};
    _readingOrder = _buildReadingOrder();
    for (int i = 0; i < _readingOrder.length; i++) {
      _readingIndex[_readingOrder[i]] = i;
    }
  }

  final double bandToleranceRatio;
  final NavWeights weights;

  final List<FocusBox> _boxes;
  double _centerYGapMedian = 0.0;
  late final Map<String, FocusBox> _byId;
  late final List<String> _readingOrder;
  late final Map<String, int> _readingIndex;

  /// 按 top 升序排列后相邻中心点 centerY 差的中位数（规则中的 m，px）。
  /// 行带容差按规范使用 medianHeight，此值仅作诊断暴露，不参与容差。
  double get centerYGapMedian => _centerYGapMedian;

  /// 一维阅读序（Tab / 遥控器左右键的基础）。
  List<String> get readingOrder => List<String>.unmodifiable(_readingOrder);

  /// 输入整理结果（按原顺序）。
  List<FocusBox> get boxes => List<FocusBox>.unmodifiable(_boxes);

  FocusBox? byId(String id) => _byId[id];

  /// Tab / Shift+Tab：找不到当前项时分别落到首项/末项，到头不绕环。
  String? next(String currentId) {
    if (_readingOrder.isEmpty) return null;
    final int? idx = _readingIndex[currentId];
    if (idx == null) return _readingOrder.first;
    if (idx + 1 >= _readingOrder.length) return null;
    return _readingOrder[idx + 1];
  }

  String? previous(String currentId) {
    if (_readingOrder.isEmpty) return null;
    final int? idx = _readingIndex[currentId];
    if (idx == null) return _readingOrder.last;
    if (idx == 0) return null;
    return _readingOrder[idx - 1];
  }

  /// 方向键导航：候选必须严格位于指定方向，相等即排除。
  String? moveDirectional(
    String currentId,
    FocusDirection direction, {
    bool wrap = false,
  }) {
    final FocusBox? current = byId(currentId);
    if (current == null) return null;

    final List<_Candidate> candidates = <_Candidate>[];
    for (int i = 0; i < _boxes.length; i++) {
      final FocusBox box = _boxes[i];
      if (box.id == current.id) continue;
      if (!_isStrictlyInDirection(current, box, direction)) continue;
      candidates.add(_score(current, box, direction, i));
    }

    if (candidates.isEmpty) {
      if (!wrap) return null;
      return _wrapPick(current, direction);
    }
    candidates.sort(_compareCandidates);
    return candidates.first.id;
  }

  /// 某个方向是否还有别的可聚焦项（UI 用来决定要不要显示提示箭头）。
  bool hasNeighbor(String id, FocusDirection direction) {
    final FocusBox? current = byId(id);
    if (current == null) return false;
    for (final FocusBox box in _boxes) {
      if (box.id == id) continue;
      if (_isStrictlyInDirection(current, box, direction)) return true;
    }
    return false;
  }

  /// 静态工具：只做清洗，供外部复用。
  static List<FocusBox> sanitize(Iterable<FocusBox> input) {
    final List<FocusBox> result = <FocusBox>[];
    final Set<String> seen = <String>{};
    for (final FocusBox box in input) {
      if (!box.isSane) continue;
      if (!box.focusable) continue;
      if (!seen.add(box.id)) continue;
      result.add(box);
    }
    return result;
  }

  bool _isStrictlyInDirection(
    FocusBox current,
    FocusBox box,
    FocusDirection direction,
  ) {
    switch (direction) {
      case FocusDirection.right:
        return box.centerX.compareTo(current.centerX) > 0;
      case FocusDirection.left:
        return box.centerX.compareTo(current.centerX) < 0;
      case FocusDirection.down:
        return box.centerY.compareTo(current.centerY) > 0;
      case FocusDirection.up:
        return box.centerY.compareTo(current.centerY) < 0;
    }
  }

  _Candidate _score(
    FocusBox current,
    FocusBox box,
    FocusDirection direction,
    int inputIndex,
  ) {
    final bool horizontal = direction == FocusDirection.left ||
        direction == FocusDirection.right;
    final double dx = (box.centerX - current.centerX).abs();
    final double dy = (box.centerY - current.centerY).abs();
    final double primary = horizontal ? dx : dy;
    final double cross = horizontal ? dy : dx;
    final bool overlap = horizontal
        ? current.overlapOnY(box).compareTo(0.0) > 0
        : current.overlapOnX(box).compareTo(0.0) > 0;

    final double crossWeight =
        _finiteOr(weights.crossAxisWeight, 0.5);
    final double bonus = _finiteOr(weights.overlapBonus, 0.8);
    final double fallback =
        _finiteOr(weights.centerFallbackWeight, 0.25);
    // 两种分支的量纲都是 px，不引入比例项。
    final double score = overlap
        ? primary * bonus + cross * crossWeight
        : primary +
            cross * crossWeight +
            cross * fallback;

    return _Candidate(
      id: box.id,
      score: score,
      primary: primary,
      cross: cross,
      readingIndex: _readingIndex[box.id] ?? inputIndex,
      inputIndex: inputIndex,
    );
  }

  String? _wrapPick(FocusBox current, FocusDirection direction) {
    final bool horizontal = direction == FocusDirection.left ||
        direction == FocusDirection.right;
    // 真正绕回：向右/向下无候选时落到主轴极小端，向左/向上落到极大端。
    final bool wantMax = direction == FocusDirection.left ||
        direction == FocusDirection.up;

    final List<int> extremes = <int>[];
    double? extreme;
    for (int i = 0; i < _boxes.length; i++) {
      final FocusBox box = _boxes[i];
      if (box.id == current.id) continue;
      final double value = horizontal ? box.centerX : box.centerY;
      if (extreme == null) {
        extreme = value;
        extremes.add(i);
        continue;
      }
      final int cmp = value.compareTo(extreme);
      if ((wantMax && cmp > 0) || (!wantMax && cmp < 0)) {
        extreme = value;
        extremes.clear();
        extremes.add(i);
      } else if (cmp == 0) {
        extremes.add(i);
      }
    }
    if (extremes.isEmpty) return null;

    final List<_Candidate> candidates = <_Candidate>[];
    for (final int i in extremes) {
      candidates.add(_score(current, _boxes[i], direction, i));
    }
    candidates.sort(_compareCandidates);
    return candidates.first.id;
  }

  List<String> _buildReadingOrder() {
    final List<FocusBox> geometric = _geometricOrder();
    final Map<String, int> geometricRank = <String, int>{};
    for (int i = 0; i < geometric.length; i++) {
      geometricRank[geometric[i].id] = i;
    }

    final List<int> explicitIndices = <int>[];
    for (int i = 0; i < _boxes.length; i++) {
      if (_boxes[i].order != null) explicitIndices.add(i);
    }
    explicitIndices.sort((int a, int b) {
      final int cmp = _boxes[a].order!.compareTo(_boxes[b].order!);
      if (cmp != 0) return cmp;
      final int geo = geometricRank[_boxes[a].id]!
          .compareTo(geometricRank[_boxes[b].id]!);
      if (geo != 0) return geo;
      return a.compareTo(b);
    });

    final List<String> order = <String>[];
    for (final int i in explicitIndices) {
      order.add(_boxes[i].id);
    }
    for (final FocusBox box in geometric) {
      if (box.order == null) order.add(box.id);
    }
    return order;
  }

  List<FocusBox> _geometricOrder() {
    final int n = _boxes.length;
    if (n < 2) return List<FocusBox>.of(_boxes);

    final List<int> byTop = List<int>.generate(n, (int i) => i);
    byTop.sort((int a, int b) {
      final int cmp = _boxes[a].top.compareTo(_boxes[b].top);
      if (cmp != 0) return cmp;
      return a.compareTo(b);
    });

    final List<double> heights = <double>[];
    for (final FocusBox box in _boxes) {
      heights.add(box.height);
    }
    final double medianHeight = _median(heights);

    final List<double> gaps = <double>[];
    for (int i = 1; i < byTop.length; i++) {
      gaps.add(
        (_boxes[byTop[i]].centerY - _boxes[byTop[i - 1]].centerY).abs(),
      );
    }
    // 规则里要求算出这个中位数 m；它只做诊断，容差按 medianHeight 计算。
    _centerYGapMedian = _median(gaps);

    if (medianHeight.compareTo(0.0) <= 0) {
      return _indicesToBoxes(_sortBand(byTop));
    }

    final double ratio = bandToleranceRatio.isFinite &&
            bandToleranceRatio.compareTo(0.0) >= 0
        ? bandToleranceRatio
        : 0.0;
    final double tolerance = ratio * medianHeight;

    final List<List<int>> bands = <List<int>>[];
    List<int>? currentBand;
    double baseline = 0.0;
    for (final int idx in byTop) {
      final double cy = _boxes[idx].centerY;
      if (currentBand == null) {
        currentBand = <int>[idx];
        baseline = cy;
        bands.add(currentBand);
      } else if ((cy - baseline).abs().compareTo(tolerance) < 0) {
        // 严格小于才同带；等于容差立即开新带。
        currentBand.add(idx);
      } else {
        currentBand = <int>[idx];
        baseline = cy;
        bands.add(currentBand);
      }
    }

    bands.sort((List<int> a, List<int> b) {
      final int cmp = _boxes[a.first].centerY.compareTo(_boxes[b.first].centerY);
      if (cmp != 0) return cmp;
      return a.first.compareTo(b.first);
    });

    final List<int> flat = <int>[];
    for (final List<int> band in bands) {
      flat.addAll(_sortBand(band));
    }
    return _indicesToBoxes(flat);
  }

  List<int> _sortBand(List<int> indices) {
    final List<int> sorted = List<int>.of(indices);
    sorted.sort((int a, int b) {
      final FocusBox x = _boxes[a];
      final FocusBox y = _boxes[b];
      int cmp = x.left.compareTo(y.left);
      if (cmp != 0) return cmp;
      cmp = x.top.compareTo(y.top);
      if (cmp != 0) return cmp;
      return a.compareTo(b);
    });
    return sorted;
  }

  List<FocusBox> _indicesToBoxes(List<int> indices) {
    final List<FocusBox> result = <FocusBox>[];
    for (final int i in indices) {
      result.add(_boxes[i]);
    }
    return result;
  }
}
