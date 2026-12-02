// file: lib/core/image/thumb_single_flight.dart

import 'dart:async';
import 'dart:collection';

/// 底层加载器：给一个 key，返回一次异步结果。本层不认识图片类型。
typedef ThumbLoader<T> = Future<T> Function(String key);

/// 取消钩子：引用计数归零时通知底层丢掉句柄。
typedef ThumbCanceller = void Function(String key);

/// 记账快照。恒等式：total == loads + joins + hits。
class SingleFlightStats {
  /// 真正调用 loader 的次数。
  final int loads;

  /// 命中在途任务、直接挂上去的次数。
  final int joins;

  /// 命中已完成缓存、直接返回结果的次数。
  final int hits;

  /// 失败的次数（等待者都拿到错误）。
  final int failures;

  /// 引用计数归零后真正取消的次数。
  final int cancels;

  const SingleFlightStats({
    this.loads = 0,
    this.joins = 0,
    this.hits = 0,
    this.failures = 0,
    this.cancels = 0,
  });

  /// 每次 acquire 恰好贡献 loads/joins/hits 中的一个，所以恒等式天然成立。
  int get total => loads + joins + hits;

  @override
  String toString() => 'SingleFlightStats(loads: $loads, joins: $joins, '
      'hits: $hits, failures: $failures, cancels: $cancels)';
}

/// 一次在途任务。用对象身份判断"还是不是当前这次"，避免 clear/重试后的旧回调串台。
class _Flight<T> {
  _Flight(this.key);

  final String key;
  final Completer<T> completer = Completer<T>();

  /// 引用计数归零过：结果不进缓存（取消了却缓存 = 语义错）。
  bool cancelled = false;

  /// 被 invalidate 作废：等待者照常拿结果，只是结果不进缓存。
  bool invalidated = false;
}

/// 同 key 在途只发一次 + 引用计数驱动的取消 + 可选 LRU 完成态缓存。
class ThumbSingleFlight<T> {
  ThumbSingleFlight({
    required ThumbLoader<T> load,
    ThumbCanceller? onCancel,
    int maxCacheEntries = 128,
  })  : _load = load,
        _onCancel = onCancel,
        _maxCacheEntries = maxCacheEntries;

  final ThumbLoader<T> _load;
  final ThumbCanceller? _onCancel;

  /// <= 0 表示关闭完成态缓存。关缓存 != 关合并：single-flight 不受影响。
  final int _maxCacheEntries;

  final HashMap<String, _Flight<T>> _inFlight = HashMap<String, _Flight<T>>();
  final HashMap<String, int> _refCounts = HashMap<String, int>();

  /// 插入序当 LRU：末尾最新，首个最旧。
  final LinkedHashMap<String, T> _cache = LinkedHashMap<String, T>();

  int _loads = 0;
  int _joins = 0;
  int _hits = 0;
  int _failures = 0;
  int _cancels = 0;
  int _ignoredReleases = 0;

  /// 申请一次；返回的 Future 一定是"这次申请对应的一次结果"。
  Future<T> acquire(String key) {
    _refCounts[key] = (_refCounts[key] ?? 0) + 1;

    if (_maxCacheEntries > 0 && _cache.containsKey(key)) {
      final T cached = _cache[key] as T;
      _cache.remove(key);
      _cache[key] = cached; // 移到队尾 = 最近使用
      _hits++;
      return Future<T>.value(cached);
    }

    final _Flight<T>? existing = _inFlight[key];
    if (existing != null) {
      _joins++;
      return existing.completer.future;
    }

    final _Flight<T> flight = _Flight<T>(key);
    _inFlight[key] = flight;
    _loads++;

    // loader 同步抛错也要收成 Future，否则异常会从 acquire 里漏出去。
    Future<T> raw;
    try {
      raw = _load(key);
    } catch (error, stack) {
      raw = Future<T>.error(error, stack);
    }

    raw.then<void>(
      (T value) => _settleSuccess(flight, value),
      onError: (Object error, StackTrace stack) =>
          _settleError(flight, error, stack),
    );

    return flight.completer.future;
  }

  /// 归还一次。归零时：在途 -> 取消；已完成 -> 什么都不做（缓存归 LRU 管）。
  void release(String key) {
    final int? current = _refCounts[key];
    if (current == null || current <= 0) {
      // 多归还只会掩盖泄漏，但抛异常会让 UI 崩，所以选择静默（只记账）。
      _ignoredReleases++;
      return;
    }

    final int next = current - 1;
    if (next > 0) {
      _refCounts[key] = next;
      return;
    }

    _refCounts.remove(key);

    final _Flight<T>? flight = _inFlight[key];
    if (flight != null && !flight.cancelled) {
      flight.cancelled = true;
      _cancels++;
      final ThumbCanceller? cancel = _onCancel;
      if (cancel != null) {
        cancel(key);
      }
    }
  }

  /// 强制作废：完成态清缓存；在途态打标记，结果回来时丢弃（等待者不该被作废打断）。
  void invalidate(String key) {
    _cache.remove(key);
    final _Flight<T>? flight = _inFlight[key];
    if (flight != null) {
      flight.invalidated = true;
    }
  }

  /// 在途 key 数。
  int get pendingCount => _inFlight.length;

  /// 测试用；未知 key 返回 0。
  int refCountOf(String key) => _refCounts[key] ?? 0;

  /// 完成态缓存条数。
  int get cacheSize => _cache.length;

  /// 完成态是否缓存了该 key。
  bool isCached(String key) => _cache.containsKey(key);

  /// 被静默忽略的多余 release 次数（泄漏/多归还的观察口）。
  int get ignoredReleases => _ignoredReleases;

  SingleFlightStats get stats => SingleFlightStats(
        loads: _loads,
        joins: _joins,
        hits: _hits,
        failures: _failures,
        cancels: _cancels,
      );

  /// 清空在途与缓存、计数归零；旧任务的回调靠身份比对被判定为过期，不再改任何状态。
  void clear() {
    _inFlight.clear();
    _cache.clear();
    _refCounts.clear();
  }

  void _settleSuccess(_Flight<T> flight, T value) {
    final bool current = identical(_inFlight[flight.key], flight);
    if (current) {
      _inFlight.remove(flight.key);
      // 取消过或作废过都不写缓存；但等待者仍要拿到结果。
      if (!flight.cancelled && !flight.invalidated && _maxCacheEntries > 0) {
        _writeCache(flight.key, value);
      }
    }
    if (!flight.completer.isCompleted) {
      flight.completer.complete(value);
    }
  }

  void _settleError(_Flight<T> flight, Object error, StackTrace stack) {
    final bool current = identical(_inFlight[flight.key], flight);
    if (current) {
      // 必须清掉在途记录，否则这个 key 永远重试不成功。
      _inFlight.remove(flight.key);
      _failures++;
    }
    if (!flight.completer.isCompleted) {
      // 同一个 Completer 的 future 被所有等待者共享，所以错误对象是同一个。
      flight.completer.completeError(error, stack);
    }
  }

  void _writeCache(String key, T value) {
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }
}
