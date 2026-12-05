// file: lib/core/video/snapshot_persist.dart
import 'dart:convert';
import 'dart:io';

import '../storage/atomic_file_writer.dart';

class SnapshotWriteVerdict {
  const SnapshotWriteVerdict({
    required this.decision, // 'save' / 'skip'
    required this.reason, // 'clock-rewind' / 'too-soon' / 'small-delta' /
        // 'nothing-changed' / 'disposed' / ''
    required this.lastSavedAtMs,
    required this.lastSavedPositionMs,
    required this.outcome,
  });

  final String decision;
  final String reason;
  final int lastSavedAtMs;
  final int lastSavedPositionMs;
  final WriteOutcome? outcome;
}

class SnapshotPersister {
  SnapshotPersister({
    required this.writer,
    this.throttleMs = 15000,
    this.minPositionDeltaMs = 3000,
  });

  final AtomicFileWriter writer;
  final int throttleMs;
  final int minPositionDeltaMs;

  String? _lastFingerprint;
  bool _disposed = false;

  bool get isDisposed => _disposed;

  void dispose() {
    _disposed = true;
  }

  Future<SnapshotWriteVerdict> save({
    required String path,
    required Map<String, Object?> snapshot,
    required int nowMs,
    required int lastSavedAtMs,
    required int lastSavedPositionMs,
  }) async {
    if (_disposed) {
      return SnapshotWriteVerdict(
        decision: 'skip',
        reason: 'disposed',
        lastSavedAtMs: lastSavedAtMs,
        lastSavedPositionMs: lastSavedPositionMs,
        outcome: null,
      );
    }

    final String content;
    final String fingerprint;
    try {
      content = _canonicalJson(snapshot);
      fingerprint = fnv1a64Hex(content);
    } catch (_) {
      return SnapshotWriteVerdict(
        decision: 'skip',
        reason: '',
        lastSavedAtMs: lastSavedAtMs,
        lastSavedPositionMs: lastSavedPositionMs,
        outcome: null,
      );
    }

    // 幂等先于闸门：内容指纹相同就不产生任何 IO。
    if (_lastFingerprint == fingerprint) {
      return SnapshotWriteVerdict(
        decision: 'skip',
        reason: 'nothing-changed',
        lastSavedAtMs: lastSavedAtMs,
        lastSavedPositionMs: lastSavedPositionMs,
        outcome: null,
      );
    }

    final int positionMs = _positionOf(snapshot);
    String reason = '';
    bool allowed = true;
    if (nowMs < lastSavedAtMs) {
      reason = 'clock-rewind';
    } else if (nowMs - lastSavedAtMs < throttleMs) {
      reason = 'too-soon';
      allowed = false;
    } else if (positionMs - lastSavedPositionMs < minPositionDeltaMs) {
      reason = 'small-delta';
      allowed = false;
    }
    if (!allowed) {
      return SnapshotWriteVerdict(
        decision: 'skip',
        reason: reason,
        lastSavedAtMs: lastSavedAtMs,
        lastSavedPositionMs: lastSavedPositionMs,
        outcome: null,
      );
    }

    final WriteOutcome outcome;
    try {
      outcome = await writer.write(path, content, nowMs: nowMs);
    } catch (_) {
      return SnapshotWriteVerdict(
        decision: 'save',
        reason: reason,
        lastSavedAtMs: lastSavedAtMs,
        lastSavedPositionMs: lastSavedPositionMs,
        outcome: WriteOutcome(
          ok: false,
          bytes: 0,
          reason: 'io-error',
          elapsedMs: 0,
          requestedAtMs: nowMs,
        ),
      );
    }
    if (!outcome.ok) {
      return SnapshotWriteVerdict(
        decision: 'save',
        reason: reason,
        lastSavedAtMs: lastSavedAtMs,
        lastSavedPositionMs: lastSavedPositionMs,
        outcome: outcome,
      );
    }

    _lastFingerprint = fingerprint;
    return SnapshotWriteVerdict(
      decision: 'save',
      reason: reason,
      lastSavedAtMs: nowMs,
      lastSavedPositionMs: positionMs,
      outcome: outcome,
    );
  }

  String _canonicalJson(Map<String, Object?> snapshot) {
    final List<String> keys = snapshot.keys.toList()..sort();
    final Map<String, Object?> ordered = <String, Object?>{};
    for (final String key in keys) {
      ordered[key] = snapshot[key];
    }
    return jsonEncode(ordered);
  }

  int _positionOf(Map<String, Object?> snapshot) {
    final Object? value = snapshot['positionMs'] ?? snapshot['position'];
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return 0;
  }
}

class LoadResult {
  const LoadResult.absent(this.reason) : value = null;
  const LoadResult.ok(this.value) : reason = '';

  final Map<String, Object?>? value;
  final String reason;

  bool get isSuccess => value != null;
}

Map<String, Object?>? _defaultDecoder(Object? decoded) {
  if (decoded is Map<String, Object?>) {
    return decoded;
  }
  if (decoded is Map) {
    final Map<String, Object?> out = <String, Object?>{};
    decoded.forEach((dynamic key, dynamic value) {
      if (key is String) {
        out[key] = value;
      }
    });
    return out;
  }
  return null;
}

class SnapshotLoader {
  const SnapshotLoader({
    required this.writer,
    this.decoder = _defaultDecoder,
  });

  final AtomicFileWriter writer;
  final Map<String, Object?>? Function(Object?) decoder;

  Future<LoadResult> load(
    String path, {
    required int nowMs,
    Map<String, Object?>? Function(Object?)? decoder,
  }) async {
    final ReadOutcome read = await writer.readDetailed(path, nowMs: nowMs);
    if (!read.ok) {
      return LoadResult.absent(read.reason);
    }

    Object? decoded;
    try {
      decoded = jsonDecode(read.content!);
    } catch (_) {
      _deleteIfAllowed(path);
      return const LoadResult.absent('not-json');
    }

    final Map<String, Object?>? value;
    try {
      value = (decoder ?? this.decoder)(decoded);
    } catch (_) {
      return const LoadResult.absent('bad-shape');
    }
    if (value == null) {
      return const LoadResult.absent('bad-shape');
    }
    return LoadResult.ok(value);
  }

  void _deleteIfAllowed(String path) {
    if (!writer.deleteBadOnRead) {
      return;
    }
    try {
      final File file = File(path);
      if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (_) {}
  }
}
