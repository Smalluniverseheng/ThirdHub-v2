// file: lib/core/cache/disk_cache.dart
import 'atomic_writer.dart';
import 'cache_entry.dart';

/// 轻量校验：FNV-1a 32bit + 长度，只用 dart:core 的 int 运算，不引 crypto。
/// 选 32bit 是为了让所有中间值都稳稳落在 64 位有符号 int 范围内。
class CacheChecksum {
  const CacheChecksum._();

  static int fnv1a(List<int> bytes) {
    var hash = 0x811c9dc5;
    const int prime = 0x01000193;
    const int mask = 0xffffffff;
    for (final int byte in bytes) {
      hash ^= byte & 0xff;
      hash = (hash * prime) & mask;
    }
    return hash;
  }

  /// 长度也编进 tag，旧索引缺 etag 时会自然被判为 miss 并自愈。
  static String tag(List<int> bytes) =>
      'fnv1a:${fnv1a(bytes).toRadixString(16)}:${bytes.length}';
}

/// UI 用的统计快照。
class CacheStats {
  final int hit;
  final int miss;
  final int evicted;
  final int bytes;

  const CacheStats({
    required this.hit,
    required this.miss,
    required this.evicted,
    required this.bytes,
  });

  @override
  bool operator ==(Object other) =>
      other is CacheStats &&
      other.hit == hit &&
      other.miss == miss &&
      other.evicted == evicted &&
      other.bytes == bytes;

  @override
  int get hashCode => Object.hash(hit, miss, evicted, bytes);

  @override
  String toString() =>
      'CacheStats(hit: $hit, miss: $miss, evicted: $evicted, bytes: $bytes)';
}

/// 统一落盘层：并发去重、命中校验自愈、LRU 淘汰、pin 保护。
class DiskCache {
  final int _maxBytes;
  final int _maxEntries;
  final ByteSink _sink;
  final DateTime Function() _clock;
  final CacheIndex _index;
  final AtomicWriter _writer;

  /// key -> 正在进行的 put。用 identical 防护，避免清理掉后到的 Future。
  final Map<String, Future<void>> _inFlight = <String, Future<void>>{};
  final Map<String, int> _pins = <String, int>{};

  int _hits = 0;
  int _misses = 0;
  int _evictions = 0;

  DiskCache(
    int maxBytes,
    int maxEntries,
    ByteSink sink,
    DateTime Function() clock, {
    CacheIndex? index,
  })  : _maxBytes = maxBytes < 0 ? 0 : maxBytes,
        _maxEntries = maxEntries < 0 ? 0 : maxEntries,
        _sink = sink,
        _clock = clock,
        _index = index ?? CacheIndex(),
        _writer = AtomicWriter(sink);

  CacheIndex get index => _index;

  CacheStats get stats => CacheStats(
        hit: _hits,
        miss: _misses,
        evicted: _evictions,
        bytes: _index.totalBytes,
      );

  /// 引用计数：get 内部也会临时 pin，确保淘汰不会删掉正在读的 key。
  void pin(String key) => _pins[key] = (_pins[key] ?? 0) + 1;

  void unpin(String key) {
    final count = _pins[key] ?? 0;
    if (count <= 1) {
      _pins.remove(key);
    } else {
      _pins[key] = count - 1;
    }
  }

  bool _isPinned(String key) => (_pins[key] ?? 0) > 0;

  /// 同一个 key 的并发调用共享同一个 Future，落盘只发生一次。
  Future<void> put(String key, List<int> bytes) {
    final running = _inFlight[key];
    if (running != null) return running;

    final future = _doPut(key, bytes);
    _inFlight[key] = future;
    // then 的 error 回调消费错误，防止 whenComplete 派生出未处理的异常。
    future
        .then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    )
        .whenComplete(() {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    });
    return future;
  }

  Future<void> _doPut(String key, List<int> bytes) async {
    final tag = CacheChecksum.tag(bytes);
    final DateTime now = _clock();
    final entry = await _writer.cacheFile(
      key,
      bytes,
      now: now,
      etag: tag,
    );
    _index.add(entry);
    await _enforceLimits();
  }

  /// 命中则 touch；文件丢失/尺寸不符/哈希不符一律 miss 并自愈删除。
  Future<List<int>?> get(String key) async {
    final entry = _index.byKey(key);
    if (entry == null) {
      _misses++;
      return null;
    }

    pin(key);
    try {
      final List<int>? bytes = await _sink.read(key);
      if (bytes == null) {
        _index.remove(key);
        _misses++;
        return null;
      }
      if (bytes.length != entry.sizeBytes ||
          entry.etag == null ||
          CacheChecksum.tag(bytes) != entry.etag) {
        await _sink.remove(key);
        _index.remove(key);
        _misses++;
        return null;
      }
      _index.touch(key, _clock());
      _hits++;
      return bytes;
    } finally {
      unpin(key);
    }
  }

  /// 主动删除：索引先移除，磁盘删除失败也不崩，下次 get 会再自愈。
  Future<bool> evict(String key) async {
    final removed = _index.remove(key);
    try {
      await _sink.remove(key);
    } on Object {
      // 磁盘侧残留不影响正确性，索引已一致。
    }
    if (removed != null) _evictions++;
    return removed != null;
  }

  /// 超 maxBytes 或 maxEntries 时按 LRU 淘汰；至少保留 1 项，pin 住的不淘汰。
  Future<void> _enforceLimits() async {
    while (_index.length > 1) {
      final bytesOverflow = _index.totalBytes > _maxBytes;
      final countOverflow = _index.length > _maxEntries;
      if (!bytesOverflow && !countOverflow) return;

      CacheEntry? victim;
      for (final CacheEntry candidate in _index.oldestFirst()) {
        if (!_isPinned(candidate.key)) {
          victim = candidate;
          break;
        }
      }
      if (victim == null) return; // 剩下的全被 pin 住，只能暂时超限。

      _index.remove(victim.key);
      try {
        await _sink.remove(victim.key);
      } on Object {
        // 索引已经移除；若磁盘删除失败，get 侧不会重新信任这条索引。
      }
      _evictions++;
    }
  }
}
