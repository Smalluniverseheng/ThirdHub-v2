// file: lib/core/image/thumb_request_owner.dart

import 'dart:async';

import 'thumb_single_flight.dart';

/// "谁要这张图"变成可追踪句柄：release 只会生效一次，忘配对的泄漏看得见。
class ThumbLease<T> {
  ThumbLease._(this.key, this._result, this._onRelease);

  final String key;
  final Future<T> _result;
  final void Function(ThumbLease<T> lease) _onRelease;

  bool _released = false;

  bool get isReleased => _released;

  /// 申请时那一次的结果；release 之后仍然可 await（不撤 Future）。
  Future<T> get result => _result;

  /// 幂等：第二次及以后什么都不做。
  void release() {
    if (_released) {
      return;
    }
    _released = true;
    _onRelease(this);
  }
}

/// 池只负责配对与如实报告，不做超时回收（时间策略由调用方决定）。
class ThumbLeasePool<T> {
  ThumbLeasePool(ThumbSingleFlight<T> flight) : _flight = flight;

  final ThumbSingleFlight<T> _flight;

  /// 身份集合：Lease 没有重写 ==，这里仍显式用 identity，避免以后加 == 时出意外。
  final Set<ThumbLease<T>> _live = Set<ThumbLease<T>>.identity();

  /// = acquire + 包一层只会 release 一次的 lease。
  ThumbLease<T> lease(String key) {
    final Future<T> result = _flight.acquire(key);
    final ThumbLease<T> handle = ThumbLease<T>._(key, result, _handleRelease);
    _live.add(handle);
    return handle;
  }

  /// 尚未 release 的 lease 数（泄漏检测用）。
  int get liveLeaseCount => _live.length;

  /// 当前仍被持有的 key；本类只报，不自动回收。
  List<String> get leakedKeys =>
      _live.map((ThumbLease<T> lease) => lease.key).toList(growable: false);

  void _handleRelease(ThumbLease<T> lease) {
    _live.remove(lease);
    _flight.release(lease.key);
  }
}
