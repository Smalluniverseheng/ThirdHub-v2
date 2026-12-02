// file: lib/core/layout/keyboard_inset.dart
import 'dart:math' as math;

/// 轴对齐矩形（逻辑像素，左上原点）。
class RectF {
  const RectF(this.left, this.top, this.right, this.bottom);

  final double left, top, right, bottom;

  double get width => right - left;
  double get height => bottom - top;

  /// 宽或高非正即为空（可能为负）。
  bool get isEmpty => width <= 0 || height <= 0;

  /// 四个分量都有限。
  bool get isFiniteRect =>
      left.isFinite && top.isFinite && right.isFinite && bottom.isFinite;

  /// 整体纵向平移 [dy]（负值向上）。
  RectF shift(double dy) => RectF(left, top + dy, right, bottom + dy);

  /// 交集；无交集时宽高为负，交由 [isEmpty] 判定。
  RectF intersect(RectF other) => RectF(
        math.max(left, other.left),
        math.max(top, other.top),
        math.min(right, other.right),
        math.min(bottom, other.bottom),
      );

  static const RectF empty = RectF(0, 0, 0, 0);

  @override
  String toString() => 'RectF($left, $top, $right, $bottom)';
}

/// 一帧的原始输入。
class InsetInput {
  const InsetInput({
    required this.viewportHeight,
    required this.keyboardRawHeight,
    required this.safeBottom,
    required this.currentInset,
    required this.scrollOffset,
    required this.contentExtent,
    required this.focusRect,
    required this.nowMs,
    this.focused = true,
    this.lastInsetChangeMs,
    this.lastFocusKey,
    this.focusKey,
  });

  /// 视口高（不含任何 inset）。
  final double viewportHeight;

  /// 系统上报的键盘高度（可能已含安全区）。
  final double keyboardRawHeight;

  /// 底部安全区/手势条高度。
  final double safeBottom;

  /// 上一帧生效的 bottom inset。
  final double currentInset;

  /// 当前滚动偏移（>=0）。
  final double scrollOffset;

  /// 可滚内容总高。
  final double contentExtent;

  /// 焦点框在**内容坐标系**里的矩形。
  final RectF focusRect;

  final int nowMs;
  final bool focused;
  final int? lastInsetChangeMs;
  final String? lastFocusKey;
  final String? focusKey;

  /// 焦点身份变化即视为一次「新会话」的弹收。
  bool get isFocusChanged => lastFocusKey != focusKey;
}

/// 什么原因导致的决策（一次只报一个主因，按优先级取）。
enum InsetReason {
  keyboardHidden,
  debounced,
  heldForHysteresis,
  focusLost,
  alreadyVisible,
  scrollOnly,
  insetOnly,
  scrollAndInset,
  offsetClamped,
  blocked,
  badInput,
}

class InsetPolicy {
  const InsetPolicy({
    this.minVisibleFraction = 0.6,
    this.keepMargin = 12.0,
    this.hysteresisMs = 140,
    this.jitterWindowMs = 1200,
    this.jitterThreshold = 3,
    this.pinnedInsetWhileJitter = true,
    this.maxShiftPerFrame = 0.6,
  });

  /// 焦点框至少露出这么多才不滚。
  final double minVisibleFraction;

  /// 焦点上下留白。
  final double keepMargin;

  /// 收起后 inset 至少再撑这么久。
  final int hysteresisMs;

  /// 抖动统计窗口。
  final int jitterWindowMs;

  /// 窗口内弹收次数达它 → 抑制（无状态求解器只做展示，判定见规则 6）。
  final int jitterThreshold;

  /// 抖动窗口内是否钉住当前 inset。
  final bool pinnedInsetWhileJitter;

  /// 单帧位移上限比例（× viewportHeight）。
  final double maxShiftPerFrame;
}

class InsetPlan {
  const InsetPlan({
    required this.bottomInset,
    required this.shiftPx,
    required this.targetOffset,
    required this.reason,
    required this.visibleFraction,
    required this.blockedBy,
  });

  final double bottomInset;

  /// 内容需向上位移的像素（正数为上移，负数为回让）。
  final double shiftPx;

  /// 应用后的 scrollOffset。
  final double targetOffset;

  final InsetReason reason;
  final double visibleFraction;

  /// 'top' | 'bottom' | 'content' | 'rate' | null
  final String? blockedBy;

  bool get moved => shiftPx > 0;

  @override
  String toString() => 'InsetPlan(inset: $bottomInset, shift: $shiftPx, '
      'target: $targetOffset, reason: ${reason.name}, '
      'visible: $visibleFraction, blockedBy: $blockedBy)';
}

/// 无状态求解器：同样的输入永远得到同样的输出。
class KeyboardInsetSolver {
  const KeyboardInsetSolver({this.policy = const InsetPolicy()});

  final InsetPolicy policy;

  static const double _eps = 1e-9;

  static const InsetPlan _badPlan = InsetPlan(
    bottomInset: 0,
    shiftPx: 0,
    targetOffset: 0,
    reason: InsetReason.badInput,
    visibleFraction: 0,
    blockedBy: null,
  );

  InsetPlan solve(InsetInput input) {
    // 规则 1：脏入参 → 全零 badInput，不抛异常。
    if (!_isSane(input)) {
      return _badPlan;
    }

    // 规则 2/3：安全区只扣一次（raw - safe，不是 raw，也不是 raw - safe*2）。
    final double targetInset = input.keyboardRawHeight <= 0
        ? 0.0
        : math.max(input.keyboardRawHeight - input.safeBottom, 0.0);

    // 规则 4：失焦立即归零，压过滞后与抖动抑制，且不再滚动。
    if (!input.focused) {
      return _build(
        input,
        bottomInset: 0,
        shiftPx: 0,
        targetOffset: input.scrollOffset,
        reason: InsetReason.focusLost,
      );
    }

    final int? lastChange = input.lastInsetChangeMs;
    final int sinceChange = lastChange == null ? -1 : input.nowMs - lastChange;

    // 规则 6：抖动抑制（明确排在规则 5 之前）。
    if (input.isFocusChanged &&
        sinceChange >= 0 &&
        sinceChange < policy.jitterWindowMs) {
      final double held =
          policy.pinnedInsetWhileJitter ? input.currentInset : targetInset;
      return _build(
        input,
        bottomInset: held,
        shiftPx: 0,
        targetOffset: input.scrollOffset,
        reason: InsetReason.debounced,
      );
    }

    // 规则 5：收起滞后（弹出永远立即，收起才等）。
    if (targetInset < input.currentInset &&
        sinceChange >= 0 &&
        sinceChange < policy.hysteresisMs) {
      return _build(
        input,
        bottomInset: input.currentInset,
        shiftPx: 0,
        targetOffset: input.scrollOffset,
        reason: InsetReason.heldForHysteresis,
      );
    }

    // 规则 2 落地：键盘不贡献 inset（收起 / 被安全区吃掉）→ inset 0，不滚。
    if (targetInset <= 0) {
      return _build(
        input,
        bottomInset: 0,
        shiftPx: 0,
        targetOffset: input.scrollOffset,
        reason: InsetReason.keyboardHidden,
      );
    }

    final double inset = targetInset;
    final bool insetChanged = (inset - input.currentInset).abs() > _eps;

    // 可用区必须用「扣掉新 inset 之后」的高度，不能拿整屏算。
    final double available = input.viewportHeight - inset;
    final double maxScroll = math.max(input.contentExtent - available, 0.0);

    // 规则 7：已经够可见就不动。
    if (_isVisible(input, available, input.scrollOffset)) {
      return _build(
        input,
        bottomInset: inset,
        shiftPx: 0,
        targetOffset: input.scrollOffset,
        reason:
            insetChanged ? InsetReason.insetOnly : InsetReason.alreadyVisible,
      );
    }

    // 规则 8：位移求解（底边对齐到可用区底 - keepMargin；底边不越界时再看顶边）。
    final RectF onScreen = input.focusRect.shift(-input.scrollOffset);
    final double desiredBottom = available - policy.keepMargin;
    double need = onScreen.bottom - desiredBottom;
    if (need <= 0 && onScreen.top < policy.keepMargin) {
      need = onScreen.top - policy.keepMargin;
    }

    // 规则 13：整像素，向远离零方向取整（少滚 0.4px 就是「差一点没露」）。
    double shift = need > 0 ? need.ceilToDouble() : need.floorToDouble();
    if (shift == 0) {
      shift = 0.0; // 归一 -0.0
    }

    // 规则 11：单帧位移上限。
    String? blockedBy;
    final double rateCap = input.viewportHeight * policy.maxShiftPerFrame;
    if (shift.abs() > rateCap) {
      final double cap = rateCap.floorToDouble();
      shift = shift.isNegative ? -cap : cap;
      blockedBy = 'rate';
    }

    // 规则 9：夹取到 [0, maxScroll]，并把 shiftPx 改成「实际发生的位移」。
    final double desired = input.scrollOffset + shift;
    double target = desired.clamp(0.0, maxScroll);
    InsetReason? forced;
    if ((target - desired).abs() > _eps) {
      forced = InsetReason.offsetClamped;
      blockedBy = target <= 0 ? 'top' : 'bottom';
      shift = _clean(target - input.scrollOffset);
    } else if (shift == 0) {
      target = input.scrollOffset; // 零位移不得篡改原 offset
    }

    // 规则 10：滚不动也滚不了（内容不够高）→ 如实报 blocked，不假装成功。
    if (maxScroll <= 0 && !_isVisible(input, available, target)) {
      return _build(
        input,
        bottomInset: inset,
        shiftPx: 0,
        targetOffset: 0,
        reason: InsetReason.blocked,
        blockedBy: 'content',
      );
    }

    // 规则 12：inset / 位移三选一（9/10 已给出更具体的原因时不覆盖）。
    final InsetReason reason = forced ??
        (shift == 0
            ? (insetChanged
                ? InsetReason.insetOnly
                : InsetReason.alreadyVisible)
            : (insetChanged
                ? InsetReason.scrollAndInset
                : InsetReason.scrollOnly));

    return _build(
      input,
      bottomInset: inset,
      shiftPx: shift,
      targetOffset: target,
      reason: reason,
      blockedBy: blockedBy,
    );
  }

  /// 可见比例 + 底边留白都满足才算可见（规则 7 的判据，规则 10 复用）。
  bool _isVisible(InsetInput input, double available, double offset) {
    final RectF r = input.focusRect.shift(-offset);
    final double h = input.focusRect.height;
    final double fraction = h <= 0 ? 1.0 : _fraction(r, available, h);
    return fraction >= policy.minVisibleFraction &&
        r.bottom <= available - policy.keepMargin;
  }

  /// 可见高 / 焦点高，均按传入的 available（已扣 inset）计算。
  double _fraction(RectF onScreen, double available, double h) {
    final double top = math.max(onScreen.top, 0.0);
    final double bottom = math.min(onScreen.bottom, available);
    final double visible = bottom - top;
    if (!visible.isFinite || visible <= 0) {
      return 0.0;
    }
    return (visible / h).clamp(0.0, 1.0);
  }

  InsetPlan _build(
    InsetInput input, {
    required double bottomInset,
    required double shiftPx,
    required double targetOffset,
    required InsetReason reason,
    String? blockedBy,
  }) {
    final double h = input.focusRect.height;
    final double available = input.viewportHeight - bottomInset;
    final double fraction = h <= 0
        ? 1.0
        : _fraction(input.focusRect.shift(-targetOffset), available, h);
    return InsetPlan(
      bottomInset: bottomInset,
      shiftPx: shiftPx,
      targetOffset: _clean(targetOffset),
      reason: reason,
      visibleFraction: fraction,
      blockedBy: blockedBy,
    );
  }

  bool _isSane(InsetInput i) {
    if (!i.viewportHeight.isFinite || i.viewportHeight <= 0) return false;
    if (!i.contentExtent.isFinite || i.contentExtent < 0) return false;
    if (!i.scrollOffset.isFinite || i.scrollOffset < 0) return false;
    if (!i.keyboardRawHeight.isFinite) return false;
    if (!i.safeBottom.isFinite) return false;
    if (!i.currentInset.isFinite) return false;
    if (!i.focusRect.isFiniteRect) return false;
    return true;
  }

  static double _clean(double v) => v == 0 ? 0.0 : v;
}
