// file: lib/core/gesture/controller_pool.dart
//
// AnimationController 池：按 key 复用、引用计数、统一收口 dispose。
//
// 错误策略（二选一，这里选"按路径分"并写清理由）：
//  - 获取型操作（acquire）：池已 disposeAll 后一律 throw StateError。
//    理由：此时外部 TickerProvider 通常随 State 一起死了，静默新建 controller 只会造出
//    永不释放的 Ticker（"Ticker was active when its TickerProvider was disposed"）。
//  - 释放型操作（release / disposeAll / assertNoLeak）：静默幂等、绝不抛。
//    理由：它们只出现在 dispose 路径上，抛异常会让一个清理顺序问题升级成页面崩溃。
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show TickerProvider;

/// 一个被池托管的 controller。
class _PooledEntry {
  _PooledEntry({required this.controller, required this.curve});

  final AnimationController controller;

  /// 逻辑曲线，只存不套：套 CurvedAnimation 会再产生一个需要 dispose 的对象。
  Curve curve;

  int refCount = 1;
}

/// 页面内共享的 AnimationController 池。
///
/// 典型用法：
/// ```dart
/// late final AnimationControllerPool _pool =
///     AnimationControllerPool(vsync: this, debugLabel: 'PreviewPage');
///
/// void _animate() {
///   final c = _pool.acquire('controls', duration: const Duration(milliseconds: 200));
///   c.forward();
/// }
///
/// @override
/// void dispose() {
///   _pool.disposeAll(); // 必须先于 super.dispose()，否则 vsync 先死
///   super.dispose();
/// }
/// ```
class AnimationControllerPool {
  AnimationControllerPool({
    required TickerProvider vsync,
    String debugLabel = 'AnimationControllerPool',
  })  : _vsync = vsync,
        _debugLabel = debugLabel;

  final TickerProvider _vsync;
  final String _debugLabel;
  final Map<Object, _PooledEntry> _entries = <Object, _PooledEntry>{};

  bool _disposed = false;
  int _created = 0;
  int _disposedCount = 0;

  bool get isDisposed => _disposed;

  /// 池内当前存活 controller 数量，dispose 后必须为 0。
  int get length => _entries.length;

  /// 累计创建次数，用来证明"同 key 复用没重建"。
  int get totalCreated => _created;

  /// 累计被真正 dispose 的次数，用来证明"没有静默漏掉"。
  int get totalDisposed => _disposedCount;

  List<Object> get keys => _entries.keys.toList(growable: false);

  bool containsKey(Object key) => _entries.containsKey(key);

  int refCountOf(Object key) => _entries[key]?.refCount ?? 0;

  Curve? curveOf(Object key) => _entries[key]?.curve;

  /// 调试用；业务代码不要拿它自己去 dispose。
  AnimationController? peek(Object key) => _entries[key]?.controller;

  /// 取用（不存在则创建，存在则复用并 +1 引用）。
  ///
  /// 复用语义：不重建、不重置 value、不主动 forward —— 已经在播的动画不会被打断。
  /// 因此 [initial] 只在首次创建时生效；[duration] / [curve] 允许热更新（赋值不会重启动画）。
  AnimationController acquire(
    Object key, {
    Duration? duration,
    Curve? curve,
    double? initial,
  }) {
    if (_disposed) {
      throw StateError(
        '$_debugLabel 已经 disposeAll()，不能再 acquire("$key")：'
        'vsync 可能已销毁，新建 controller 会永久泄漏 Ticker。',
      );
    }

    final _PooledEntry? existing = _entries[key];
    if (existing != null) {
      existing.refCount += 1;
      if (duration != null) {
        existing.controller.duration = duration;
      }
      if (curve != null) {
        existing.curve = curve;
      }
      return existing.controller;
    }

    final AnimationController controller = AnimationController(
      vsync: _vsync,
      duration: duration ?? const Duration(milliseconds: 300),
      value: initial ?? 0.0,
      debugLabel: '$_debugLabel($key)',
    );
    _created += 1;
    _entries[key] = _PooledEntry(
      controller: controller,
      curve: curve ?? Curves.linear,
    );
    return controller;
  }

  /// 释放一次引用。返回 true 表示这次真的 stop + dispose 了。
  ///
  /// 引用计数未归零时只减计数，不 stop（别人还在用）；
  /// 未知 key 或池已销毁时返回 false，不抛 —— 保证可重复调用。
  bool release(Object key) {
    if (_disposed) {
      return false;
    }
    final _PooledEntry? entry = _entries[key];
    if (entry == null) {
      return false;
    }
    entry.refCount -= 1;
    if (entry.refCount > 0) {
      return false;
    }
    _entries.remove(key);
    entry.controller.stop();
    entry.controller.dispose();
    _disposedCount += 1;
    return true;
  }

  /// 页面 dispose 时一次清空。幂等。
  void disposeAll() {
    if (_disposed) {
      return;
    }
    for (final _PooledEntry entry in _entries.values) {
      entry.controller.stop();
      entry.controller.dispose();
      _disposedCount += 1;
    }
    _entries.clear();
    _disposed = true;
  }

  /// debug 下断言池已空；release 模式自动变成空操作。
  void assertNoLeak() {
    assert(
      _entries.isEmpty,
      '$_debugLabel 泄漏了 ${_entries.length} 个 AnimationController：'
      '${_entries.keys.toList()}',
    );
  }
}
