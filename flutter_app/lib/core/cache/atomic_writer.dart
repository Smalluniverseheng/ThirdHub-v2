// file: lib/core/cache/atomic_writer.dart
import 'dart:io';

import 'cache_entry.dart';

/// 写入端抽象。核心逻辑（AtomicWriter / DiskCache）只认这个接口，
/// dart:io 仅出现在文件末尾的默认实现 IoByteSink 里。
abstract class ByteSink {
  /// 先写 `<key>.tmp`，并在返回前把缓冲刷给操作系统、关闭句柄。
  Future<void> writeTemp(String key, List<int> bytes);

  /// 把 `<key>.tmp` 提升为正式文件；实现应在同一目录内做原子 rename。
  Future<void> commit(String key);

  /// 删除 `<key>.tmp`；必须幂等、可重复调用。
  Future<void> discard(String key);

  /// 读回已提交的正式文件；不存在返回 null。
  Future<List<int>?> read(String key);

  /// 删除已提交的正式文件；返回是否真的删掉了一个文件。
  Future<bool> remove(String key);

  /// 索引里记录的正式路径。纯内存实现用虚拟路径即可。
  String pathFor(String key) => 'cache://$key';

  String tempPathFor(String key) => '${pathFor(key)}.tmp';
}

/// 写入失败：临时文件已按约定 discard，正式路径上不会留下半截文件。
class CacheWriteException implements Exception {
  final String key;
  final String message;
  final Object? cause;
  final StackTrace? stackTrace;

  CacheWriteException(this.key, this.message, [this.cause, this.stackTrace]);

  @override
  String toString() => 'CacheWriteException(key: $key, message: $message'
      '${cause == null ? '' : ', cause: $cause'})';
}

/// 编排 writeTemp -> commit，任何异常都先 discard 再抛统一异常。
class AtomicWriter {
  final ByteSink _sink;

  AtomicWriter(this._sink);

  String pathFor(String key) => _sink.pathFor(key);

  Future<CacheEntry> cacheFile(
    String key,
    List<int> bytes, {
    DateTime? now,
    String? etag,
  }) async {
    final DateTime timestamp = now ?? DateTime.now();
    try {
      // 步骤 1：写临时文件 + flush + close（flush 语义由 ByteSink 契约保证）。
      await _sink.writeTemp(key, bytes);
      // 步骤 2：同目录 rename，成功才让正式路径可见。
      await _sink.commit(key);
    } on CacheWriteException {
      await safeDiscard(key);
      rethrow;
    } on Object catch (error, stack) {
      await safeDiscard(key);
      throw CacheWriteException(key, 'write or commit failed', error, stack);
    }

    return CacheEntry(
      key: key,
      path: _sink.pathFor(key),
      sizeBytes: bytes.length,
      createdAt: timestamp,
      lastAccessAt: timestamp,
      etag: etag,
    );
  }

  /// 供外部（例如淘汰到一半被取消）复用；吞掉清理失败，不掩盖原始错误。
  Future<void> safeDiscard(String key) async {
    try {
      await _sink.discard(key);
    } on Object {
      // 临时文件残留会在下次 put 时被 writeTemp 覆盖，不会污染正式路径。
    }
  }
}

/// 单测用的纯内存实现：可注入「写一半抛异常」与「commit 抛异常」。
class MemoryByteSink extends ByteSink {
  final Map<String, List<int>> _temp = <String, List<int>>{};
  final Map<String, List<int>> _committed = <String, List<int>>{};

  int writeTempCalls = 0;
  int commitCalls = 0;
  int discardCalls = 0;

  /// 超过该字节数后制造半截文件再抛 [writeFailure]。null 表示不注入。
  int? failAfterBytes;
  Object? writeFailure;
  Object? commitFailure;

  @override
  String pathFor(String key) => 'cache://$key';

  @override
  Future<void> writeTemp(String key, List<int> bytes) async {
    writeTempCalls++;
    final limit = failAfterBytes;
    if (limit != null && limit < bytes.length) {
      _temp[key] = List<int>.from(bytes.take(limit));
      throw writeFailure ?? StateError('simulated partial write');
    }
    _temp[key] = List<int>.from(bytes);
  }

  @override
  Future<void> commit(String key) async {
    commitCalls++;
    final failure = commitFailure;
    if (failure != null) throw failure;
    final bytes = _temp.remove(key);
    if (bytes == null) throw StateError('no temp file for $key');
    _committed[key] = bytes;
  }

  @override
  Future<void> discard(String key) async {
    discardCalls++;
    _temp.remove(key);
  }

  @override
  Future<List<int>?> read(String key) async {
    final bytes = _committed[key];
    return bytes == null ? null : List<int>.from(bytes);
  }

  @override
  Future<bool> remove(String key) async => _committed.remove(key) != null;

  /// 测试里手动篡改已提交内容，用来验证 get 的大小/哈希自愈。
  void overwrite(String key, List<int> bytes) {
    _committed[key] = List<int>.from(bytes);
  }

  Map<String, List<int>> get committed => Map<String, List<int>>.from(_committed);

  Map<String, List<int>> get temps => Map<String, List<int>>.from(_temp);
}

/// 真实落盘实现。注意：所有 dart:io 用法都封装在这个类内部。
class IoByteSink implements ByteSink {
  final String directory;

  IoByteSink(this.directory);

  static String _safeName(String key) =>
      key.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  @override
  String pathFor(String key) => '$directory/${_safeName(key)}';

  @override
  String tempPathFor(String key) => '${pathFor(key)}.tmp';

  @override
  Future<void> writeTemp(String key, List<int> bytes) async {
    final dir = Directory(directory);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    await _writeFlushed(File(tempPathFor(key)), bytes);
  }

  @override
  Future<void> commit(String key) async {
    final temp = File(tempPathFor(key));
    final target = File(pathFor(key));
    try {
      // 同目录 rename 是原子的；失败（典型是 EXDEV）才降级。
      await temp.rename(target.path);
    } on FileSystemException {
      final bytes = await temp.readAsBytes();
      await _writeFlushed(target, bytes);
      await temp.delete();
    }
  }

  @override
  Future<void> discard(String key) async {
    final temp = File(tempPathFor(key));
    if (await temp.exists()) {
      await temp.delete();
    }
  }

  @override
  Future<List<int>?> read(String key) async {
    final file = File(pathFor(key));
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  @override
  Future<bool> remove(String key) async {
    final file = File(pathFor(key));
    if (!await file.exists()) return false;
    await file.delete();
    return true;
  }

  /// flush 把 sink 缓冲推给 OS，close 再释放句柄；两者不等价。
  Future<void> _writeFlushed(File file, List<int> bytes) async {
    final sink = file.openWrite(mode: FileMode.write);
    try {
      sink.add(bytes);
      await sink.flush();
    } on Object {
      // IOSink 没有 destroy()，只能尽力 close 后再抛原始错误。
      try {
        await sink.close();
      } on Object {
        // 句柄释放失败不掩盖原始错误。
      }
      rethrow;
    }
    await sink.close();
  }
}
