// file: lib/core/net/request_coalescer.dart
//
// 同 key 并发去重 + 可取消。核心不变量：inflight 表只在「真正结束」时才删，
// 且删除发生在 complete 之前，避免订阅者在回调里立刻重发时接到垂死的表项。

import 'dart:async';

/// 取消令牌。可被多个 key 共享（例如整页退出时一次性取消所有在途请求）。
class CancelScope {
  bool _cancelled = false;
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  /// 注册回调。已取消的 scope 不再做补发，调用方需先读 [isCancelled]。
  void addListener(void Function() listener) {
    if (_cancelled) {
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  /// 幂等；同步触发所有监听者，触发前先复制列表以免回调里增删导致并发修改。
  void cancel() {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    final List<void Function()> pending =
        List<void Function()>.of(_listeners, growable: false);
    _listeners.clear();
    for (final void Function() listener in pending) {
      listener();
    }
  }
}

/// 请求被 [CancelScope] 取消时抛出的错误。
class RequestCancelledException implements Exception {
  const RequestCancelledException([this.key]);

  final Object? key;

  @override
  String toString() => 'RequestCancelledException(key: $key)';
}

/// 并发合并器：相同 [K] 的在途请求只执行一次，其余订阅同一个 Future。
class RequestCoalescer<K, V> {
  final Map<K, _InFlight<V>> _inflight = <K, _InFlight<V>>{};

  /// 在途请求数。测试里用它断言“异常/取消后无泄漏”。
  int get pendingCount => _inflight.length;

  bool isPending(K key) => _inflight.containsKey(key);

  /// 发起（或复用）一次请求。
  ///
  /// [cancelScope] 取消后：本次请求的订阅者立刻收到 [RequestCancelledException]，
  /// 表项同步移除，底层任务后续返回的结果被直接丢弃，不会污染同 key 的新请求。
  Future<V> run(
    K key,
    Future<V> Function() task, {
    CancelScope? cancelScope,
  }) {
    // 已取消的令牌不发起请求，也不占表项。
    if (cancelScope != null && cancelScope.isCancelled) {
      return Future<V>.error(RequestCancelledException(key), StackTrace.current);
    }

    final _InFlight<V>? existing = _inflight[key];
    if (existing != null && !existing.isCancelled) {
      return existing.future;
    }

    final _InFlight<V> entry = _InFlight<V>();
    _inflight[key] = entry;

    void onCancel() {
      entry.isCancelled = true;
      // 先摘表：后来者会看到“没有在途请求”而重新发起，不会复用被取消的结果。
      if (identical(_inflight[key], entry)) {
        _inflight.remove(key);
      }
      // Completer 只能完成一次，这里与 settle 回调里的 isCompleted 共同构成双保险。
      if (!entry.completer.isCompleted) {
        entry.completer.completeError(
          RequestCancelledException(key),
          StackTrace.current,
        );
      }
    }

    cancelScope?.addListener(onCancel);

    // Future.sync 保证 task 同步抛出也走 onError，从而一定执行到摘表逻辑。
    Future<V>.sync(task).then<void>(
      (V value) {
        cancelScope?.removeListener(onCancel);
        // 摘表必须在 complete 之前：complete 会同步唤醒 await 者，
        // 它若在回调里用同 key 重发，此时表里不能还有旧条目。
        if (identical(_inflight[key], entry)) {
          _inflight.remove(key);
        }
        if (entry.isCancelled || entry.completer.isCompleted) {
          return;
        }
        entry.completer.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        cancelScope?.removeListener(onCancel);
        if (identical(_inflight[key], entry)) {
          _inflight.remove(key);
        }
        if (entry.isCancelled || entry.completer.isCompleted) {
          return;
        }
        entry.completer.completeError(error, stackTrace);
      },
    );

    return entry.future;
  }
}

class _InFlight<V> {
  final Completer<V> completer = Completer<V>();
  bool isCancelled = false;

  Future<V> get future => completer.future;
}
