// file: lib/core/keynav/focus_scope.dart
import 'traversal_planner.dart';

/// 一串可聚焦项 + 当前焦点，纯状态机，不碰 Widget。
class FocusScopeState {
  FocusScopeState(this.planner);

  final TraversalPlanner planner;
  String? _current;
  bool _consumeWhenStuck = true;

  String? get current => _current;

  /// 请求把焦点设到某项；不存在或不可聚焦返回 false 且不改状态。
  bool requestFocus(String id) {
    if (planner.byId(id) == null) return false;
    _current = id;
    return true;
  }

  /// 走一步；返回新的焦点 id，走不动返回 null 且焦点不变。
  /// direction 为 null 表示 Tab 正向。
  String? step(FocusDirection? direction) {
    final String from = _current ?? '';
    final String? target = direction == null
        ? planner.next(from)
        : planner.moveDirectional(from, direction);
    if (target == null) return null;
    if (planner.byId(target) == null) return null;
    _current = target;
    return target;
  }

  /// 走不动时（step 返回 null）是否应该把事件"吃掉"不往上冒。
  bool shouldConsumeWhenStuck() => _consumeWhenStuck;

  void setConsumeWhenStuck(bool value) {
    _consumeWhenStuck = value;
  }
}
