// file: lib/core/contacts/index_bar.dart
import 'dart:math' as math;

/// 纵向越界方向。上方/下方越界都保留选择，不等同于取消。
enum OutOfBar { none, above, below }

/// [TargetResolution] 的结果类型：解析到某个组，或全部组高度为零。
enum TargetReason { resolved, allEmpty }

/// 一个分组的布局描述。不可变。
class GroupSpan {
  final String key;
  final double headerHeight;
  final double contentHeight;
  final bool measured;

  const GroupSpan({
    required this.key,
    required this.headerHeight,
    required this.contentHeight,
    this.measured = true,
  });

  /// 未测量组：内容高度由平均行高 × 估计行数给出。
  factory GroupSpan.unmeasured(
    String key,
    double headerHeight,
    double estimateRowHeight,
    int estimatedRows,
  ) {
    return GroupSpan(
      key: key,
      headerHeight: headerHeight,
      contentHeight: estimateRowHeight * estimatedRows.toDouble(),
      measured: false,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is GroupSpan &&
            other.key == key &&
            other.headerHeight == headerHeight &&
            other.contentHeight == contentHeight &&
            other.measured == measured);
  }

  @override
  int get hashCode => Object.hash(key, headerHeight, contentHeight, measured);
}

/// 索引条映射表中的一格；零高度组也必须占一格。
class IndexEntry {
  final int index;
  final String key;
  final bool zeroHeight;

  const IndexEntry({
    required this.index,
    required this.key,
    required this.zeroHeight,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is IndexEntry &&
            other.index == index &&
            other.key == key &&
            other.zeroHeight == zeroHeight);
  }

  @override
  int get hashCode => Object.hash(index, key, zeroHeight);
}

bool _sameNotes(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class OffsetResult {
  final double offset;
  final List<String> notes;

  OffsetResult(this.offset, List<String> notes)
      : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is OffsetResult &&
            other.offset == offset &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(offset, Object.hashAll(notes));
}

class HitResult {
  final int? index;
  final OutOfBar outOfBar;
  final bool cancelled;
  final List<String> notes;

  HitResult({
    required this.index,
    required this.outOfBar,
    required this.cancelled,
    required List<String> notes,
  }) : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is HitResult &&
            other.index == index &&
            other.outOfBar == outOfBar &&
            other.cancelled == cancelled &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(index, outOfBar, cancelled, Object.hashAll(notes));
}

class TargetResolution {
  final int? resolvedIndex;
  final int skippedZeroHeight;
  final double target;
  final TargetReason reason;
  final List<String> notes;

  TargetResolution({
    required this.resolvedIndex,
    required this.skippedZeroHeight,
    required this.target,
    required this.reason,
    required List<String> notes,
  }) : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is TargetResolution &&
            other.resolvedIndex == resolvedIndex &&
            other.skippedZeroHeight == skippedZeroHeight &&
            other.target == target &&
            other.reason == reason &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(
        resolvedIndex,
        skippedZeroHeight,
        target,
        reason,
        Object.hashAll(notes),
      );
}

/// 一次跳转的完整决策：理论目标、可达目标、以及校正所需的上下文。
class JumpPlan {
  final int? resolvedIndex;
  final int skippedZeroHeight;
  final TargetReason reason;
  final double theoretical;
  final double reachable;
  final List<String> notes;

  JumpPlan({
    required this.resolvedIndex,
    required this.skippedZeroHeight,
    required this.reason,
    required this.theoretical,
    required this.reachable,
    required List<String> notes,
  }) : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is JumpPlan &&
            other.resolvedIndex == resolvedIndex &&
            other.skippedZeroHeight == skippedZeroHeight &&
            other.reason == reason &&
            other.theoretical == theoretical &&
            other.reachable == reachable &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(
        resolvedIndex,
        skippedZeroHeight,
        reason,
        theoretical,
        reachable,
        Object.hashAll(notes),
      );
}

/// 校正状态：轮次与累计校正绝对值，纯值对象。
class CorrectionState {
  final int round;
  final double totalCorrectionPx;

  const CorrectionState({
    this.round = 0,
    this.totalCorrectionPx = 0.0,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is CorrectionState &&
            other.round == round &&
            other.totalCorrectionPx == totalCorrectionPx);
  }

  @override
  int get hashCode => Object.hash(round, totalCorrectionPx);
}

class CorrectionResult {
  final double delta;
  final int round;
  final bool done;
  final bool exhausted;
  final CorrectionState next;
  final List<String> notes;

  CorrectionResult({
    required this.delta,
    required this.round,
    required this.done,
    required this.exhausted,
    required this.next,
    required List<String> notes,
  }) : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is CorrectionResult &&
            other.delta == delta &&
            other.round == round &&
            other.done == done &&
            other.exhausted == exhausted &&
            other.next == next &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(
        delta,
        round,
        done,
        exhausted,
        next,
        Object.hashAll(notes),
      );
}

class ReverseResult {
  final int? visibleIndex;
  final List<String> notes;

  ReverseResult({required this.visibleIndex, required List<String> notes})
      : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is ReverseResult &&
            other.visibleIndex == visibleIndex &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(visibleIndex, Object.hashAll(notes));
}

class DragUpdateResult {
  final int? index;
  final OutOfBar outOfBar;
  final bool cancelled;
  final List<String> notes;

  DragUpdateResult({
    required this.index,
    required this.outOfBar,
    required this.cancelled,
    required List<String> notes,
  }) : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is DragUpdateResult &&
            other.index == index &&
            other.outOfBar == outOfBar &&
            other.cancelled == cancelled &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(index, outOfBar, cancelled, Object.hashAll(notes));
}

/// 拖动结束结果：只有最终 index 与诊断 notes，没有速度、没有 fling。
class DragEndResult {
  final int? index;
  final List<String> notes;

  DragEndResult({required this.index, required List<String> notes})
      : notes = List<String>.unmodifiable(notes);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is DragEndResult &&
            other.index == index &&
            _sameNotes(other.notes, notes));
  }

  @override
  int get hashCode => Object.hash(index, Object.hashAll(notes));
}

/// 纯逻辑求解器：输入布局 + 条几何，输出跳转决策。不依赖 Flutter。
class IndexBarSolver {
  final List<GroupSpan> groups;
  final List<IndexEntry> entries;
  final double barTop;
  final double barHeight;
  final double barCenterX;
  final double horizontalSlop;
  final double minOffset;
  final double maxOffset;
  final double eps;
  final int maxRounds;
  final double viewportHeight;
  final bool hasStickyHeader;

  /// 配置阶段的降级说明（NaN、负高度、空分组、maxOffset < minOffset 等）。
  final List<String> setupNotes;
  final double contentHeight;
  final double effectiveMaxOffset;

  final List<double> _starts;

  IndexBarSolver._({
    required this.groups,
    required this.entries,
    required this.barTop,
    required this.barHeight,
    required this.barCenterX,
    required this.horizontalSlop,
    required this.minOffset,
    required this.maxOffset,
    required this.eps,
    required this.maxRounds,
    required this.viewportHeight,
    required this.hasStickyHeader,
    required this.setupNotes,
    required this.contentHeight,
    required this.effectiveMaxOffset,
    required List<double> starts,
  }) : _starts = List<double>.unmodifiable(starts);

  factory IndexBarSolver({
    required List<GroupSpan> groups,
    double barTop = 0.0,
    double barHeight = 400.0,
    double barCenterX = 0.0,
    double horizontalSlop = 48.0,
    double minOffset = 0.0,
    double maxOffset = 0.0,
    double eps = 1.0,
    int maxRounds = 2,
    double viewportHeight = 600.0,
    bool hasStickyHeader = false,
  }) {
    final notes = <String>[];

    final safeTop = barTop.isNaN ? 0.0 : barTop;
    if (barTop.isNaN) notes.add('barTop is NaN, treated as 0');
    final safeBarHeight =
        (barHeight.isNaN || barHeight <= 0.0) ? 0.0 : barHeight;
    if (barHeight.isNaN || barHeight <= 0.0) {
      notes.add('barHeight $barHeight invalid, treated as $safeBarHeight');
    }
    final safeCenterX = barCenterX.isNaN ? 0.0 : barCenterX;
    if (barCenterX.isNaN) notes.add('barCenterX is NaN, treated as 0');
    final safeSlop =
        (horizontalSlop.isNaN || horizontalSlop < 0.0) ? 0.0 : horizontalSlop;
    if (safeSlop != horizontalSlop) {
      notes.add('horizontalSlop $horizontalSlop invalid, treated as $safeSlop');
    }
    final safeMin = minOffset.isNaN ? 0.0 : minOffset;
    if (minOffset.isNaN) notes.add('minOffset is NaN, treated as 0');
    final rawMax = maxOffset.isNaN ? safeMin : maxOffset;
    if (maxOffset.isNaN) notes.add('maxOffset is NaN, treated as minOffset');
    final safeMax = rawMax < safeMin ? safeMin : rawMax;
    if (rawMax < safeMin) {
      notes.add('maxOffset < minOffset, effective maxOffset clamped to minOffset');
    }
    final safeEps = (eps.isNaN || eps < 0.0) ? 1.0 : eps;
    if (safeEps != eps) notes.add('eps $eps invalid, treated as $safeEps');
    final safeRounds = maxRounds < 0 ? 0 : maxRounds;
    if (safeRounds != maxRounds) {
      notes.add('maxRounds $maxRounds invalid, treated as $safeRounds');
    }
    final safeViewport =
        (viewportHeight.isNaN || viewportHeight < 0.0) ? 0.0 : viewportHeight;
    if (safeViewport != viewportHeight) {
      notes.add('viewportHeight $viewportHeight invalid, treated as $safeViewport');
    }

    final safeGroups = <GroupSpan>[];
    for (var i = 0; i < groups.length; i++) {
      final g = groups[i];
      var h = g.headerHeight;
      var c = g.contentHeight;
      if (h.isNaN || h < 0.0) {
        notes.add('groups[$i].headerHeight $h invalid, treated as 0');
        h = 0.0;
      }
      if (c.isNaN || c < 0.0) {
        notes.add('groups[$i].contentHeight $c invalid, treated as 0');
        c = 0.0;
      }
      safeGroups.add(GroupSpan(
        key: g.key,
        headerHeight: h,
        contentHeight: c,
        measured: g.measured,
      ));
    }
    if (safeGroups.isEmpty) notes.add('groups is empty; all lookups degrade');

    final starts = <double>[];
    var running = 0.0;
    for (final g in safeGroups) {
      starts.add(running);
      running += g.headerHeight + g.contentHeight;
    }

    final entries = <IndexEntry>[];
    for (var i = 0; i < safeGroups.length; i++) {
      entries.add(IndexEntry(
        index: i,
        key: safeGroups[i].key,
        zeroHeight: !(safeGroups[i].contentHeight > 0.0),
      ));
    }

    return IndexBarSolver._(
      groups: List<GroupSpan>.unmodifiable(safeGroups),
      entries: List<IndexEntry>.unmodifiable(entries),
      barTop: safeTop,
      barHeight: safeBarHeight,
      barCenterX: safeCenterX,
      horizontalSlop: safeSlop,
      minOffset: safeMin,
      maxOffset: safeMax,
      eps: safeEps,
      maxRounds: safeRounds,
      viewportHeight: safeViewport,
      hasStickyHeader: hasStickyHeader,
      setupNotes: List<String>.unmodifiable(notes),
      contentHeight: running,
      effectiveMaxOffset: safeMax,
      starts: starts,
    );
  }

  double get maxTotalCorrectionPx => viewportHeight * 3.0;

  List<double> get starts => List<double>.unmodifiable(_starts);

  /// offsetOfGroup(i) = Σ_{j<i}(headerHeight_j + contentHeight_j)。越界夹到首/末。
  OffsetResult offsetOfGroup(int i) {
    final notes = <String>[];
    if (groups.isEmpty) {
      notes.add('offsetOfGroup: no groups, returning 0');
      return OffsetResult(0.0, notes);
    }
    var c = i;
    if (c < 0) {
      notes.add('offsetOfGroup: index $i clamped to 0');
      c = 0;
    }
    if (c >= groups.length) {
      notes.add('offsetOfGroup: index $i clamped to ${groups.length - 1}');
      c = groups.length - 1;
    }
    return OffsetResult(_starts[c], notes);
  }

  /// 坑一：只用分组数 n 等分，绝不用 26 等分。
  int? indexAtY(double y) {
    if (groups.isEmpty) return null;
    if (barHeight <= 0.0 || y.isNaN) return null;
    final raw = (y - barTop) / barHeight * groups.length.toDouble();
    final i = raw.floor();
    if (i < 0) return 0;
    if (i >= groups.length) return groups.length - 1;
    return i;
  }

  /// 坑四 + 坑五：纵向越界保留选择；横向离开超过 slop 才取消。
  HitResult hitAt(double y, double x) {
    final notes = <String>[];
    var out = OutOfBar.none;
    if (y.isNaN) {
      notes.add('hitAt: y is NaN, index is null');
    } else if (groups.isEmpty) {
      notes.add('hitAt: no groups, index is null');
    } else if (barHeight <= 0.0) {
      notes.add('hitAt: barHeight <= 0, index is null');
    } else if (y < barTop) {
      out = OutOfBar.above;
    } else if (y >= barTop + barHeight) {
      out = OutOfBar.below;
    }

    final cancelled = x.isNaN || (x - barCenterX).abs() > horizontalSlop;
    if (x.isNaN) notes.add('hitAt: x is NaN, cancelled');
    if (cancelled) {
      return HitResult(
        index: null,
        outOfBar: out,
        cancelled: true,
        notes: notes,
      );
    }
    return HitResult(
      index: indexAtY(y),
      outOfBar: out,
      cancelled: false,
      notes: notes,
    );
  }

  /// 坑五：零高度组保留在表里，但跳转沿索引向前找到第一个 contentHeight > 0 的组。
  TargetResolution resolveTarget(int i) {
    final notes = <String>[];
    if (groups.isEmpty) {
      notes.add('resolveTarget: no groups');
      return TargetResolution(
        resolvedIndex: null,
        skippedZeroHeight: 0,
        target: 0.0,
        reason: TargetReason.allEmpty,
        notes: notes,
      );
    }
    var start = i;
    if (start < 0) {
      notes.add('resolveTarget: index $i clamped to 0');
      start = 0;
    }
    if (start >= groups.length) {
      notes.add('resolveTarget: index $i clamped to ${groups.length - 1}');
      start = groups.length - 1;
    }

    var j = start;
    var skipped = 0;
    while (j >= 0 && !(groups[j].contentHeight > 0.0)) {
      skipped++;
      j--;
    }
    if (j < 0) {
      notes.add('resolveTarget: all groups up to $start have zero content height');
      return TargetResolution(
        resolvedIndex: null,
        skippedZeroHeight: skipped,
        target: 0.0,
        reason: TargetReason.allEmpty,
        notes: notes,
      );
    }
    return TargetResolution(
      resolvedIndex: j,
      skippedZeroHeight: skipped,
      target: _starts[j],
      reason: TargetReason.resolved,
      notes: notes,
    );
  }

  /// 坑七 + 坑三：吸顶头只加一次，取解析到组的 headerHeight；再夹到可达区间。
  JumpPlan planFor(int index) {
    final resolution = resolveTarget(index);
    final notes = <String>[]..addAll(resolution.notes);
    if (resolution.resolvedIndex == null) {
      notes.add('planFor: allEmpty, theoretical 0');
      return JumpPlan(
        resolvedIndex: null,
        skippedZeroHeight: resolution.skippedZeroHeight,
        reason: TargetReason.allEmpty,
        theoretical: 0.0,
        reachable: math.max(minOffset, math.min(0.0, effectiveMaxOffset)),
        notes: notes,
      );
    }
    final r = resolution.resolvedIndex!;
    final header = groups[r].headerHeight;
    final theoretical = _starts[r] + (hasStickyHeader ? header : 0.0);
    final reachable = math.max(minOffset, math.min(theoretical, effectiveMaxOffset));
    return JumpPlan(
      resolvedIndex: r,
      skippedZeroHeight: resolution.skippedZeroHeight,
      reason: TargetReason.resolved,
      theoretical: theoretical,
      reachable: reachable,
      notes: notes,
    );
  }

  double theoreticalFor(int index) => planFor(index).theoretical;

  double reachableFor(int index) => planFor(index).reachable;

  /// 坑三：到位判定必须对比 reachable，而不是 theoretical。
  bool reached(double actualOffset, JumpPlan plan) {
    if (actualOffset.isNaN) return false;
    return (actualOffset - plan.reachable).abs() <= eps;
  }

  bool reachedGroup(double actualOffset, int index) {
    return reached(actualOffset, planFor(index));
  }

  /// 坑二：二段校正的纯函数实现。轮次与累计量由调用方通过 [state] 传入。
  CorrectionResult correction(
    double actualAfterJump,
    JumpPlan plan, [
    CorrectionState state = const CorrectionState(),
  ]) {
    final notes = <String>[];
    final actual = actualAfterJump.isNaN ? 0.0 : actualAfterJump;
    if (actualAfterJump.isNaN) {
      notes.add('correction: actualAfterJump is NaN, treated as 0');
    }
    final delta = plan.reachable - actual;
    final total = state.totalCorrectionPx + delta.abs();

    if (delta.abs() <= eps) {
      return CorrectionResult(
        delta: delta,
        round: state.round,
        done: true,
        exhausted: false,
        next: CorrectionState(
          round: state.round,
          totalCorrectionPx: total,
        ),
        notes: notes,
      );
    }

    final round = state.round + 1;
    if (total > maxTotalCorrectionPx) {
      notes.add(
        'correction: total correction $total exceeds cap $maxTotalCorrectionPx',
      );
      return CorrectionResult(
        delta: delta,
        round: round,
        done: true,
        exhausted: true,
        next: CorrectionState(round: round, totalCorrectionPx: total),
        notes: notes,
      );
    }
    if (round > maxRounds) {
      notes.add('correction: round $round exceeds maxRounds $maxRounds');
      return CorrectionResult(
        delta: delta,
        round: round,
        done: true,
        exhausted: true,
        next: CorrectionState(round: round, totalCorrectionPx: total),
        notes: notes,
      );
    }
    return CorrectionResult(
      delta: delta,
      round: round,
      done: false,
      exhausted: false,
      next: CorrectionState(round: round, totalCorrectionPx: total),
      notes: notes,
    );
  }

  /// 坑六：二分找最后一个 offsetOfGroup(i) <= offset 的 i，不四舍五入。
  ReverseResult groupAtOffset(double offset) {
    final notes = <String>[];
    if (groups.isEmpty) {
      notes.add('groupAtOffset: no groups');
      return ReverseResult(visibleIndex: null, notes: notes);
    }
    var value = offset;
    if (value.isNaN) {
      notes.add('groupAtOffset: offset is NaN, treated as 0');
      value = 0.0;
    }
    if (value < 0.0) {
      return ReverseResult(visibleIndex: 0, notes: notes);
    }
    if (value >= contentHeight) {
      return ReverseResult(visibleIndex: groups.length - 1, notes: notes);
    }
    var lo = 0;
    var hi = groups.length - 1;
    var answer = 0;
    while (lo <= hi) {
      final mid = lo + ((hi - lo) >> 1);
      if (_starts[mid] <= value) {
        answer = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return ReverseResult(visibleIndex: answer, notes: notes);
  }
}

/// 拖动生命周期控制器。结束即停，不产生速度或 fling。
class IndexBarDragController {
  final IndexBarSolver solver;
  int? _index;
  bool _dragging = false;
  final List<String> _notes = <String>[];

  IndexBarDragController(this.solver);

  bool get isDragging => _dragging;

  int? get currentIndex => _index;

  void beginDrag() {
    _dragging = true;
    _index = null;
    _notes.clear();
  }

  DragUpdateResult update(double y, double x) {
    if (!_dragging) {
      final notes = <String>['update called without beginDrag'];
      return DragUpdateResult(
        index: null,
        outOfBar: OutOfBar.none,
        cancelled: false,
        notes: notes,
      );
    }
    final hit = solver.hitAt(y, x);
    _index = hit.index;
    _notes.addAll(hit.notes);
    return DragUpdateResult(
      index: hit.index,
      outOfBar: hit.outOfBar,
      cancelled: hit.cancelled,
      notes: hit.notes,
    );
  }

  DragEndResult endDrag() {
    if (!_dragging) {
      return DragEndResult(
        index: null,
        notes: <String>['endDrag called without beginDrag'],
      );
    }
    final result = DragEndResult(index: _index, notes: _notes);
    _dragging = false;
    _index = null;
    _notes.clear();
    return result;
  }

  /// tap 与 drag 完全同路径：一次 beginDrag / update / endDrag。
  DragEndResult tapAt(double y, double x) {
    beginDrag();
    update(y, x);
    return endDrag();
  }
}
