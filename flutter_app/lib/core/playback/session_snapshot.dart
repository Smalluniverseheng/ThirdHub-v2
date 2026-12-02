// file: lib/core/playback/session_snapshot.dart
import 'dart:collection';

enum MediaKind { audio, video }

class SessionSnapshot {
  const SessionSnapshot({
    required this.kind,
    required this.mediaId,
    required this.positionMs,
    required this.durationMs,
    required this.wasPlaying,
    required this.savedAtMs,
    this.volume = 1.0,
    this.extras = const <String, String>{},
  });

  final MediaKind kind;
  final String mediaId;
  final int positionMs;
  final int durationMs;
  final bool wasPlaying;
  final int savedAtMs;
  final double volume;
  final Map<String, String> extras;
}

class DecodedSnapshot {
  const DecodedSnapshot({
    required this.snapshot,
    required this.rejectReason,
    required this.migrated,
  });

  final SessionSnapshot? snapshot;
  final String? rejectReason;
  final bool migrated;
}

class SnapshotCodec {
  static const int kVersion = 2;
  static const String _extraPrefix = 'extra.';

  /// 扁平编码：extras 展开为 "extra.<key>" 字符串键，值只有 num/bool/String。
  static Map<String, Object?> encode(SessionSnapshot s) {
    final Map<String, Object?> out = <String, Object?>{
      'version': kVersion,
      'kind': _kindName(s.kind),
      'mediaId': s.mediaId,
      'positionMs': s.positionMs,
      'durationMs': s.durationMs,
      'wasPlaying': s.wasPlaying,
      'savedAtMs': s.savedAtMs,
      'volume': s.volume,
    };
    s.extras.forEach((String key, String value) {
      out['$_extraPrefix$key'] = value;
    });
    return out;
  }

  /// 永不抛；任何脏字段降级为安全值，无法恢复时 snapshot 为 null。
  static DecodedSnapshot decode(Object? raw) {
    if (raw is! Map) {
      return const DecodedSnapshot(
        snapshot: null,
        rejectReason: 'bad-structure',
        migrated: false,
      );
    }
    final Map<dynamic, dynamic> map = raw;

    bool migrated = false;
    String? futureReason;
    final Object? versionRaw = map['version'];
    if (versionRaw is! int) {
      migrated = true;
    } else if (versionRaw < 1) {
      return const DecodedSnapshot(
        snapshot: null,
        rejectReason: 'bad-version',
        migrated: false,
      );
    } else {
      if (versionRaw == 1) migrated = true;
      if (versionRaw > kVersion) futureReason = 'future-v$versionRaw';
    }

    final Object? idRaw = map['mediaId'];
    final String mediaId = idRaw is String ? idRaw : '';
    if (mediaId.isEmpty) {
      return DecodedSnapshot(
        snapshot: null,
        rejectReason: 'empty-id',
        migrated: migrated,
      );
    }

    final int durationMs = _nonNegativeInt(map['durationMs']);
    final int rawPosition = _nonNegativeInt(map['positionMs']);
    final int positionMs = rawPosition > durationMs ? durationMs : rawPosition;

    final Object? kindRaw = map['kind'];
    final MediaKind kind = kindRaw == 'video' ? MediaKind.video : MediaKind.audio;
    final bool wasPlaying = map['wasPlaying'] == true;
    final int savedAtMs = _nonNegativeInt(map['savedAtMs']);
    final double volume = _volume(map['volume']);
    final Map<String, String> extras = _extras(map);

    return DecodedSnapshot(
      snapshot: SessionSnapshot(
        kind: kind,
        mediaId: mediaId,
        positionMs: positionMs,
        durationMs: durationMs,
        wasPlaying: wasPlaying,
        savedAtMs: savedAtMs,
        volume: volume,
        extras: extras,
      ),
      rejectReason: futureReason,
      migrated: migrated,
    );
  }

  static String _kindName(MediaKind kind) =>
      kind == MediaKind.video ? 'video' : 'audio';

  static int _nonNegativeInt(Object? value) {
    if (value is! num) return 0;
    final double n = value.toDouble();
    if (!n.isFinite || n <= 0) return 0;
    return n.toInt();
  }

  static double _volume(Object? value) {
    if (value is! num) return 1.0;
    final double n = value.toDouble();
    if (n.isNaN) return 1.0;
    if (n <= 0) return 0.0;
    if (n >= 1) return 1.0;
    return n;
  }

  /// 同时兼容嵌套 extras Map 与扁平 extra.* 键，均为插入顺序。
  static Map<String, String> _extras(Map<dynamic, dynamic> map) {
    final Map<String, String> extras = LinkedHashMap<String, String>();
    final Object? nested = map['extras'];
    if (nested is Map) {
      nested.forEach((dynamic key, dynamic value) {
        if (key is String && value is String) extras[key] = value;
      });
    }
    map.forEach((dynamic key, dynamic value) {
      if (key is String &&
          key.startsWith(_extraPrefix) &&
          value is String &&
          key.length > _extraPrefix.length) {
        extras[key.substring(_extraPrefix.length)] = value;
      }
    });
    return extras;
  }
}
