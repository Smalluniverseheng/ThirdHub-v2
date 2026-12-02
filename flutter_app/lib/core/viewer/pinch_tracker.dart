// file: lib/core/viewer/pinch_tracker.dart

// 双指追踪：把指针序列折算成 (scaleDelta, focalViewport)。
// 设计要点：状态更新全部发生在 onPointerXxx 里，currentDelta 只读不写，
// 因此重复调用 getter 结果完全一致（幂等）。
import 'dart:math' as math;

import 'view_transform.dart';

/// 恰好两根活跃手指时，逐次采样出缩放增量与焦点（视口坐标）。
class PinchTracker {
  /// 距离小于该值视为「两指重合」，增量退化为 1.0，绝不除零。
  static const double _minDistance = 1e-9;

  /// 参与捏合的指针（插入序，最多 2 个）。默认 Map 保持插入顺序。
  final Map<int, Vec2> _primary = <int, Vec2>{};

  /// 第三根及以后的手指：只记 id，用来吞掉它们的 move/up，不参与计算。
  final Set<int> _extra = <int>{};

  double _lastDistance = 0.0;
  bool _hasBaseline = false;
  (double, Vec2)? _delta;

  /// 只有恰好 2 个活跃指针时非 null；否则为 null（调用方需判空而不是假设有值）。
  (double, Vec2)? get currentDelta => _delta;

  /// 当前是否处于两指追踪状态（与 [currentDelta] != null 等价）。
  bool get isTracking => _primary.length == 2;

  int get primaryCount => _primary.length;

  void onPointerDown(int id, Vec2 p) {
    if (_primary.containsKey(id)) {
      // 重复 down：位置没变就不重新采样，保证同输入同输出。
      if (_primary[id] == p) return;
      _primary[id] = p;
      _sample();
      return;
    }
    if (_extra.contains(id)) return; // 已是被忽略的手指

    if (_primary.length < 2) {
      _primary[id] = p;
      // 凑齐两根 = 新的一对，基线作废，本次采样返回 (1.0, 中点)。
      if (_primary.length == 2) _hasBaseline = false;
      _sample();
      return;
    }
    // 三指及以上：忽略，不重置、不参与（重置会让画面跳变）。
    _extra.add(id);
  }

  void onPointerMove(int id, Vec2 p) {
    if (_extra.contains(id)) return; // 第三指移动：忽略
    final Vec2? previous = _primary[id];
    if (previous == null) return; // 未知 id：忽略
    if (previous == p) return; // 位置未变：不产生新采样
    _primary[id] = p;
    _sample();
  }

  void onPointerUp(int id) {
    if (_extra.remove(id)) return; // 第三指抬起：两指追踪完全不受影响
    if (_primary.remove(id) == null) return; // 未知 id：忽略
    // 少了一根手指，旧基线失效；下一次凑齐两指时从头取基线。
    _hasBaseline = false;
    _lastDistance = 0.0;
    _sample();
  }

  void reset() {
    _primary.clear();
    _extra.clear();
    _delta = null;
    _hasBaseline = false;
    _lastDistance = 0.0;
  }

  void _sample() {
    if (_primary.length != 2) {
      _delta = null;
      return;
    }
    final List<Vec2> pts = _primary.values.toList(growable: false);
    final Vec2 a = pts[0];
    final Vec2 b = pts[1];
    final double dx = b.x - a.x;
    final double dy = b.y - a.y;
    final double distance = math.sqrt(dx * dx + dy * dy);
    final Vec2 focal = Vec2((a.x + b.x) / 2.0, (a.y + b.y) / 2.0);

    if (!_hasBaseline) {
      // 首帧：只有一个采样，没有可比对象 -> 增量 1.0，但仍给出中点。
      _hasBaseline = true;
      _lastDistance = distance;
      _delta = (1.0, focal);
      return;
    }

    final double scaleDelta = (distance <= _minDistance ||
            _lastDistance <= _minDistance)
        ? 1.0
        : distance / _lastDistance;
    _lastDistance = distance;
    _delta = (scaleDelta, focal);
  }
}
