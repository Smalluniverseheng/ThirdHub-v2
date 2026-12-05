// file: lib/core/keyboard/inset_avoidance.dart
import 'dart:math' as math;

/// 单个、互斥的决策原因。
enum Reason {
  noop,
  animated,
  animating,
  keyboardHidden,
  userInterrupted,
  caretPriority,
  tallFieldTopAlign,
  clampedByContent,
  limitHit,
}

/// 纯输入：不含任何 Widget / ScrollController。
///
/// 焦点坐标按调用方当前滚动状态给出：`focusBottom`/`caretBottom` 是相对可见区顶部的
/// 坐标，`focusTop` 在「超高字段顶部对齐」分支被当作目标内容偏移使用。
class InsetSolveInput {
  const InsetSolveInput({
    required this.viewportHeight,
    required this.keyboardInset,
    required this.previousInset,
    required this.currentOffset,
    required this.minOffset,
    required this.maxOffset,
    required this.focusTop,
    required this.focusBottom,
    this.focusHeight = 0.0,
    this.caretBottom,
    this.caretHeight = 1.0,
    this.bottomBarHeight = 0.0,
    this.margin = 0.0,
    this.modifier = 0.0,
    this.innerOffset = 0.0,
    this.innerMaxOffset = 0.0,
    this.outerMaxOffset,
    this.userInterrupted = false,
  });

  final double viewportHeight;
  final double keyboardInset;
  final double previousInset;
  final double bottomBarHeight;
  final double margin;
  final double modifier;
  final double currentOffset;
  final double minOffset;
  final double maxOffset;
  final double focusTop;
  final double focusBottom;
  final double focusHeight;
  final double? caretBottom;
  final double caretHeight;
  final double innerOffset;
  final double innerMaxOffset;
  final double? outerMaxOffset;
  final bool userInterrupted;
}

/// 纯输出：接入层按 [changed] 自行调用 jumpTo / animateTo。
class SolveResult {
  const SolveResult._({
    required this.changed,
    required this.target,
    required this.delta,
    required this.innerDelta,
    required this.outerDelta,
    required this.reason,
    required this.notes,
    required this.visibleBottom,
    required this.visibleHeight,
    required this.contentVisible,
  });

  final bool changed;
  final double target;
  final double delta;
  final double innerDelta;
  final double outerDelta;
  final Reason reason;
  final List<String> notes;
  final double visibleBottom;
  final double visibleHeight;
  final double contentVisible;

  @override
  String toString() {
    return 'SolveResult(changed: $changed, target: $target, delta: $delta, '
        'innerDelta: $innerDelta, outerDelta: $outerDelta, reason: $reason, '
        'visibleBottom: $visibleBottom, contentVisible: $contentVisible, '
        'notes: $notes)';
  }
}

class _Prepared {
  _Prepared({
    required this.notes,
    required this.keyboardInset,
    required this.previousInset,
    required this.bottomBarHeight,
    required this.margin,
    required this.visibleBottom,
    required this.visibleHeight,
    required this.contentVisible,
    required this.currentOffset,
    required this.minOffset,
    required this.maxOffset,
    required this.focusTop,
    required this.focusBottom,
    required this.focusHeight,
    required this.caretBottom,
    required this.innerRemain,
    required this.outerLimit,
  });

  final List<String> notes;
  final double keyboardInset;
  final double previousInset;
  final double bottomBarHeight;
  final double margin;
  final double visibleBottom;
  final double visibleHeight;
  final double contentVisible;
  final double currentOffset;
  final double minOffset;
  final double maxOffset;
  final double focusTop;
  final double focusBottom;
  final double focusHeight;
  final double? caretBottom;
  final double innerRemain;
  final double outerLimit;
}

double _nonNegative(double value, String name, List<String> notes) {
  if (!value.isFinite || value < 0.0) {
    notes.add('$name=$value 非有限或为负，已按 0 处理');
    return 0.0;
  }
  return value;
}

double _finite(double value, double fallback, String name, List<String> notes) {
  if (!value.isFinite) {
    notes.add('$name=$value 非有限，已按 $fallback 处理');
    return fallback;
  }
  return value;
}

_Prepared _prepare(InsetSolveInput input) {
  final notes = <String>[];

  final viewportHeight = _nonNegative(input.viewportHeight, 'viewportHeight', notes);
  final keyboardInset = _nonNegative(input.keyboardInset, 'keyboardInset', notes);
  final previousInset = _nonNegative(input.previousInset, 'previousInset', notes);
  final bottomBarHeight = _nonNegative(input.bottomBarHeight, 'bottomBarHeight', notes);
  final marginRaw = _nonNegative(input.margin, 'margin', notes);
  final modifier = _nonNegative(input.modifier, 'modifier', notes);

  // 坑一/坑二：只认一个来源，底栏与键盘取 max 而不是相加。
  var visibleBottom = viewportHeight - math.max(keyboardInset, bottomBarHeight);
  if (visibleBottom < 0.0) {
    notes.add('visibleBottom 为负，已夹到 0');
    visibleBottom = 0.0;
  }
  if (visibleBottom > viewportHeight) {
    notes.add('visibleBottom 超出 viewportHeight，已夹到 viewportHeight');
    visibleBottom = viewportHeight;
  }
  final visibleHeight = visibleBottom;

  var margin = marginRaw;
  if (margin > visibleHeight) {
    notes.add('margin 大于可见区高度，已夹到可见区高度');
    margin = visibleHeight;
  }
  var contentVisible = visibleHeight - margin - modifier;
  if (contentVisible < 0.0) {
    notes.add('contentVisible 为负，已夹到 0');
    contentVisible = 0.0;
  }
  if (contentVisible > visibleHeight) {
    contentVisible = visibleHeight;
  }

  var minOffset = _finite(input.minOffset, 0.0, 'minOffset', notes);
  var maxOffset = _finite(input.maxOffset, 0.0, 'maxOffset', notes);
  if (maxOffset < minOffset) {
    notes.add('maxOffset < minOffset，已令 maxOffset = minOffset');
    maxOffset = minOffset;
  }
  var currentOffset = _finite(input.currentOffset, 0.0, 'currentOffset', notes);
  if (currentOffset < minOffset) {
    notes.add('currentOffset < minOffset，已夹到 minOffset');
    currentOffset = minOffset;
  }
  if (currentOffset > maxOffset) {
    notes.add('currentOffset > maxOffset，已夹到 maxOffset');
    currentOffset = maxOffset;
  }

  var focusTop = _nonNegative(input.focusTop, 'focusTop', notes);
  var focusBottom = _nonNegative(input.focusBottom, 'focusBottom', notes);
  final focusHeight = _nonNegative(input.focusHeight, 'focusHeight', notes);
  if (focusBottom < focusTop) {
    notes.add('focusBottom < focusTop，已令 focusBottom = focusTop');
    focusBottom = focusTop;
  }
  if (focusHeight > focusBottom - focusTop && focusBottom - focusTop >= 0.0) {
    notes.add('focusHeight 大于焦点框高度，仍按调用方给出的高度求解');
  }

  double? caretBottom;
  final caretHeight = _nonNegative(input.caretHeight, 'caretHeight', notes);
  if (input.caretBottom != null) {
    if (caretHeight <= 0.0) {
      notes.add('caretHeight 为 0，已忽略该 caret');
    } else {
      caretBottom = _nonNegative(input.caretBottom!, 'caretBottom', notes);
    }
  }

  final innerOffset = _nonNegative(input.innerOffset, 'innerOffset', notes);
  var innerMaxOffset = _nonNegative(input.innerMaxOffset, 'innerMaxOffset', notes);
  if (innerMaxOffset < innerOffset) {
    notes.add('innerMaxOffset < innerOffset，内层剩余按 0 处理');
    innerMaxOffset = innerOffset;
  }
  final outerMaxOffset = input.outerMaxOffset == null
      ? maxOffset
      : _finite(input.outerMaxOffset!, maxOffset, 'outerMaxOffset', notes);
  final outerLimit = math.max(0.0, outerMaxOffset - currentOffset);

  return _Prepared(
    notes: notes,
    keyboardInset: keyboardInset,
    previousInset: previousInset,
    bottomBarHeight: bottomBarHeight,
    margin: margin,
    visibleBottom: visibleBottom,
    visibleHeight: visibleHeight,
    contentVisible: contentVisible,
    currentOffset: currentOffset,
    minOffset: minOffset,
    maxOffset: maxOffset,
    focusTop: focusTop,
    focusBottom: focusBottom,
    focusHeight: focusHeight,
    caretBottom: caretBottom,
    innerRemain: math.max(0.0, innerMaxOffset - innerOffset),
    outerLimit: outerLimit,
  );
}

class _Projection {
  const _Projection({
    required this.need,
    required this.delta,
    required this.reason,
  });

  final bool need;
  final double delta;
  final Reason reason;
}

SolveResult _result({
  required _Prepared prepared,
  required bool changed,
  required double target,
  required double delta,
  required double innerDelta,
  required double outerDelta,
  required Reason reason,
}) {
  return SolveResult._(
    changed: changed,
    target: target,
    delta: delta,
    innerDelta: innerDelta,
    outerDelta: outerDelta,
    reason: reason,
    notes: List<String>.unmodifiable(prepared.notes),
    visibleBottom: prepared.visibleBottom,
    visibleHeight: prepared.visibleHeight,
    contentVisible: prepared.contentVisible,
  );
}

/// 无位移的统一出口：保证 changed=false 时 target 恒等于 currentOffset。
SolveResult _staticResult(_Prepared prepared, Reason reason) {
  return _result(
    prepared: prepared,
    changed: false,
    target: prepared.currentOffset,
    delta: 0.0,
    innerDelta: 0.0,
    outerDelta: 0.0,
    reason: reason,
  );
}

/// 键盘避让求解器：只产出决策，不做任何滚动。
class InsetAvoidanceSolver {
  InsetAvoidanceSolver({
    int settleFrames = 1,
    double eps = 0.5,
    double minScrollPx = 4.0,
  })  : settleFrames = settleFrames < 1 ? 1 : settleFrames,
        eps = (eps.isFinite && eps > 0.0) ? eps : 0.5,
        minScrollPx = (minScrollPx.isFinite && minScrollPx >= 0.0)
            ? minScrollPx
            : 4.0;

  final int settleFrames;
  final double eps;
  final double minScrollPx;

  bool _animating = false;
  _Prepared? _pending;
  _Prepared? _lastPrepared;
  double? _lastInset;
  int _stableCount = 0;
  int _interruptFramesLeft = 0;

  void beginInsetAnimation() {
    _animating = true;
    _pending = null;
    _lastInset = null;
    _stableCount = 0;
  }

  SolveResult onInsetsChanged(InsetSolveInput input) {
    final prepared = _prepare(input);
    _lastPrepared = prepared;

    // 坑八/规则 9：打断优先级最高，并在 settleFrames 帧内保持不动。
    if (_interruptFramesLeft > 0) {
      _interruptFramesLeft -= 1;
      _pending = null;
      _stableCount = 0;
      prepared.notes.add('用户打断冷却期内，保持当前偏移');
      return _staticResult(prepared, Reason.userInterrupted);
    }
    if (input.userInterrupted) {
      _interruptFramesLeft = math.max(1, settleFrames);
      _pending = null;
      _stableCount = 0;
      prepared.notes.add('用户手动滚动，放弃自动滚动并清空 pending');
      return _staticResult(prepared, Reason.userInterrupted);
    }

    // 坑七/规则 8：inset 缩小（含归零）一律不追、不清空当前偏移。
    if (prepared.keyboardInset < prepared.previousInset) {
      _pending = null;
      _stableCount = 0;
      prepared.notes.add('inset 变小，保持当前偏移并清空 pending');
      return _staticResult(prepared, Reason.keyboardHidden);
    }

    if (!_animating) {
      return _solvePrepared(prepared);
    }

    // 坑三/规则 6/7：动画期间只更新 pending（取最新，不累加）。
    final isSameInset = _lastInset == prepared.keyboardInset;
    _stableCount = isSameInset ? _stableCount + 1 : 1;
    _lastInset = prepared.keyboardInset;
    _pending = prepared;
    prepared.notes.add('insets 动画中：只累积 pending，不提交位移');
    final projected = math.max(0.0, _project(prepared).delta);
    return _result(
      prepared: prepared,
      changed: false,
      target: prepared.currentOffset,
      delta: projected,
      innerDelta: 0.0,
      outerDelta: 0.0,
      reason: Reason.animating,
    );
  }

  /// 动画稳定后提交一次；未满足 settleFrames 时继续返回 animating。
  SolveResult commit() {
    final pending = _pending;
    if (!_animating || pending == null) {
      final base = _lastPrepared ?? _prepare(const InsetSolveInput(
            viewportHeight: 0.0,
            keyboardInset: 0.0,
            previousInset: 0.0,
            currentOffset: 0.0,
            minOffset: 0.0,
            maxOffset: 0.0,
            focusTop: 0.0,
            focusBottom: 0.0,
          ));
      base.notes.add('没有待提交的 inset 变化');
      return _staticResult(base, Reason.noop);
    }
    if (_stableCount < settleFrames) {
      pending.notes.add('inset 未稳定 $settleFrames 帧，继续等待');
      final projected = math.max(0.0, _project(pending).delta);
      return _result(
        prepared: pending,
        changed: false,
        target: pending.currentOffset,
        delta: projected,
        innerDelta: 0.0,
        outerDelta: 0.0,
        reason: Reason.animating,
      );
    }

    _animating = false;
    _pending = null;
    _stableCount = 0;
    _lastInset = null;
    pending.notes.add('inset 已稳定，提交一次位移决策');
    return _solvePrepared(pending);
  }

  _Projection _project(_Prepared prepared) {
    // 坑四/规则 3：严格大于 eps 才需要滚，贴边不抖。
    final need = prepared.focusBottom > prepared.contentVisible + eps;
    if (!need) {
      return const _Projection(need: false, delta: 0.0, reason: Reason.noop);
    }

    // 坑五/规则 5：焦点框比可见区还高时退化为保证光标行可见。
    final tall = prepared.focusHeight >
        prepared.visibleHeight - 2.0 * prepared.margin;
    if (tall) {
      final caretBottom = prepared.caretBottom;
      if (caretBottom != null) {
        if (caretBottom > prepared.contentVisible + eps) {
          return _Projection(
            need: true,
            delta: caretBottom - prepared.contentVisible,
            reason: Reason.caretPriority,
          );
        }
        return _Projection(
          need: true,
          delta: prepared.focusBottom - prepared.contentVisible,
          reason: Reason.animated,
        );
      }
      return _Projection(
        need: true,
        delta: prepared.focusTop - prepared.margin - prepared.currentOffset,
        reason: Reason.tallFieldTopAlign,
      );
    }

    return _Projection(
      need: true,
      delta: prepared.focusBottom - prepared.contentVisible,
      reason: Reason.animated,
    );
  }

  SolveResult _solvePrepared(_Prepared prepared) {
    final projection = _project(prepared);
    if (!projection.need) {
      return _staticResult(prepared, Reason.noop);
    }
    // 规则 4/12：位移太小不动，且 changed=false 时目标就是当前偏移。
    if (projection.delta.abs() < minScrollPx) {
      prepared.notes.add('期望位移小于 minScrollPx，按不滚动处理');
      return _staticResult(prepared, Reason.noop);
    }

    var target = prepared.currentOffset + projection.delta;
    var reason = projection.reason;
    var hitMax = false;
    var hitMin = false;
    if (target > prepared.maxOffset) {
      target = prepared.maxOffset;
      hitMax = true;
    }
    if (target < prepared.minOffset) {
      target = prepared.minOffset;
      hitMin = true;
    }
    // 规则 11/14：内容不够导致的夹取优先于 tallField / caretPriority。
    if (hitMax) {
      reason = Reason.clampedByContent;
    } else if (hitMin) {
      reason = Reason.limitHit;
    }

    if (target == prepared.currentOffset) {
      prepared.notes.add('已在滚动边界，目标与当前偏移相同');
      return _staticResult(
        prepared,
        hitMax || hitMin ? Reason.limitHit : Reason.noop,
      );
    }

    // 坑六/规则 10：delta 先由内层承担，剩余交给外层，两层绝不各算一遍。
    final positiveDelta = math.max(0.0, projection.delta);
    final take = math.min(positiveDelta, prepared.innerRemain);
    final rest = positiveDelta - take;
    final innerDelta = math.max(0.0, take);
    final outerDelta = math.max(0.0, math.min(rest, prepared.outerLimit));

    return _result(
      prepared: prepared,
      changed: true,
      target: target,
      delta: projection.delta,
      innerDelta: innerDelta,
      outerDelta: outerDelta,
      reason: reason,
    );
  }
}
