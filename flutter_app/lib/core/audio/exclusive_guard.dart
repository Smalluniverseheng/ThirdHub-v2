// file: lib/core/audio/exclusive_guard.dart
import 'dart:async';

/// 停掉某个 owner 的播放器。
typedef OwnerPauseCallback = Future<void> Function(String ownerId);

/// owner 被抢占时的通知（一般用来把它的 UI 切回"已暂停"）。
typedef OwnerEvictedCallback = void Function(String ownerId);

/// 进程内互斥：同一时刻只允许一个播放器出声。
///
/// 所有操作都串行化执行，避免两次并发 acquire 交错出现"双声一帧"。
class ExclusiveGuard {
  ExclusiveGuard({
    required OwnerPauseCallback pauseOwner,
    OwnerEvictedCallback? onEvicted,
  })  : _pauseOwner = pauseOwner,
        _onEvicted = onEvicted;

  final OwnerPauseCallback _pauseOwner;
  final OwnerEvictedCallback? _onEvicted;

  String? _owner;
  bool _disposed = false;
  Future<void> _serial = Future<void>.value();

  String? get currentOwner => _owner;

  bool get isDisposed => _disposed;

  /// 申请独占。已有 owner 时，先 pause 旧的，再把 _owner 换成自己。
  Future<void> acquire(String ownerId) {
    // 同步抛：用错了要立刻炸，不能藏在队列里变成 Future 错误。
    _ensureAlive();
    return _enqueue(() async {
      _ensureAlive();
      if (_owner == ownerId) return;
      final String? previous = _owner;
      if (previous != null) {
        // 顺序不能反：先把旧的声音停掉，再改 _owner。
        // 反过来的话，改完 _owner 到旧播放器真正 pause 之间存在一帧双声。
        await _safePause(previous);
        if (_disposed) return; // await 之后状态可能已经变了
      }
      _owner = ownerId;
    });
  }

  /// 释放。非持有者调用是 no-op，不抛异常。
  Future<void> release(String ownerId) => _enqueue(() async {
        if (_disposed) return;
        if (_owner != ownerId) return;
        _owner = null;
      });

  /// 抢占。旧 owner 会被 pause 并收到 onEvicted 回调。
  Future<void> forceTake(String ownerId) {
    _ensureAlive();
    return _enqueue(() async {
      _ensureAlive();
      if (_owner == ownerId) return;
      final String? previous = _owner;
      if (previous != null) {
        await _safePause(previous);
        if (_disposed) return;
        _notifyEvicted(previous);
      }
      _owner = ownerId;
    });
  }

  /// 全部销毁：停掉当前声音并封印这个 guard。
  Future<void> disposeAll() => _enqueue(() async {
        if (_disposed) return;
        final String? previous = _owner;
        _owner = null;
        _disposed = true;
        if (previous != null) {
          await _safePause(previous);
        }
      });

  Future<void> _enqueue(Future<void> Function() action) {
    final Future<void> previous = _serial;
    final Completer<void> gate = Completer<void>();
    // 串行链本身永不带错误出去，否则一次失败会把后面所有操作卡死。
    _serial = gate.future;
    return previous.then((_) => action()).whenComplete(gate.complete);
  }

  Future<void> _safePause(String ownerId) async {
    try {
      await _pauseOwner(ownerId);
    } catch (_) {
      // 播放器已经崩了也不影响"谁持有"这件事的推进。
    }
  }

  void _notifyEvicted(String ownerId) {
    final OwnerEvictedCallback? callback = _onEvicted;
    if (callback == null) return;
    try {
      callback(ownerId);
    } catch (_) {}
  }

  void _ensureAlive() {
    if (_disposed) {
      throw StateError(
        'ExclusiveGuard 已 disposeAll，不能在销毁后再 acquire/forceTake',
      );
    }
  }
}
