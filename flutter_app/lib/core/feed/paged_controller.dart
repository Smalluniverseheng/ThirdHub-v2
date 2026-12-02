// file: lib/core/feed/paged_controller.dart
import 'dart:async';

/// 双向分页游标：`before` 向上翻（更旧），`after` 向下翻（更新）。
///
/// 不可变；`==` / `hashCode` 按字段值实现，可直接用于比较与 Map key。
class PageCursor {
  const PageCursor({this.before, this.after});

  final String? before;
  final String? after;

  /// 首页游标（两个方向都不带位置）。
  static const PageCursor empty = PageCursor();

  bool get isEmpty => before == null && after == null;

  PageCursor copyWith({String? before, String? after}) =>
      PageCursor(before: before ?? this.before, after: after ?? this.after);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PageCursor && other.before == before && other.after == after;

  @override
  int get hashCode => Object.hash(before, after);

  @override
  String toString() => 'PageCursor(before: $before, after: $after)';
}

/// 单页返回结果。
class PageResult<T> {
  const PageResult({
    required this.items,
    this.next = PageCursor.empty,
    this.hasMore = true,
  });

  final List<T> items;

  /// 下一页应当携带的游标（由服务端返回，不在这里推算）。
  final PageCursor next;

  /// 是否还有下一页。
  final bool hasMore;

  @override
  String toString() =>
      'PageResult(items: ${items.length}, next: $next, hasMore: $hasMore)';
}

/// 列表状态机。`idle` 同时表示"首屏完成且还有更多"与"未开始"。
enum PagedStatus { idle, loadingFirst, loadingMore, error, end }

const Duration kMinBackoff = Duration(milliseconds: 400);
const Duration kMaxBackoff = Duration(seconds: 8);

/// `min(8s, 400ms * 2^(failures-1))`；用循环翻倍而不是位运算，避免大失败次数下整型溢出。
Duration computeBackoff(int failures) {
  if (failures <= 0) {
    return Duration.zero;
  }
  var delay = kMinBackoff;
  for (var i = 1; i < failures; i++) {
    delay *= 2;
    if (delay >= kMaxBackoff) {
      return kMaxBackoff;
    }
  }
  return delay;
}

/// 对外快照：不可变，供 `StreamBuilder` / `ChangeNotifier` 直接消费。
class PagedSnapshot<T> {
  const PagedSnapshot({
    required this.items,
    required this.status,
    this.hasMore = true,
    this.lastError,
  });

  final List<T> items;
  final PagedStatus status;
  final bool hasMore;
  final Object? lastError;

  bool get isEmpty => items.isEmpty;
  bool get isFirstLoading => status == PagedStatus.loadingFirst;
  bool get isLoadingMore => status == PagedStatus.loadingMore;
  bool get hasError => status == PagedStatus.error;
  bool get isEnd => status == PagedStatus.end;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! PagedSnapshot<T>) {
      return false;
    }
    if (other.status != status ||
        other.hasMore != hasMore ||
        other.lastError != lastError ||
        other.items.length != items.length) {
      return false;
    }
    for (var i = 0; i < items.length; i++) {
      if (!identical(other.items[i], items[i])) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(Object.hashAll(items), status, hasMore, lastError);

  @override
  String toString() =>
      'PagedSnapshot(items: ${items.length}, status: $status, hasMore: $hasMore)';
}

/// 单个列表的翻页控制器：代际号防覆盖、幂等翻页、游标去重、指数退避、dispose 取消。
///
/// 去重键选择 `itemKey`（而非 `isSame`）：`Set<String>` 是 O(1) 校验，
/// 乐观插入与 refresh 合并都只需一次查表；两两比较的 `isSame` 会让去重退化成 O(n²) 且无法建索引。
class PagedController<T> {
  PagedController({
    required Future<PageResult<T>> Function(PageCursor cursor, int limit) fetch,
    required String Function(T item) itemKey,
    int pageSize = 20,
    void Function(String message)? log,
    Future<void> Function(Duration duration)? sleep,
  })  : assert(pageSize > 0, 'pageSize 必须为正数'),
        _fetch = fetch,
        _itemKey = itemKey,
        _pageSize = pageSize,
        _log = log,
        _sleep = sleep ?? _defaultSleep;

  static Future<void> _defaultSleep(Duration duration) =>
      Future<void>.delayed(duration);

  final Future<PageResult<T>> Function(PageCursor cursor, int limit) _fetch;
  final String Function(T item) _itemKey;
  final int _pageSize;
  final void Function(String message)? _log;
  final Future<void> Function(Duration duration) _sleep;

  final StreamController<PagedSnapshot<T>> _out =
      StreamController<PagedSnapshot<T>>.broadcast();

  List<T> _items = <T>[];
  final Set<String> _keys = <String>{};
  PageCursor _cursor = PageCursor.empty;
  PagedStatus _status = PagedStatus.idle;
  Object? _lastError;
  bool _hasMore = true;
  bool _hasLoadedFirst = false;
  bool _firstLoadInFlight = false;
  bool _loadingMore = false;
  bool _backoffInFlight = false;
  bool _disposed = false;
  int _generation = 0;
  int _failures = 0;
  Duration _lastBackoff = Duration.zero;
  PagedSnapshot<T>? _lastPublished;

  List<T> get items => List<T>.unmodifiable(_items);
  PagedStatus get status => _status;
  Object? get lastError => _lastError;
  bool get hasMore => _hasMore;
  bool get isDisposed => _disposed;
  bool get isLoading => _status == PagedStatus.loadingFirst || _status == PagedStatus.loadingMore;

  /// 最近一次失败计算出的退避时长（未失败过为 [Duration.zero]），UI 可用来提示"请稍后再试"。
  Duration get lastBackoff => _lastBackoff;

  Stream<PagedSnapshot<T>> get stream => _out.stream;

  PagedSnapshot<T> get snapshot => PagedSnapshot<T>(
        items: List<T>.unmodifiable(_items),
        status: _status,
        hasMore: _hasMore,
        lastError: _lastError,
      );

  /// 首屏 / 重置加载：清空列表与游标，代际号 +1，旧代际的返回一律丢弃。
  Future<void> loadFirst() async {
    if (_disposed) {
      return;
    }
    final int gen = ++_generation;
    _firstLoadInFlight = true;
    _loadingMore = false;
    _backoffInFlight = false;
    _items = <T>[];
    _keys.clear();
    _cursor = PageCursor.empty;
    _hasMore = true;
    _failures = 0;
    _lastError = null;
    _status = PagedStatus.loadingFirst;
    _publish();
    _logLine('loadFirst start gen=$gen');
    try {
      final PageResult<T> page = await _fetch(PageCursor.empty, _pageSize);
      if (_disposed || gen != _generation) {
        _logLine('loadFirst stale gen=$gen');
        return;
      }
      _appendDeduped(page.items);
      _cursor = page.next;
      _hasMore = page.hasMore;
      _hasLoadedFirst = true;
      _lastError = null;
      _status = page.hasMore ? PagedStatus.idle : PagedStatus.end;
      _logLine('loadFirst ok gen=$gen items=${_items.length}');
    } catch (error) {
      if (_disposed || gen != _generation) {
        _logLine('loadFirst error but stale gen=$gen');
        return;
      }
      _lastError = error;
      _status = PagedStatus.error;
      _logLine('loadFirst failed gen=$gen error=$error');
    } finally {
      if (!_disposed && gen == _generation) {
        _firstLoadInFlight = false;
        _publish();
      }
    }
  }

  /// 拉下一页。`loadingMore` / `!hasMore` / 首屏在途 / 退避窗口中：直接返回，不发请求。
  Future<void> loadMore() async {
    if (_disposed) {
      return;
    }
    if (_firstLoadInFlight || _status == PagedStatus.loadingFirst) {
      return;
    }
    if (_loadingMore || _backoffInFlight || !_hasMore) {
      return;
    }
    if (!_hasLoadedFirst) {
      // 还没首屏时把 loadMore 折叠成首屏加载，避免"空游标 + 空列表"的非法请求。
      return loadFirst();
    }
    final int gen = _generation;
    _loadingMore = true;
    _status = PagedStatus.loadingMore;
    _publish();
    _logLine('loadMore start cursor=$_cursor');
    try {
      final PageResult<T> page = await _fetch(_cursor, _pageSize);
      if (_disposed || gen != _generation) {
        _logLine('loadMore stale cursor=$_cursor');
        return;
      }
      final int added = _appendDeduped(page.items);
      _cursor = page.next;
      _hasMore = page.hasMore;
      _failures = 0;
      _lastBackoff = Duration.zero;
      _lastError = null;
      _status = page.hasMore ? PagedStatus.idle : PagedStatus.end;
      _logLine('loadMore ok added=$added total=${_items.length}');
    } catch (error) {
      if (_disposed || gen != _generation) {
        _logLine('loadMore error but stale');
        return;
      }
      _failures += 1;
      _lastBackoff = computeBackoff(_failures);
      _lastError = error;
      _status = PagedStatus.error;
      // 先把错误态推出去，再进入退避窗口，UI 能立刻看到重试入口而不是卡在 loadingMore。
      _publish();
      _backoffInFlight = true;
      _logLine('loadMore failed times=$_failures backoff=${_lastBackoff.inMilliseconds}ms');
      await _sleep(_lastBackoff);
      _backoffInFlight = false;
    } finally {
      if (!_disposed && gen == _generation) {
        _loadingMore = false;
        _publish();
      }
    }
  }

  /// 下拉刷新：保留已加载的老项，重新拉第一页后按 itemKey 去重合并，老项沉到尾部。
  Future<void> refresh() async {
    if (_disposed || _firstLoadInFlight) {
      return;
    }
    final int gen = ++_generation;
    _firstLoadInFlight = true;
    final List<T> keep = List<T>.of(_items);
    _status = PagedStatus.loadingFirst;
    _lastError = null;
    _publish();
    _logLine('refresh start gen=$gen keep=${keep.length}');
    try {
      final PageResult<T> page = await _fetch(PageCursor.empty, _pageSize);
      if (_disposed || gen != _generation) {
        _logLine('refresh stale gen=$gen');
        return;
      }
      final List<T> merged = <T>[];
      final Set<String> seen = <String>{};
      for (final T item in page.items) {
        if (seen.add(_itemKey(item))) {
          merged.add(item);
        }
      }
      for (final T item in keep) {
        if (seen.add(_itemKey(item))) {
          merged.add(item);
        }
      }
      _items = merged;
      _keys
        ..clear()
        ..addAll(seen);
      _cursor = page.next;
      _hasMore = page.hasMore;
      _hasLoadedFirst = true;
      _failures = 0;
      _lastBackoff = Duration.zero;
      _status = page.hasMore ? PagedStatus.idle : PagedStatus.end;
      _logLine('refresh ok total=${_items.length}');
    } catch (error) {
      if (_disposed || gen != _generation) {
        _logLine('refresh error but stale gen=$gen');
        return;
      }
      _lastError = error;
      _status = PagedStatus.error;
      _logLine('refresh failed gen=$gen error=$error');
    } finally {
      if (!_disposed && gen == _generation) {
        _firstLoadInFlight = false;
        _publish();
      }
    }
  }

  /// 本地乐观插入（置顶），命中已有 itemKey 时忽略；不发网络请求。
  void addOptimistic(T item) {
    if (_disposed) {
      return;
    }
    if (!_keys.add(_itemKey(item))) {
      return;
    }
    _items.insert(0, item);
    _publish();
  }

  /// 本地删除，不发网络请求。
  void removeWhere(bool Function(T item) test) {
    if (_disposed) {
      return;
    }
    final List<T> next = <T>[];
    var removed = false;
    for (final T item in _items) {
      if (test(item)) {
        _keys.remove(_itemKey(item));
        removed = true;
      } else {
        next.add(item);
      }
    }
    if (!removed) {
      return;
    }
    _items = next;
    _publish();
  }

  /// 之后所有在途结果（成功/失败）都被静默丢弃，不再写状态、不再推流。
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _generation += 1;
    unawaited(_out.close());
  }

  int _appendDeduped(Iterable<T> incoming) {
    var added = 0;
    for (final T item in incoming) {
      if (_keys.add(_itemKey(item))) {
        _items.add(item);
        added += 1;
      }
    }
    return added;
  }

  void _publish() {
    if (_disposed) {
      return;
    }
    final PagedSnapshot<T> next = snapshot;
    final PagedSnapshot<T>? prev = _lastPublished;
    if (prev != null && _sameSnapshot(prev, next)) {
      return;
    }
    _lastPublished = next;
    if (!_out.isClosed) {
      _out.add(next);
    }
  }

  bool _sameSnapshot(PagedSnapshot<T> a, PagedSnapshot<T> b) {
    if (a.status != b.status ||
        a.hasMore != b.hasMore ||
        a.lastError != b.lastError ||
        a.items.length != b.items.length) {
      return false;
    }
    for (var i = 0; i < a.items.length; i++) {
      if (_itemKey(a.items[i]) != _itemKey(b.items[i])) {
        return false;
      }
    }
    return true;
  }

  void _logLine(String message) {
    final void Function(String message)? sink = _log;
    if (sink != null) {
      sink(message);
    }
  }
}
