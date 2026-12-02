// file: lib/core/cache/cache_entry.dart
import 'dart:convert';

/// 只依赖 dart:convert 的纯数据对象：一条缓存记录的不可变元数据。
class CacheEntry {
  final String key;
  final String path;
  final int sizeBytes;
  final DateTime createdAt;
  final DateTime lastAccessAt;
  final String? etag;

  const CacheEntry({
    required this.key,
    required this.path,
    required this.sizeBytes,
    required this.createdAt,
    required this.lastAccessAt,
    this.etag,
  });

  /// [etagSet] 用来区分「不改 etag」和「把 etag 清成 null」。
  CacheEntry copyWith({
    String? key,
    String? path,
    int? sizeBytes,
    DateTime? createdAt,
    DateTime? lastAccessAt,
    String? etag,
    bool etagSet = false,
  }) {
    return CacheEntry(
      key: key ?? this.key,
      path: path ?? this.path,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      createdAt: createdAt ?? this.createdAt,
      lastAccessAt: lastAccessAt ?? this.lastAccessAt,
      etag: etagSet ? etag : this.etag,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'key': key,
        'path': path,
        'sizeBytes': sizeBytes,
        'createdAt': createdAt.toIso8601String(),
        'lastAccessAt': lastAccessAt.toIso8601String(),
        'etag': etag,
      };

  /// 旧版本索引的字段可能缺失、类型错乱；能救就救，救不了返回 null。
  static CacheEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = _stringKeyMap(raw);
    final key = _nonEmptyString(map['key']);
    final path = _nonEmptyString(map['path']);
    if (key == null || path == null) return null;

    final size = _asInt(map['sizeBytes'], fallback: 0);
    final created = _asDate(map['createdAt']) ?? DateTime.fromMicrosecondsSinceEpoch(0);
    final accessed = _asDate(map['lastAccessAt']) ?? created;

    return CacheEntry(
      key: key,
      path: path,
      sizeBytes: size < 0 ? 0 : size,
      createdAt: created,
      lastAccessAt: accessed,
      etag: _asString(map['etag']),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is CacheEntry &&
        other.key == key &&
        other.path == path &&
        other.sizeBytes == sizeBytes &&
        other.createdAt == createdAt &&
        other.lastAccessAt == lastAccessAt &&
        other.etag == etag;
  }

  @override
  int get hashCode => Object.hash(
        key,
        path,
        sizeBytes,
        createdAt,
        lastAccessAt,
        etag,
      );

  @override
  String toString() => 'CacheEntry(key: $key, path: $path, sizeBytes: $sizeBytes, '
      'createdAt: $createdAt, lastAccessAt: $lastAccessAt, etag: $etag)';
}

/// 索引的内存表示。磁盘 IO 不在这一层，测试可直接 new 一个空索引注入。
class CacheIndex {
  final Map<String, CacheEntry> _entries = <String, CacheEntry>{};

  CacheIndex();

  int get length => _entries.length;
  bool get isEmpty => _entries.isEmpty;

  void add(CacheEntry entry) => _entries[entry.key] = entry;

  CacheEntry? remove(String key) => _entries.remove(key);

  /// 命中时刷新访问时间；不存在的 key 静默忽略。
  void touch(String key, DateTime now) {
    final current = _entries[key];
    if (current == null) return;
    _entries[key] = current.copyWith(lastAccessAt: now);
  }

  int get totalBytes {
    var total = 0;
    for (final entry in _entries.values) {
      total += entry.sizeBytes;
    }
    return total;
  }

  CacheEntry? byKey(String key) => _entries[key];

  List<CacheEntry> get entries =>
      List<CacheEntry>.unmodifiable(_entries.values.toList());

  /// LRU 候选：lastAccessAt 升序，同时间用 key 保证结果稳定可测。
  List<CacheEntry> oldestFirst() {
    final list = _entries.values.toList();
    list.sort((CacheEntry a, CacheEntry b) {
      final byTime = a.lastAccessAt.compareTo(b.lastAccessAt);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });
    return list;
  }

  String toJsonString() => jsonEncode(<String, dynamic>{
        'version': 1,
        'entries': _entries.values
            .map((CacheEntry entry) => entry.toJson())
            .toList(growable: false),
      });

  /// 任何解析失败（含 jsonDecode 抛错、顶层不是 Map、entries 不是 List）
  /// 都返回空索引，绝不把异常抛给调用方。
  static CacheIndex fromJsonString(String source) {
    final index = CacheIndex();
    try {
      final decoded = jsonDecode(source);
      if (decoded is! Map) return index;
      final rawEntries = _stringKeyMap(decoded)['entries'];
      if (rawEntries is! List) return index;
      for (final Object? raw in rawEntries) {
        final entry = CacheEntry.fromJson(raw);
        if (entry != null) index.add(entry);
      }
    } on Object {
      return CacheIndex();
    }
    return index;
  }
}

Map<String, dynamic> _stringKeyMap(Map<dynamic, dynamic> map) {
  final result = <String, dynamic>{};
  for (final dynamic key in map.keys) {
    if (key is String) result[key] = map[key];
  }
  return result;
}

String? _nonEmptyString(Object? value) {
  if (value is! String || value.isEmpty) return null;
  return value;
}

String? _asString(Object? value) => value is String ? value : null;

int _asInt(Object? value, {required int fallback}) {
  if (value is int) return value;
  if (value is double) {
    if (!value.isFinite) return fallback;
    return value.round();
  }
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

DateTime? _asDate(Object? value) {
  if (value is String) return DateTime.tryParse(value);
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
  return null;
}
