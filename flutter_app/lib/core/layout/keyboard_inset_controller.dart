// file: lib/core/layout/keyboard_inset_controller.dart
import 'keyboard_inset.dart';

/// 带记忆的薄壳：只负责把上一帧的 inset / 时间 / 焦点身份喂回去，并记账。
class KeyboardInsetController {
  KeyboardInsetController({
    KeyboardInsetSolver solver = const KeyboardInsetSolver(),
  }) : _solver = solver;

  final KeyboardInsetSolver _solver;

  final Map<InsetReason, int> _counts = <InsetReason, int>{
    for (final InsetReason r in InsetReason.values) r: 0,
  };

  double _inset = 0;
  int? _lastChangeMs;
  String? _focusKey;
  int _plans = 0;
  bool _disposed = false;

  InsetPlan _last = const InsetPlan(
    bottomInset: 0,
    shiftPx: 0,
    targetOffset: 0,
    reason: InsetReason.badInput,
    visibleFraction: 0,
    blockedBy: null,
  );

  int get plansCount => _plans;

  /// 冗余口径：直方图各桶之和（恒等于 [plansCount]）。
  int get reasonHistogram =>
      _counts.values.fold<int>(0, (int a, int b) => a + b);

  InsetPlan get lastPlan => _last;

  bool get isDisposed => _disposed;

  Map<InsetReason, int> get histogram =>
      Map<InsetReason, int>.unmodifiable(_counts);

  /// `input` 里的 currentInset / lastInsetChangeMs / lastFocusKey 会被内部状态覆盖。
  InsetPlan update(InsetInput input) {
    // dispose 之后：返回全零 badInput，且不再记账（plansCount 不增长）。
    if (_disposed) {
      return const InsetPlan(
        bottomInset: 0,
        shiftPx: 0,
        targetOffset: 0,
        reason: InsetReason.badInput,
        visibleFraction: 0,
        blockedBy: null,
      );
    }

    final InsetInput effective = InsetInput(
      viewportHeight: input.viewportHeight,
      keyboardRawHeight: input.keyboardRawHeight,
      safeBottom: input.safeBottom,
      currentInset: _inset,
      scrollOffset: input.scrollOffset,
      contentExtent: input.contentExtent,
      focusRect: input.focusRect,
      nowMs: input.nowMs,
      focused: input.focused,
      lastInsetChangeMs: _lastChangeMs,
      lastFocusKey: _focusKey,
      focusKey: input.focusKey,
    );

    final InsetPlan plan = _solver.solve(effective);

    _plans++;
    _counts[plan.reason] = (_counts[plan.reason] ?? 0) + 1;
    _last = plan;

    // 脏入参不参与记账：本帧「不动」，不能借机把状态清零。
    if (plan.reason == InsetReason.badInput) {
      return plan;
    }

    // 只有 inset 真的变了才刷新时间戳，否则滞后永不到期。
    if (plan.bottomInset != _inset) {
      _inset = plan.bottomInset;
      _lastChangeMs = input.nowMs;
    }
    _focusKey = input.focusKey;
    return plan;
  }

  void dispose() {
    _disposed = true;
  }

  /// 恒等式：返回 true 表示账本自洽。
  bool verifyLedger() {
    if (!_counts.keys.toSet().containsAll(InsetReason.values)) {
      return false;
    }
    final int sum = _counts.values.fold<int>(0, (int a, int b) => a + b);
    return _plans == sum;
  }
}
