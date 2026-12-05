// file: lib/core/storage/index_store.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 索引条目。字段全部 final，返回给外部前一律使用不可变 List 包装。
class IndexEntry {
  const IndexEntry({
    required this.key,
    required this.fileName,
    required this.bytes,
    required this.lastAccessMs,
  });

  final String key;
  final String fileName;
  final int bytes;
  final int lastAccessMs;

  @override
  bool operator ==(Object other) =>
      other is IndexEntry &&
      other.key == key &&
      other.fileName == fileName &&
      other.bytes == bytes &&
      other.lastAccessMs == lastAccessMs;

  @override
  int get hashCode => Object.hash(key, fileName, bytes, lastAccessMs);

  @override
  String toString() =>
      'IndexEntry(key: $key, fileName: $fileName, bytes: $bytes, lastAccessMs: $lastAccessMs)';
}

/// 一次写入的结果。reason: '' / 'rename-failed' / 'verify-failed' / 'io-error'。
class IndexWriteOutcome {
  const IndexWriteOutcome({
    required this.ok,
    required this.reason,
    required this.bytes,
    required this.elapsedMs,
  });

  final bool ok;
  final String reason;
  final int bytes;
  final int elapsedMs;

  @override
  String toString() =>
      'IndexWriteOutcome(ok: $ok, reason: $reason, bytes: $bytes, elapsedMs: $elapsedMs)';
}

/// 读取结果。reason: '' / 'missing' / 'empty' / 'bad-hash' / 'not-json' / 'bad-shape'。
class IndexLoadResult {
  const IndexLoadResult({
    required this.entries,
    required this.reason,
    required this.droppedEntries,
    required this.version,
  });

  final List<IndexEntry> entries;
  final String reason;
  final int droppedEntries;
  final int version;
}

/// 对账报告。对账是纯计算，不写盘、不删文件。
class ReconcileReport {
  const ReconcileReport({
    required this.kept,
    required this.removedMissing,
    required this.adoptedOrphans,
    required this.orphans,
    required this.totalBytesAfter,
  });

  final List<IndexEntry> kept;
  final int removedMissing;
  final int adoptedOrphans;
  final List<String> orphans;
  final int totalBytesAfter;
}

class _ParsedIndex {
  const _ParsedIndex._({
    required this.reason,
    required this.entries,
    required this.droppedEntries,
    required this.version,
  });

  final String reason;
  final List<IndexEntry> entries;
  final int droppedEntries;
  final int version;

  static _ParsedIndex bad(String reason, int version) {
    return _ParsedIndex._(
      reason: reason,
      entries: const <IndexEntry>[],
      droppedEntries: 0,
      version: version,
    );
  }

  static _ParsedIndex ok(List<IndexEntry> entries, int version, int dropped) {
    return _ParsedIndex._(
      reason: '',
      entries: entries,
      droppedEntries: dropped,
      version: version,
    );
  }
}

/// 磁盘索引：原子写、启动对账、坏索引自愈。
///
/// 所有对外方法永不抛异常；失败时返回带 reason 的降级结果。
/// 时间一律由 nowMs 注入，不读取任何系统时钟。
class IndexStore {
  IndexStore({
    required this.path,
    this.deleteBadOnLoad = true,
    void Function(String tmpPath)? tmpMutator,
  }) : _tmpMutator = tmpMutator;

  final String path;
  final bool deleteBadOnLoad;

  /// 仅用于测试：在 close 之后、读回校验之前改写 tmp，用于证明校验发生在 rename 之前。
  final void Function(String tmpPath)? _tmpMutator;

  Future<IndexWriteOutcome>? _inFlight;
  int _totalWrites = 0;
  int _serializedWrites = 0;
  int _joinedWrites = 0;
  bool _disposed = false;

  int get totalWrites => _totalWrites;
  int get serializedWrites => _serializedWrites;
  int get joinedWrites => _joinedWrites;

  bool isWriting() => _inFlight != null;

  /// 写入索引。同一 target 的并发调用合并到同一个 Future 与同一个结果对象。
  Future<IndexWriteOutcome> save(List<IndexEntry> entries, {required int nowMs}) {
    _totalWrites++;
    if (_disposed) {
      _serializedWrites++;
      return Future<IndexWriteOutcome>.value(
        const IndexWriteOutcome(ok: false, reason: 'io-error', bytes: 0, elapsedMs: 0),
      );
    }
    final Future<IndexWriteOutcome>? active = _inFlight;
    if (active != null) {
      _joinedWrites++;
      return active;
    }
    _serializedWrites++;
    final Future<IndexWriteOutcome> writeFuture = _performSave(entries, nowMs);
    _inFlight = writeFuture;
    return _finishWrite(writeFuture);
  }

  Future<IndexWriteOutcome> _finishWrite(Future<IndexWriteOutcome> writeFuture) async {
    try {
      return await writeFuture;
    } finally {
      if (identical(_inFlight, writeFuture)) {
        _inFlight = null;
      }
    }
  }

  Future<IndexWriteOutcome> _performSave(List<IndexEntry> entries, int nowMs) async {
    final String tmpPath = '$path.tmp';
    try {
      // 按 key 升序序列化，保证相同内容产出相同字节。
      final List<IndexEntry> sorted = List<IndexEntry>.from(entries)
        ..sort((IndexEntry a, IndexEntry b) => a.key.compareTo(b.key));

      final List<Map<String, Object>> encoded = <Map<String, Object>>[];
      for (final IndexEntry e in sorted) {
        encoded.add(<String, Object>{
          'key': e.key,
          'fileName': e.fileName,
          'bytes': e.bytes,
          'lastAccessMs': e.lastAccessMs,
        });
      }
      final String body = jsonEncode(<String, Object>{
        'v': 1,
        'entries': encoded,
      });
      final String payload = '$body\n#${fnv1a64Hex(body)}\n';
      final List<int> outBytes = utf8.encode(payload);

      // 顺序固定：写 tmp -> flush -> close -> 读回校验 -> rename。
      try {
        final File tmp = File(tmpPath);
        final RandomAccessFile raf = await tmp.open(mode: FileMode.write);
        try {
          await raf.writeFrom(outBytes);
          await raf.flush();
        } finally {
          await raf.close();
        }
      } on Object catch (_) {
        _deleteQuietly(tmpPath);
        return const IndexWriteOutcome(ok: false, reason: 'io-error', bytes: 0, elapsedMs: 0);
      }

      try {
        _tmpMutator?.call(tmpPath);
      } on Object catch (_) {
        // 注入钩子失败不影响流程，读回校验会给出最终结论。
      }

      String readBack;
      try {
        readBack = await File(tmpPath).readAsString();
      } on Object catch (_) {
        _deleteQuietly(tmpPath);
        return const IndexWriteOutcome(ok: false, reason: 'verify-failed', bytes: 0, elapsedMs: 0);
      }
      if (!_checksumMatches(readBack) || readBack != payload) {
        _deleteQuietly(tmpPath);
        return const IndexWriteOutcome(ok: false, reason: 'verify-failed', bytes: 0, elapsedMs: 0);
      }

      try {
        await File(tmpPath).rename(path);
      } on Object catch (_) {
        _deleteQuietly(tmpPath);
        return const IndexWriteOutcome(ok: false, reason: 'rename-failed', bytes: 0, elapsedMs: 0);
      }
      return IndexWriteOutcome(ok: true, reason: '', bytes: outBytes.length, elapsedMs: 0);
    } on Object catch (_) {
      _deleteQuietly(tmpPath);
      return const IndexWriteOutcome(ok: false, reason: 'io-error', bytes: 0, elapsedMs: 0);
    }
  }

  /// 读取索引并做五路归因。坏文件按 reason 与开关决定是否删除。
  Future<IndexLoadResult> load({required int nowMs}) async {
    try {
      final File file = File(path);
      if (!await file.exists()) {
        return const IndexLoadResult(
          entries: <IndexEntry>[],
          reason: 'missing',
          droppedEntries: 0,
          version: 0,
        );
      }
      String content;
      try {
        content = await file.readAsString();
      } on Object catch (_) {
        return const IndexLoadResult(
          entries: <IndexEntry>[],
          reason: 'missing',
          droppedEntries: 0,
          version: 0,
        );
      }
      if (content.trim().isEmpty) {
        return const IndexLoadResult(
          entries: <IndexEntry>[],
          reason: 'empty',
          droppedEntries: 0,
          version: 0,
        );
      }
      final _ParsedIndex parsed = _parseIndex(content);
      if (parsed.reason == 'bad-hash' || parsed.reason == 'not-json') {
        if (deleteBadOnLoad) {
          _deleteQuietly(path);
        }
        return IndexLoadResult(
          entries: const <IndexEntry>[],
          reason: parsed.reason,
          droppedEntries: 0,
          version: parsed.version,
        );
      }
      return IndexLoadResult(
        entries: parsed.entries,
        reason: parsed.reason,
        droppedEntries: parsed.droppedEntries,
        version: parsed.version,
      );
    } on Object catch (_) {
      return const IndexLoadResult(
        entries: <IndexEntry>[],
        reason: 'missing',
        droppedEntries: 0,
        version: 0,
      );
    }
  }

  _ParsedIndex _parseIndex(String content) {
    final int firstNl = content.indexOf('\n');
    if (firstNl < 0) {
      return _ParsedIndex.bad('bad-hash', 0);
    }
    final String body = content.substring(0, firstNl);
    final String rest = content.substring(firstNl + 1);
    if (!rest.startsWith('#')) {
      return _ParsedIndex.bad('bad-hash', 0);
    }
    final String tail = rest.substring(1);
    final int secondNl = tail.indexOf('\n');
    final String digest = secondNl < 0 ? tail : tail.substring(0, secondNl);
    if (digest.length != 16 || fnv1a64Hex(body) != digest) {
      return _ParsedIndex.bad('bad-hash', 0);
    }

    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on Object catch (_) {
      return _ParsedIndex.bad('not-json', 0);
    }
    if (decoded is! Map<dynamic, dynamic>) {
      return _ParsedIndex.bad('bad-shape', 0);
    }
    final Map<dynamic, dynamic> map = decoded;

    // v 缺失或非整数一律按 v1 处理；v > 1 视为未来版本，不删。
    final Object? rawVersion = map['v'];
    int version = 1;
    if (rawVersion is int) {
      version = rawVersion;
    }
    if (version > 1) {
      return _ParsedIndex.bad('bad-shape', version);
    }

    final Object? rawEntries = map['entries'];
    if (rawEntries is! List<dynamic>) {
      return _ParsedIndex.bad('bad-shape', version);
    }
    final List<IndexEntry> entries = <IndexEntry>[];
    int dropped = 0;
    for (final Object? item in rawEntries) {
      final IndexEntry? entry = _entryFromJson(item);
      if (entry == null) {
        dropped++;
      } else {
        entries.add(entry);
      }
    }
    entries.sort((IndexEntry a, IndexEntry b) => a.key.compareTo(b.key));
    return _ParsedIndex.ok(List<IndexEntry>.unmodifiable(entries), version, dropped);
  }

  IndexEntry? _entryFromJson(Object? raw) {
    if (raw is! Map<dynamic, dynamic>) {
      return null;
    }
    final Object? key = raw['key'];
    final Object? fileName = raw['fileName'];
    final Object? bytes = raw['bytes'];
    final Object? last = raw['lastAccessMs'];
    if (key is! String || fileName is! String || bytes is! int || last is! int) {
      return null;
    }
    return IndexEntry(
      key: key,
      fileName: fileName,
      bytes: bytes,
      lastAccessMs: last,
    );
  }

  bool _checksumMatches(String payload) {
    final int firstNl = payload.indexOf('\n');
    if (firstNl < 0) {
      return false;
    }
    final String body = payload.substring(0, firstNl);
    final String rest = payload.substring(firstNl + 1);
    if (!rest.startsWith('#')) {
      return false;
    }
    final String tail = rest.substring(1);
    final int secondNl = tail.indexOf('\n');
    final String digest = secondNl < 0 ? tail : tail.substring(0, secondNl);
    if (digest.length != 16) {
      return false;
    }
    return fnv1a64Hex(body) == digest;
  }

  /// 启动对账：只产出报告，不写盘、不删除任何磁盘文件。
  Future<ReconcileReport> reconcile({
    required List<IndexEntry> indexed,
    required Set<String> filesOnDisk,
    required int nowMs,
  }) {
    final List<IndexEntry> kept = <IndexEntry>[];
    final Set<String> indexedNames = <String>{};
    int removedMissing = 0;
    int totalBytesAfter = 0;
    for (final IndexEntry e in indexed) {
      if (!filesOnDisk.contains(e.fileName)) {
        removedMissing++;
        continue;
      }
      kept.add(e);
      indexedNames.add(e.fileName);
      totalBytesAfter += e.bytes < 0 ? 0 : e.bytes;
    }

    final List<String> orphans = <String>[];
    for (final String fileName in filesOnDisk) {
      if (!indexedNames.contains(fileName)) {
        orphans.add(fileName);
      }
    }
    orphans.sort();

    return Future<ReconcileReport>.value(
      ReconcileReport(
        kept: List<IndexEntry>.unmodifiable(kept),
        removedMissing: removedMissing,
        adoptedOrphans: orphans.length,
        orphans: List<String>.unmodifiable(orphans),
        totalBytesAfter: totalBytesAfter,
      ),
    );
  }

  /// 坏索引自愈：按文件名反推 key 重建索引并落盘，失败文件逐个跳过。
  Future<int> emergencyRebuild({
    required Set<String> filesOnDisk,
    required String Function(String fileName) keyOf,
    required int Function(String fileName) bytesOf,
    required int nowMs,
  }) async {
    final List<String> names = filesOnDisk.toList()..sort();
    final List<IndexEntry> rebuilt = <IndexEntry>[];
    final Set<String> usedKeys = <String>{};
    for (final String fileName in names) {
      String key;
      try {
        key = keyOf(fileName);
      } on Object catch (_) {
        continue;
      }
      if (key.isEmpty || !usedKeys.add(key)) {
        continue;
      }
      int bytes = 0;
      try {
        bytes = bytesOf(fileName);
      } on Object catch (_) {
        bytes = 0;
      }
      rebuilt.add(
        IndexEntry(
          key: key,
          fileName: fileName,
          bytes: bytes,
          lastAccessMs: nowMs,
        ),
      );
    }
    final IndexWriteOutcome outcome = await save(rebuilt, nowMs: nowMs);
    return outcome.ok ? rebuilt.length : 0;
  }

  /// 按最后访问时间淘汰，直到不超过 maxBytes。索引缺失/损坏时一律不删文件。
  Future<int> cleanup(Directory dir, {required int maxBytes, required int nowMs}) async {
    try {
      final IndexLoadResult loaded = await load(nowMs: nowMs);
      if (loaded.entries.isEmpty) {
        return 0;
      }
      final List<IndexEntry> alive = <IndexEntry>[];
      for (final IndexEntry e in loaded.entries) {
        if (e.fileName.contains('/') ||
            e.fileName.contains('\\') ||
            e.fileName.contains('..')) {
          continue;
        }
        try {
          if (await File(_childPath(dir, e.fileName)).exists()) {
            alive.add(e);
          }
        } on Object catch (_) {
          // 单条探测失败跳过，不影响其余条目。
        }
      }

      int total = 0;
      for (final IndexEntry e in alive) {
        total += e.bytes > 0 ? e.bytes : 0;
      }
      if (total <= maxBytes) {
        return 0;
      }

      final List<IndexEntry> ordered = List<IndexEntry>.from(alive)
        ..sort((IndexEntry a, IndexEntry b) {
          final int byTime = a.lastAccessMs.compareTo(b.lastAccessMs);
          return byTime != 0 ? byTime : a.key.compareTo(b.key);
        });

      final Set<String> removedNames = <String>{};
      int freed = 0;
      for (final IndexEntry e in ordered) {
        if (total <= maxBytes) {
          break;
        }
        try {
          final File f = File(_childPath(dir, e.fileName));
          if (await f.exists()) {
            await f.delete();
            removedNames.add(e.fileName);
            final int size = e.bytes > 0 ? e.bytes : 0;
            freed += size;
            total -= size;
          }
        } on Object catch (_) {
          // 删除失败则保留该条目。
        }
      }

      if (removedNames.isNotEmpty) {
        final List<IndexEntry> remaining = <IndexEntry>[];
        for (final IndexEntry e in alive) {
          if (!removedNames.contains(e.fileName)) {
            remaining.add(e);
          }
        }
        await save(remaining, nowMs: nowMs);
      }
      return freed;
    } on Object catch (_) {
      return 0;
    }
  }

  String _childPath(Directory dir, String fileName) {
    return '${dir.path}${Platform.pathSeparator}$fileName';
  }

  void _deleteQuietly(String target) {
    try {
      final File f = File(target);
      if (f.existsSync()) {
        f.deleteSync();
      }
    } on Object catch (_) {
      // 清理临时文件失败时保持静默降级。
    }
  }

  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _deleteQuietly('$path.tmp');
  }
}

/// FNV-1a 64 位，恒输出 16 位小写 hex。
///
/// 不能用无符号转换后直接转十六进制：Dart int 为 64 位有符号，
/// 负数会产出带 '-' 的 17 字符串。这里拆高低 32 位各自 padLeft(8, '0')。
String fnv1a64Hex(String input) {
  // FNV offset basis 0xCBF29CE484222325 的 64 位有符号表示。
  const int offsetBasis = -3750763034362895579;
  const int prime = 0x100000001b3;
  int hash = offsetBasis;
  final List<int> bytes = utf8.encode(input);
  for (final int byte in bytes) {
    hash ^= byte;
    hash *= prime;
  }
  final int high = (hash >> 32) & 0xFFFFFFFF;
  final int low = hash & 0xFFFFFFFF;
  return high.toRadixString(16).padLeft(8, '0') +
      low.toRadixString(16).padLeft(8, '0');
}
