// file: lib/core/storage/atomic_file_writer.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 一次写盘的结果。不可变。
class WriteOutcome {
  const WriteOutcome({
    required this.ok,
    required this.bytes,
    required this.reason,
    required this.elapsedMs,
    this.requestedAtMs = 0,
  });

  final bool ok;
  final int bytes;
  final String reason; // '' / 'io-error' / 'rename-failed' / 'hash-mismatch'
  final int elapsedMs;
  final int requestedAtMs;
}

/// 一次读盘的结果。不可变。
class ReadOutcome {
  const ReadOutcome._({
    required this.ok,
    required this.content,
    required this.reason,
    required this.requestedAtMs,
  });

  factory ReadOutcome.success(String content, {required int nowMs}) {
    return ReadOutcome._(
      ok: true,
      content: content,
      reason: '',
      requestedAtMs: nowMs,
    );
  }

  factory ReadOutcome.failure(String reason, {required int nowMs}) {
    return ReadOutcome._(
      ok: false,
      content: null,
      reason: reason,
      requestedAtMs: nowMs,
    );
  }

  final bool ok;
  final String? content;
  final String reason; // '' / 'missing' / 'empty' / 'bad-hash'
  final int requestedAtMs;
}

class AtomicFileWriter {
  AtomicFileWriter({this.deleteBadOnRead = true});

  final bool deleteBadOnRead;

  final Map<String, Future<WriteOutcome>> _inFlight =
      <String, Future<WriteOutcome>>{};
  int _totalWrites = 0;
  int _serializedWrites = 0;
  int _joinedWrites = 0;

  int get totalWrites => _totalWrites;
  int get serializedWrites => _serializedWrites;
  int get joinedWrites => _joinedWrites;

  bool isWriting(String target) => _inFlight.containsKey(target);

  /// 原子写：<target>.tmp → flush → close → rename。
  Future<WriteOutcome> write(String target, String content,
      {required int nowMs}) {
    _totalWrites++;
    final Future<WriteOutcome>? pending = _inFlight[target];
    if (pending != null) {
      _joinedWrites++;
      return pending;
    }
    _serializedWrites++;
    final Completer<WriteOutcome> completer = Completer<WriteOutcome>();
    final Future<WriteOutcome> shared = completer.future;
    _inFlight[target] = shared;
    _performWrite(target, content, nowMs).then(
      (WriteOutcome outcome) {
        if (identical(_inFlight[target], shared)) {
          _inFlight.remove(target);
        }
        if (!completer.isCompleted) {
          completer.complete(outcome);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_inFlight[target], shared)) {
          _inFlight.remove(target);
        }
        if (!completer.isCompleted) {
          completer.complete(WriteOutcome(
            ok: false,
            bytes: 0,
            reason: 'io-error',
            elapsedMs: 0,
            requestedAtMs: nowMs,
          ));
        }
      },
    );
    return shared;
  }

  Future<WriteOutcome> _performWrite(
      String target, String content, int nowMs) async {
    final Stopwatch watch = Stopwatch()..start();
    final String tmpPath = '$target.tmp';
    try {
      final String hash = fnv1a64Hex(content);
      final String payload = '$content\n#$hash\n';
      final int bytes = utf8.encode(payload).length;
      final File tmp = File(tmpPath);
      if (tmp.existsSync()) {
        tmp.deleteSync();
      }
      final IOSink sink = tmp.openWrite(mode: FileMode.write, encoding: utf8);
      try {
        sink.write(payload);
        await sink.flush();
      } finally {
        await sink.close();
      }
      try {
        await tmp.rename(target);
      } catch (_) {
        _discard(tmp);
        return WriteOutcome(
          ok: false,
          bytes: bytes,
          reason: 'rename-failed',
          elapsedMs: watch.elapsedMilliseconds,
          requestedAtMs: nowMs,
        );
      }
      final ReadOutcome verified =
          await _readUnlocked(target, deleteBad: true, nowMs: nowMs);
      if (!verified.ok || verified.content != content) {
        _discard(File(target));
        return WriteOutcome(
          ok: false,
          bytes: bytes,
          reason: 'hash-mismatch',
          elapsedMs: watch.elapsedMilliseconds,
          requestedAtMs: nowMs,
        );
      }
      return WriteOutcome(
        ok: true,
        bytes: bytes,
        reason: '',
        elapsedMs: watch.elapsedMilliseconds,
        requestedAtMs: nowMs,
      );
    } catch (_) {
      _discard(File(tmpPath));
      return WriteOutcome(
        ok: false,
        bytes: 0,
        reason: 'io-error',
        elapsedMs: watch.elapsedMilliseconds,
        requestedAtMs: nowMs,
      );
    }
  }

  /// 原子读：校验尾行 hash；坏文件按 deleteBadOnRead 处理。
  Future<String?> read(String target, {required int nowMs}) async {
    final ReadOutcome outcome = await readDetailed(target, nowMs: nowMs);
    return outcome.content;
  }

  /// 带原因的读，供 SnapshotLoader 区分 5 种失败。
  Future<ReadOutcome> readDetailed(String target,
      {required int nowMs}) async {
    return _readUnlocked(target,
        deleteBad: deleteBadOnRead, nowMs: nowMs);
  }

  Future<ReadOutcome> _readUnlocked(
    String target, {
    required bool deleteBad,
    required int nowMs,
  }) async {
    try {
      final File file = File(target);
      if (!file.existsSync()) {
        return ReadOutcome.failure('missing', nowMs: nowMs);
      }
      final String raw;
      try {
        raw = await file.readAsString(encoding: utf8);
      } catch (_) {
        return ReadOutcome.failure('missing', nowMs: nowMs);
      }
      if (raw.isEmpty) {
        return ReadOutcome.failure('empty', nowMs: nowMs);
      }
      if (!raw.endsWith('\n')) {
        if (deleteBad) {
          _discard(file);
        }
        return ReadOutcome.failure('bad-hash', nowMs: nowMs);
      }
      final String stripped = raw.substring(0, raw.length - 1);
      final int sep = stripped.lastIndexOf('\n');
      if (sep < 0) {
        if (deleteBad) {
          _discard(file);
        }
        return ReadOutcome.failure('bad-hash', nowMs: nowMs);
      }
      final String tail = stripped.substring(sep + 1);
      if (tail.length != 17 ||
          tail[0] != '#' ||
          !_isHex16(tail.substring(1))) {
        if (deleteBad) {
          _discard(file);
        }
        return ReadOutcome.failure('bad-hash', nowMs: nowMs);
      }
      final String withNewline = stripped.substring(0, sep + 1);
      final String content =
          withNewline.substring(0, withNewline.length - 1);
      final String expected = tail.substring(1).toLowerCase();
      if (fnv1a64Hex(content) != expected) {
        if (deleteBad) {
          _discard(file);
        }
        return ReadOutcome.failure('bad-hash', nowMs: nowMs);
      }
      return ReadOutcome.success(content, nowMs: nowMs);
    } catch (_) {
      return ReadOutcome.failure('missing', nowMs: nowMs);
    }
  }

  void _discard(File file) {
    try {
      if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (_) {}
  }

  /// 等所有在途写结束（测试用）。
  Future<void> drain() async {
    while (_inFlight.isNotEmpty) {
      final List<Future<WriteOutcome>> pending = _inFlight.values.toList();
      await Future.wait(pending);
    }
  }
}

bool _isHex16(String value) {
  if (value.length != 16) {
    return false;
  }
  for (int i = 0; i < value.length; i++) {
    final int code = value.codeUnitAt(i);
    final bool digit = code >= 48 && code <= 57;
    final bool lower = code >= 97 && code <= 102;
    final bool upper = code >= 65 && code <= 70;
    if (!digit && !lower && !upper) {
      return false;
    }
  }
  return true;
}

/// FNV-1a 64 位 → 16 位小写 hex。禁止引入 crypto。
String fnv1a64Hex(String input) {
  // 14695981039346656037 的 signed-64 写法，避开超范围字面量。
  const int fnvOffset = -3750763034362895579;
  const int fnvPrime = 1099511628211;
  int hash = fnvOffset;
  for (final int byte in utf8.encode(input)) {
    hash ^= byte;
    hash *= fnvPrime;
  }
  // 注意：toUnsigned(64) 在 VM 上是恒等操作，负值 toRadixString(16) 会带 '-'
  // 前缀（长度仍是 17），会让 _isHex16 判非法 → 每次写后回读都降 hash-mismatch。
  // 必须用高低 32 位分别格式化。
  final int hi = (hash >> 32) & 0xFFFFFFFF;
  final int lo = hash & 0xFFFFFFFF;
  return hi.toRadixString(16).padLeft(8, '0') +
      lo.toRadixString(16).padLeft(8, '0');
}
