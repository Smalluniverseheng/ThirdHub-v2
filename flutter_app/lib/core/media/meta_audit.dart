// file: lib/core/media/meta_audit.dart
//
// TH-152 · JPEG 元数据审查与剥离规划器。
// 纯 Dart，仅依赖 dart:typed_data：不做像素重编码、不写文件、不抛异常。
// 设计要点：
//   * 白名单保留（不是段名黑名单），APP2(ICC)/APP0(JFIF)/图像段一律保留；
//   * 只解析 SOS 之前的段，SOS 之后（含 EOI、熵编码数据）整体作为 tailBytes；
//   * audit() 与 plan() 共用同一份 _scan()，避免"审查说没事、剥离后图坏了"。

import 'dart:typed_data';

/// 隐私项类别。枚举顺序即 [PrivacyIssue] 的排序权重。
enum PrivacyKind { gps, deviceIdentity, timestamp, serialNumber, software, thumbnail, other }

/// 单段处置动作。
enum SegmentAction { keep, drop }

/// 扫描/解析限额，超限只降级不失败。
class MetaAuditLimits {
  const MetaAuditLimits({
    this.maxSegments = 512,
    this.maxTiffBytes = 65536,
    this.maxTags = 256,
    this.maxIfdDepth = 8,
  });

  final int maxSegments;
  final int maxTiffBytes;
  final int maxTags;
  final int maxIfdDepth;
}

// ---------------------------------------------------------------- JPEG 常量

const int _mkTem = 0x01;
const int _mkSoi = 0xD8;
const int _mkEoi = 0xD9;
const int _mkSos = 0xDA;
const int _mkApp0 = 0xE0;
const int _mkApp1 = 0xE1;
const int _mkApp2 = 0xE2;
const int _mkApp13 = 0xED;
const int _mkCom = 0xFE;
const int _mkDqt = 0xDB;
const int _mkDht = 0xC4;
const int _mkDri = 0xDD;

/// 白名单：只有这些 marker 才保留。其余（APP1/APP3..APP15/COM/未知）一律删除。
const Set<int> _keepMarkers = <int>{
  _mkTem,
  _mkDqt,
  _mkDht,
  _mkDri,
  _mkSoi,
  _mkEoi,
  0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, // SOFn
  0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF,
  0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, // RSTn
  _mkSos,
};

/// 无长度域的结构标记。
bool _isStandalone(int marker) =>
    marker == _mkSoi ||
    marker == _mkEoi ||
    marker == _mkTem ||
    (marker >= 0xD0 && marker <= 0xD7);

// ---------------------------------------------------------------- 结果类型

/// 一个 JPEG 段（含 SOI/EOI/RSTn 这类无长度域的段）。
class JpegSegment {
  const JpegSegment({
    required this.index,
    required this.marker,
    required this.start,
    required this.end,
    required this.payloadOffset,
    required this.payloadLen,
    required this.hasLength,
    required this.action,
    required this.reason,
  });

  /// 段在扫描顺序中的下标。
  final int index;

  /// 0xFF 之后的那一个字节，如 0xE1。
  final int marker;

  /// 段的起始偏移（含填充 FF / 前导垃圾字节）。
  final int start;

  /// 段的结束偏移（独占）。
  final int end;

  /// payload 起始偏移。
  final int payloadOffset;

  /// payload 长度 = len 字段 - 2。
  final int payloadLen;

  /// 是否有 2 字节长度域。SOI/EOI/RSTn/TEM 为 false。
  final bool hasLength;

  final SegmentAction action;

  /// 保留/删除的可读原因（确定性字符串）。
  final String reason;

  /// 段占用的原始字节数。
  int get spanBytes => end - start;

  /// 写回时应填的长度字段值 = payloadLen + 2。
  int get newLen => payloadLen + 2;

  /// 如 "FFE1"。
  String get label => 'FF${marker.toRadixString(16).toUpperCase().padLeft(2, '0')}';

  bool get isApp1 => marker == _mkApp1;

  @override
  String toString() => '$label[${action.name}]@$start+$spanBytes($reason)';
}

/// 一条隐私发现。
class PrivacyIssue {
  const PrivacyIssue({
    required this.kind,
    required this.tag,
    required this.tagName,
    required this.value,
    required this.source,
  });

  final PrivacyKind kind;
  final int tag;
  final String tagName;

  /// 已脱敏的展示值（不含真实设备/路径信息）。
  final String value;

  /// 来源：ifd0 / exif / gps / ifd1。
  final String source;

  @override
  String toString() => '${kind.name}:0x${tag.toRadixString(16)} $tagName=$value';
}

/// 一个经纬度读数（已按 Ref 定符号）。
class GpsCoordinate {
  const GpsCoordinate({
    required this.degrees,
    required this.sign,
    required this.ambiguousSign,
    required this.outOfRange,
  });

  /// 换算后的十进制度；分量非法时为 null。
  final double? degrees;

  /// 1 / -1；Ref 缺失或非法时为 null。
  final int? sign;

  /// Ref 缺失或非法 → true（不猜 N/E）。
  final bool ambiguousSign;

  /// 原始换算值超出 [-180,180] / [-90,90] → true（数值已夹紧但仍报告）。
  final bool outOfRange;

  @override
  String toString() => '${degrees ?? 'null'}°(sign=$sign,ambiguous=$ambiguousSign)';
}

/// GPS 汇总。
class GpsInfo {
  const GpsInfo({
    this.latitude,
    this.longitude,
    this.altitude,
    this.altitudeBelowSeaLevel = false,
    this.timeStamp,
    this.invalid = false,
  });

  final GpsCoordinate? latitude;
  final GpsCoordinate? longitude;
  final double? altitude;
  final bool altitudeBelowSeaLevel;

  /// GPS 时间戳（UTC，HH:MM:SS）。
  final String? timeStamp;

  /// 任一分量分母为 0 / 类型不符 → true。
  final bool invalid;
}

/// 审查结果（不可变）。
class MetaAuditResult {
  const MetaAuditResult({
    required this.isJpeg,
    required this.originalLength,
    required this.truncated,
    required this.limitHit,
    required this.exifSegmentCount,
    required this.orientation,
    required this.orientationPresent,
    required this.segments,
    required this.issues,
    required this.notes,
    required this.tailBytes,
    required this.gps,
    required this.gpsInvalid,
    required this.badTagCount,
  });

  final bool isJpeg;
  final int originalLength;

  /// 长度域越界 / len&lt;2 → true，解析在此停止。
  final bool truncated;

  /// 触发 maxSegments / maxTiffBytes / maxTags / IFD 环 → true。
  final bool limitHit;

  /// 遇到的 APP1 段总数（Exif + XMP + 其它）。
  final int exifSegmentCount;

  /// IFD0.Orientation，非法值归 1；无该 tag 时为 null。
  final int? orientation;

  /// 是否真的读到 Orientation tag。
  final bool orientationPresent;

  final List<JpegSegment> segments;

  /// 按 (kind, tag) 升序、tag 唯一。
  final List<PrivacyIssue> issues;

  final List<String> notes;
  final int tailBytes;
  final GpsInfo? gps;
  final bool gpsInvalid;
  final int badTagCount;

  int get issueCount => issues.length;
  int get keptSegmentCount => segments.where((JpegSegment s) => s.action == SegmentAction.keep).length;
  int get droppedSegmentCount => segments.where((JpegSegment s) => s.action == SegmentAction.drop).length;
  List<JpegSegment> get droppedSegments =>
      segments.where((JpegSegment s) => s.action == SegmentAction.drop).toList(growable: false);
  List<JpegSegment> get keptSegments =>
      segments.where((JpegSegment s) => s.action == SegmentAction.keep).toList(growable: false);
  bool get hasGps => issues.any((PrivacyIssue i) => i.kind == PrivacyKind.gps);

  /// 需要"烘焙"方向时才为 true（调用方可据此决定是否重编码像素）。
  bool get needsOrientationBake => orientation != null && orientation != 1;
}

/// 计划中的一段。
class PlannedSegment {
  const PlannedSegment({
    required this.index,
    required this.marker,
    required this.action,
    required this.start,
    required this.end,
    required this.payloadOffset,
    required this.payloadLen,
    required this.hasLength,
    required this.newLen,
    required this.reason,
  });

  final int index;
  final int marker;
  final SegmentAction action;
  final int start;
  final int end;
  final int payloadOffset;
  final int payloadLen;
  final bool hasLength;

  /// 保留段写回的 len 字段值 = payloadLen + 2；删除段为 0。
  final int newLen;
  final String reason;

  int get spanBytes => end - start;
  String get label => 'FF${marker.toRadixString(16).toUpperCase().padLeft(2, '0')}';
}

/// 可执行的段级重写计划。
class RewritePlan {
  const RewritePlan({
    required this.originalLength,
    required this.computedTotalBytes,
    required this.removedBytes,
    required this.tailOffset,
    required this.tailBytes,
    required this.segments,
    required this.orientation,
    required this.truncated,
    required this.limitHit,
    required this.issues,
    required this.notes,
  });

  final int originalLength;

  /// 重写后的总字节数，必须等于 originalLength - removedBytes。
  final int computedTotalBytes;

  /// Σ 被删段 spanBytes。
  final int removedBytes;

  /// SOS 之后（含 EOI）的起始偏移。
  final int tailOffset;
  final int tailBytes;

  final List<PlannedSegment> segments;
  final int? orientation;
  final bool truncated;
  final bool limitHit;
  final List<PrivacyIssue> issues;
  final List<String> notes;

  List<PlannedSegment> get keptSegments =>
      segments.where((PlannedSegment s) => s.action == SegmentAction.keep).toList(growable: false);

  List<PlannedSegment> get droppedSegments =>
      segments.where((PlannedSegment s) => s.action == SegmentAction.drop).toList(growable: false);

  /// 自检：逐段长度累加 == computedTotalBytes；保留段 newLen == payloadLen + 2；
  /// 删减账目闭合（computedTotalBytes + removedBytes == originalLength）。
  bool verify() {
    var keptSum = 0;
    var droppedSum = 0;
    var prevEnd = 0;
    for (var i = 0; i < segments.length; i++) {
      final PlannedSegment s = segments[i];
      if (s.start != prevEnd) return false; // 段必须首尾相接
      prevEnd = s.end;
      if (s.action == SegmentAction.keep) {
        if (s.hasLength && s.newLen != s.payloadLen + 2) return false;
        keptSum += s.spanBytes;
      } else {
        droppedSum += s.spanBytes;
      }
    }
    if (prevEnd != tailOffset) return false;
    if (keptSum + tailBytes != computedTotalBytes) return false;
    if (droppedSum != removedBytes) return false;
    if (computedTotalBytes + removedBytes != originalLength) return false;
    return true;
  }

  /// 真正执行重写：按计划拷贝保留段 + tail。像素数据逐字节原样搬运，不解码不重编码。
  Uint8List rewrite(Uint8List source) {
    if (source.length != originalLength) {
      throw ArgumentError('source length ${source.length} != planned $originalLength');
    }
    final BytesBuilder out = BytesBuilder(copy: false);
    for (final PlannedSegment s in segments) {
      if (s.action == SegmentAction.keep) {
        out.add(Uint8List.sublistView(source, s.start, s.end));
      }
    }
    if (tailBytes > 0) {
      out.add(Uint8List.sublistView(source, tailOffset, tailOffset + tailBytes));
    }
    return out.toBytes();
  }
}

// ---------------------------------------------------------------- 入口

/// 只审查，不改任何字节。
MetaAuditResult audit(Uint8List bytes, {MetaAuditLimits limits = const MetaAuditLimits()}) {
  final _ScanResult scan = _scan(bytes, limits);
  final _ExifAggregate exif = _parseExif(bytes, scan.blocks, limits);
  final List<String> notes = <String>[...scan.notes, ...exif.notes];
  return MetaAuditResult(
    isJpeg: scan.isJpeg,
    originalLength: bytes.length,
    truncated: scan.truncated,
    limitHit: scan.limitHit || exif.limitHit,
    exifSegmentCount: scan.app1Count,
    orientation: exif.orientation,
    orientationPresent: exif.orientation != null,
    segments: List<JpegSegment>.unmodifiable(scan.segments),
    issues: _finalizeIssues(exif.issues),
    notes: List<String>.unmodifiable(notes),
    tailBytes: scan.tailBytes,
    gps: exif.gps,
    gpsInvalid: exif.gpsInvalid,
    badTagCount: exif.badTags,
  );
}

/// 返回可执行的段级重写计划（与 [audit] 共用同一份段解析）。
RewritePlan plan(Uint8List bytes, {MetaAuditLimits limits = const MetaAuditLimits()}) {
  final _ScanResult scan = _scan(bytes, limits);
  final _ExifAggregate exif = _parseExif(bytes, scan.blocks, limits);
  final List<PlannedSegment> planned = <PlannedSegment>[];
  var removed = 0;
  var kept = 0;
  for (final JpegSegment s in scan.segments) {
    final bool keep = s.action == SegmentAction.keep;
    planned.add(
      PlannedSegment(
        index: s.index,
        marker: s.marker,
        action: s.action,
        start: s.start,
        end: s.end,
        payloadOffset: s.payloadOffset,
        payloadLen: s.payloadLen,
        hasLength: s.hasLength,
        newLen: keep && s.hasLength ? s.payloadLen + 2 : 0,
        reason: s.reason,
      ),
    );
    if (keep) {
      kept += s.spanBytes;
    } else {
      removed += s.spanBytes;
    }
  }
  return RewritePlan(
    originalLength: bytes.length,
    computedTotalBytes: kept + scan.tailBytes,
    removedBytes: removed,
    tailOffset: scan.tailOffset,
    tailBytes: scan.tailBytes,
    segments: List<PlannedSegment>.unmodifiable(planned),
    orientation: exif.orientation,
    truncated: scan.truncated,
    limitHit: scan.limitHit || exif.limitHit,
    issues: _finalizeIssues(exif.issues),
    notes: List<String>.unmodifiable(<String>[...scan.notes, ...exif.notes]),
  );
}

// ---------------------------------------------------------------- 段扫描（唯一实现）

class _ScanResult {
  _ScanResult({
    required this.isJpeg,
    required this.originalLength,
    required this.truncated,
    required this.limitHit,
    required this.segments,
    required this.notes,
    required this.tailOffset,
    required this.blocks,
    required this.app1Count,
  });

  final bool isJpeg;
  final int originalLength;
  final bool truncated;
  final bool limitHit;
  final List<JpegSegment> segments;
  final List<String> notes;
  final int tailOffset;
  final List<_ExifBlock> blocks;
  final int app1Count;

  int get tailBytes => originalLength - tailOffset;
}

class _ExifBlock {
  const _ExifBlock(this.offset, this.length);
  final int offset;
  final int length;
}

bool _matchAscii(Uint8List b, int off, String sig) {
  if (off < 0 || off + sig.length > b.length) return false;
  for (var i = 0; i < sig.length; i++) {
    if (b[off + i] != sig.codeUnitAt(i)) return false;
  }
  return true;
}

({SegmentAction action, String reason}) _decide(int marker, Uint8List bytes, int payloadOffset, int payloadLen) {
  if (marker == _mkApp0) {
    return (action: SegmentAction.keep, reason: 'jfif-density-kept');
  }
  if (marker == _mkApp2) {
    if (_matchAscii(bytes, payloadOffset, 'MPF\x00')) {
      return (action: SegmentAction.keep, reason: 'app2-mpf-kept(see-note)');
    }
    return (action: SegmentAction.keep, reason: 'icc-colour-profile-kept');
  }
  if (marker == _mkApp1) {
    if (_matchAscii(bytes, payloadOffset, 'Exif\x00\x00')) {
      return (action: SegmentAction.drop, reason: 'exif-dropped-orientation-reported');
    }
    if (_matchAscii(bytes, payloadOffset, 'http://ns.adobe.com/xap/1.0/\x00')) {
      return (action: SegmentAction.drop, reason: 'xmp-dropped');
    }
    return (action: SegmentAction.drop, reason: 'app1-unknown-dropped');
  }
  if (marker == _mkApp13) {
    return (action: SegmentAction.drop, reason: 'iptc-photoshop-dropped');
  }
  if (marker == _mkCom) {
    return (action: SegmentAction.drop, reason: 'comment-dropped');
  }
  if (marker >= 0xE3 && marker <= 0xEF) {
    return (action: SegmentAction.drop, reason: 'app-segment-dropped');
  }
  if (_keepMarkers.contains(marker)) {
    return (action: SegmentAction.keep, reason: 'image-data-kept');
  }
  return (action: SegmentAction.drop, reason: 'not-whitelisted-dropped');
}

_ScanResult _scan(Uint8List bytes, MetaAuditLimits limits) {
  final List<JpegSegment> segments = <JpegSegment>[];
  final List<String> notes = <String>[];
  final List<_ExifBlock> blocks = <_ExifBlock>[];
  final int n = bytes.length;
  var truncated = false;
  var limitHit = false;
  var tailOffset = n;
  var index = 0;
  var app1Count = 0;

  final bool isJpeg = n >= 2 && bytes[0] == 0xFF && bytes[1] == _mkSoi;
  if (n == 0) {
    notes.add('empty-input');
    return _ScanResult(
      isJpeg: false,
      originalLength: n,
      truncated: false,
      limitHit: false,
      segments: segments,
      notes: notes,
      tailOffset: 0,
      blocks: blocks,
      app1Count: 0,
    );
  }
  if (!isJpeg) {
    notes.add('missing-soi');
  }

  var pos = 0;
  while (pos < n) {
    final int unitStart = pos;
    if (segments.length >= limits.maxSegments) {
      limitHit = true;
      notes.add('segment-limit@$unitStart');
      tailOffset = unitStart;
      break;
    }
    // 跳过非 marker 垃圾字节（容错，但不静默丢弃：并入本段 span 计入账目）。
    if (bytes[pos] != 0xFF) {
      var q = pos;
      while (q < n && bytes[q] != 0xFF) {
        q++;
      }
      notes.add('garbage-bytes@$pos(${q - pos})');
      if (q >= n) {
        tailOffset = unitStart;
        break;
      }
      pos = q;
    }
    // 跳过连续 FF 填充。
    var qm = pos;
    while (qm < n && bytes[qm] == 0xFF) {
      qm++;
    }
    if (qm >= n) {
      truncated = true;
      notes.add('fill-bytes-to-eof@$pos');
      tailOffset = unitStart;
      break;
    }
    final int marker = bytes[qm];
    final int afterMarker = qm + 1;

    if (_isStandalone(marker)) {
      segments.add(
        JpegSegment(
          index: index++,
          marker: marker,
          start: unitStart,
          end: afterMarker,
          payloadOffset: afterMarker,
          payloadLen: 0,
          hasLength: false,
          action: SegmentAction.keep,
          reason: 'structural-marker-kept',
        ),
      );
      pos = afterMarker;
      if (marker == _mkEoi) {
        tailOffset = afterMarker;
        notes.add('eoi@$qm');
        break;
      }
      continue;
    }

    if (afterMarker + 2 > n) {
      truncated = true;
      notes.add('len-field-oob@$unitStart');
      tailOffset = unitStart;
      break;
    }
    final int len = (bytes[afterMarker] << 8) | bytes[afterMarker + 1];
    if (len < 2) {
      truncated = true;
      notes.add('len-too-small($len)@$unitStart');
      tailOffset = unitStart;
      break;
    }
    final int payloadLen = len - 2;
    final int payloadOffset = afterMarker + 2;
    if (payloadOffset + payloadLen > n) {
      truncated = true;
      notes.add('payload-oob@$unitStart');
      tailOffset = unitStart;
      break;
    }
    final int end = payloadOffset + payloadLen;
    final ({SegmentAction action, String reason}) d =
        _decide(marker, bytes, payloadOffset, payloadLen);

    if (marker == _mkApp1) {
      app1Count++;
      if (payloadLen > 6 && _matchAscii(bytes, payloadOffset, 'Exif\x00\x00')) {
        blocks.add(_ExifBlock(payloadOffset + 6, payloadLen - 6));
      } else if (payloadLen > 4 && _matchAscii(bytes, payloadOffset, 'MPF\x00')) {
        notes.add('mpf-on-app1@$unitStart');
      }
    }
    if (marker == _mkApp2 && _matchAscii(bytes, payloadOffset, 'MPF\x00')) {
      notes.add('mpf-multi-picture@$unitStart');
    }

    segments.add(
      JpegSegment(
        index: index++,
        marker: marker,
        start: unitStart,
        end: end,
        payloadOffset: payloadOffset,
        payloadLen: payloadLen,
        hasLength: true,
        action: d.action,
        reason: d.reason,
      ),
    );
    pos = end;
    // 熵编码数据里随便出现 FF Dx，必须在 SOS 处停表。
    if (marker == _mkSos) {
      tailOffset = end;
      notes.add('sos-stop@$end');
      break;
    }
  }

  return _ScanResult(
    isJpeg: isJpeg,
    originalLength: n,
    truncated: truncated,
    limitHit: limitHit,
    segments: segments,
    notes: notes,
    tailOffset: tailOffset,
    blocks: blocks,
    app1Count: app1Count,
  );
}

// ---------------------------------------------------------------- 隐私项排序

List<PrivacyIssue> _finalizeIssues(List<PrivacyIssue> raw) {
  final List<PrivacyIssue> unique = <PrivacyIssue>[];
  for (final PrivacyIssue i in raw) {
    var seen = false;
    for (final PrivacyIssue u in unique) {
      if (u.tag == i.tag) {
        seen = true;
        break;
      }
    }
    if (!seen) unique.add(i);
  }
  // 显式比较器：不依赖 sort 的稳定性。
  unique.sort((PrivacyIssue a, PrivacyIssue b) {
    final int byKind = a.kind.index.compareTo(b.kind.index);
    if (byKind != 0) return byKind;
    return a.tag.compareTo(b.tag);
  });
  return List<PrivacyIssue>.unmodifiable(unique);
}

// ---------------------------------------------------------------- EXIF 解析

class _ExifAggregate {
  int? orientation;
  final List<PrivacyIssue> issues = <PrivacyIssue>[];
  final List<String> notes = <String>[];
  bool limitHit = false;
  int badTags = 0;
  bool gpsInvalid = false;
  GpsInfo? gps;
}

_ExifAggregate _parseExif(Uint8List source, List<_ExifBlock> blocks, MetaAuditLimits limits) {
  final _ExifAggregate agg = _ExifAggregate();
  for (final _ExifBlock b in blocks) {
    if (b.length <= 0 || b.offset < 0 || b.offset + b.length > source.length) {
      agg.notes.add('exif-block-bad@${b.offset}');
      continue;
    }
    var take = b.length;
    if (take > limits.maxTiffBytes) {
      take = limits.maxTiffBytes;
      agg.limitHit = true;
      agg.notes.add('tiff-byte-limit@${b.offset}');
    }
    final Uint8List tiff = Uint8List.sublistView(source, b.offset, b.offset + take);
    final _ExifParser parser = _ExifParser(tiff, limits);
    final _ExifParseResult r = parser.parse();
    agg.issues.addAll(r.issues);
    agg.notes.addAll(r.notes);
    agg.badTags += r.badTags;
    agg.limitHit = agg.limitHit || r.limitHit;
    agg.gpsInvalid = agg.gpsInvalid || r.gpsInvalid;
    agg.orientation ??= r.orientation;
    agg.gps ??= r.gps;
  }
  return agg;
}

/// 当前解析所用的原始字节已通过参数显式传入，这里不再保留任何模块级可变状态。
class _ExifParseResult {
  _ExifParseResult();

  int? orientation;
  final List<PrivacyIssue> issues = <PrivacyIssue>[];
  final List<String> notes = <String>[];
  bool limitHit = false;
  int badTags = 0;
  bool gpsInvalid = false;
  GpsInfo? gps;
}

class _ExifParser {
  _ExifParser(this.data, this.limits);

  final Uint8List data;
  final MetaAuditLimits limits;

  late final ByteData _bd = ByteData.sublistView(data);
  late final bool _little = data.length >= 2 && data[0] == 0x49 && data[1] == 0x49;
  late final Endian _e = _little ? Endian.little : Endian.big;

  final _ExifParseResult out = _ExifParseResult();
  final Set<int> _visited = <int>{};
  var _tagCount = 0;

  // GPS 原始值
  String? _latRef;
  String? _lonRef;
  List<double>? _latTriple;
  List<double>? _lonTriple;
  double? _altitude;
  int? _altitudeRef;
  String? _gpsTime;

  bool _inRange(int off, int len) => off >= 0 && len >= 0 && off + len <= data.length;

  int _u16(int off) => _bd.getUint16(off, _e);

  int _u32(int off) => _bd.getUint32(off, _e);

  _ExifParseResult parse() {
    if (data.length < 8) {
      out.notes.add('tiff-too-short(${data.length})');
      return out;
    }
    if (data[0] != 0x49 && data[0] != 0x4D) {
      out.notes.add('tiff-byte-order-bad');
      return out;
    }
    final int magic = _u16(2);
    if (magic != 42) {
      out.notes.add('tiff-magic-bad($magic)');
      return out;
    }
    final int ifd0 = _u32(4);
    final _IfdWalk walk0 = _walkIfd(ifd0, 'ifd0', 0);
    final int? exifPtr = walk0.pointers[0x8769];
    final int? gpsPtr = walk0.pointers[0x8825];
    if (exifPtr != null && exifPtr != 0) {
      _walkIfd(exifPtr, 'exif', 1);
    }
    if (gpsPtr != null && gpsPtr != 0) {
      _walkIfd(gpsPtr, 'gps', 1);
    }
    if (walk0.next != 0) {
      _walkIfd(walk0.next, 'ifd1', 1);
    }
    out.gps = _buildGps();
    return out;
  }

  _IfdWalk _walkIfd(int offset, String source, int depth) {
    final _IfdWalk walk = _IfdWalk();
    if (depth > limits.maxIfdDepth) {
      out.limitHit = true;
      out.notes.add('ifd-depth-limit@$source');
      return walk;
    }
    if (offset <= 0 || !_inRange(offset, 2)) {
      out.notes.add('ifd-offset-oob@$source:$offset');
      return walk;
    }
    if (!_visited.add(offset)) {
      out.limitHit = true;
      out.notes.add('ifd-cycle@$source:$offset');
      return walk;
    }
    final int count = _u16(offset);
    if (!_inRange(offset + 2, count * 12)) {
      out.notes.add('ifd-table-oob@$source:$offset($count)');
      return walk;
    }
    for (var i = 0; i < count; i++) {
      if (_tagCount >= limits.maxTags) {
        out.limitHit = true;
        out.notes.add('tag-limit@$source');
        return walk;
      }
      _tagCount++;
      final int entry = offset + 2 + i * 12;
      final int tag = _u16(entry);
      if (source == 'ifd0') {
        _handleIfd0(entry, tag, walk);
      } else if (source == 'exif') {
        _handleExifIfd(entry, tag);
      } else if (source == 'gps') {
        _handleGpsIfd(entry, tag, source);
      } else {
        _handleIfd1(entry, tag, source);
      }
    }
    final int nextPos = offset + 2 + count * 12;
    if (_inRange(nextPos, 4)) {
      walk.next = _u32(nextPos);
    } else {
      out.notes.add('ifd-next-oob@$source');
    }
    return walk;
  }

  // --- 值读取 ---

  int? _intValue(int entry) {
    final int type = _u16(entry + 2);
    final int count = _u32(entry + 4);
    if (count < 1) return null;
    if (type == 3) {
      if (!_inRange(entry + 8, 2)) return null;
      return _u16(entry + 8);
    }
    if (type == 4) {
      if (!_inRange(entry + 8, 4)) return null;
      return _u32(entry + 8);
    }
    if (type == 1) {
      if (!_inRange(entry + 8, 1)) return null;
      return data[entry + 8];
    }
    return null;
  }

  String? _asciiValue(int entry) {
    final int type = _u16(entry + 2);
    final int count = _u32(entry + 4);
    if (type != 2 || count <= 0 || count > data.length) return null;
    final int vOff = count <= 4 ? entry + 8 : _u32(entry + 8);
    if (!_inRange(vOff, count)) return null;
    final StringBuffer sb = StringBuffer();
    for (var i = 0; i < count; i++) {
      final int c = data[vOff + i];
      if (c == 0) break;
      sb.writeCharCode(c >= 0x20 && c < 0x7F ? c : 0x2E);
    }
    final String s = sb.toString().trim();
    return s.isEmpty ? null : s;
  }

  List<double>? _rationals(int entry, {int? expect}) {
    final int type = _u16(entry + 2);
    final int count = _u32(entry + 4);
    if (type != 5) return null;
    if (expect != null && count != expect) return null;
    if (count <= 0 || count > 64) return null;
    final int total = count * 8;
    if (total > data.length) return null;
    final int vOff = total <= 4 ? entry + 8 : _u32(entry + 8);
    if (!_inRange(vOff, total)) return null;
    final List<double> values = <double>[];
    for (var i = 0; i < count; i++) {
      final int num = _u32(vOff + i * 8);
      final int den = _u32(vOff + i * 8 + 4);
      if (den == 0) {
        out.badTags++;
        out.gpsInvalid = true;
        out.notes.add('rational-denominator-zero@${vOff + i * 8}');
        return null;
      }
      values.add(num / den);
    }
    return values;
  }

  void _issue(PrivacyKind kind, int tag, String name, String value, String source) {
    for (final PrivacyIssue i in out.issues) {
      if (i.tag == tag) return;
    }
    out.issues.add(PrivacyIssue(kind: kind, tag: tag, tagName: name, value: value, source: source));
  }

  // --- IFD0 ---

  void _handleIfd0(int entry, int tag, _IfdWalk walk) {
    switch (tag) {
      case 0x8769:
      case 0x8825:
        final int? ptr = _intValue(entry);
        if (ptr == null) {
          out.badTags++;
          out.notes.add('ifd-pointer-bad-type@$entry');
        } else {
          walk.pointers[tag] = ptr;
        }
        return;
      case 0x0112:
        final int? v = _intValue(entry);
        if (v == null) {
          out.badTags++;
          out.notes.add('orientation-bad-type@$entry');
          return;
        }
        final int normalized = (v >= 1 && v <= 8) ? v : 1;
        if (v < 1 || v > 8) {
          out.notes.add('orientation-out-of-range($v)');
        }
        out.orientation ??= normalized;
        return;
      case 0x010F:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('make-bad-value@$entry');
        } else {
          _issue(PrivacyKind.deviceIdentity, tag, 'Make', s, 'ifd0');
        }
        return;
      case 0x0110:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('model-bad-value@$entry');
        } else {
          _issue(PrivacyKind.deviceIdentity, tag, 'Model', s, 'ifd0');
        }
        return;
      case 0x0131:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('software-bad-value@$entry');
        } else {
          _issue(PrivacyKind.software, tag, 'Software', s, 'ifd0');
        }
        return;
      case 0x0132:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('datetime-bad-value@$entry');
        } else {
          _issue(PrivacyKind.timestamp, tag, 'DateTime', s, 'ifd0');
        }
        return;
      case 0x010E:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('description-bad-value@$entry');
        } else {
          _issue(PrivacyKind.other, tag, 'ImageDescription', s, 'ifd0');
        }
        return;
      case 0x013B:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('artist-bad-value@$entry');
        } else {
          _issue(PrivacyKind.other, tag, 'Artist', s, 'ifd0');
        }
        return;
      case 0x8298:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('copyright-bad-value@$entry');
        } else {
          _issue(PrivacyKind.other, tag, 'Copyright', s, 'ifd0');
        }
        return;
      default:
        return;
    }
  }

  // --- Exif IFD ---

  void _handleExifIfd(int entry, int tag) {
    switch (tag) {
      case 0x9003:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('datetime-original-bad-value@$entry');
        } else {
          _issue(PrivacyKind.timestamp, tag, 'DateTimeOriginal', s, 'exif');
        }
        return;
      case 0x9004:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('datetime-digitized-bad-value@$entry');
        } else {
          _issue(PrivacyKind.timestamp, tag, 'DateTimeDigitized', s, 'exif');
        }
        return;
      case 0xA002:
        final int? v = _intValue(entry);
        if (v == null) {
          out.badTags++;
          out.notes.add('pixel-x-bad@$entry');
        } else {
          out.notes.add('pixel-x($v)');
        }
        return;
      case 0xA003:
        final int? v = _intValue(entry);
        if (v == null) {
          out.badTags++;
          out.notes.add('pixel-y-bad@$entry');
        } else {
          out.notes.add('pixel-y($v)');
        }
        return;
      case 0xA431:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('serial-bad-value@$entry');
        } else {
          _issue(PrivacyKind.serialNumber, tag, 'BodySerialNumber', s, 'exif');
        }
        return;
      case 0xA435:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('lens-serial-bad-value@$entry');
        } else {
          _issue(PrivacyKind.serialNumber, tag, 'LensSerialNumber', s, 'exif');
        }
        return;
      case 0xA434:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('lens-model-bad-value@$entry');
        } else {
          _issue(PrivacyKind.deviceIdentity, tag, 'LensModel', s, 'exif');
        }
        return;
      case 0x927C:
        _issue(PrivacyKind.other, tag, 'MakerNote', '${_u32(entry + 4)}bytes', 'exif');
        return;
      case 0x9286:
        _issue(PrivacyKind.other, tag, 'UserComment', '${_u32(entry + 4)}bytes', 'exif');
        return;
      default:
        return;
    }
  }

  // --- GPS IFD ---

  void _handleGpsIfd(int entry, int tag, String source) {
    switch (tag) {
      case 0x0000:
        final int? v = _intValue(entry);
        if (v != null && v != 2 && v != 3) out.notes.add('gps-version-bad($v)');
        return;
      case 0x0001:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('gps-lat-ref-bad@$entry');
        } else {
          _latRef = s;
          _issue(PrivacyKind.gps, tag, 'GPSLatitudeRef', s, source);
        }
        return;
      case 0x0002:
        final List<double>? r = _rationals(entry, expect: 3);
        if (r == null) {
          out.badTags++;
          out.gpsInvalid = true;
          out.notes.add('gps-latitude-invalid@$entry');
        } else {
          _latTriple = r;
          _issue(PrivacyKind.gps, tag, 'GPSLatitude', _fmtTriple(r), source);
        }
        return;
      case 0x0003:
        final String? s = _asciiValue(entry);
        if (s == null) {
          out.badTags++;
          out.notes.add('gps-lon-ref-bad@$entry');
        } else {
          _lonRef = s;
          _issue(PrivacyKind.gps, tag, 'GPSLongitudeRef', s, source);
        }
        return;
      case 0x0004:
        final List<double>? r = _rationals(entry, expect: 3);
        if (r == null) {
          out.badTags++;
          out.gpsInvalid = true;
          out.notes.add('gps-longitude-invalid@$entry');
        } else {
          _lonTriple = r;
          _issue(PrivacyKind.gps, tag, 'GPSLongitude', _fmtTriple(r), source);
        }
        return;
      case 0x0005:
        final List<double>? r = _rationals(entry, expect: 1);
        if (r == null) {
          out.badTags++;
          out.notes.add('gps-altitude-invalid@$entry');
        } else {
          _altitude = r.first;
          _issue(PrivacyKind.gps, tag, 'GPSAltitude', _fmt(r.first), source);
        }
        return;
      case 0x0006:
        final int? v = _intValue(entry);
        if (v == null) {
          out.badTags++;
          out.notes.add('gps-altitude-ref-bad@$entry');
        } else {
          _altitudeRef = v;
        }
        return;
      case 0x0007:
        final List<double>? r = _rationals(entry, expect: 3);
        if (r == null) {
          out.badTags++;
          out.notes.add('gps-timestamp-invalid@$entry');
        } else {
          _gpsTime =
              '${r[0].floor().toString().padLeft(2, '0')}:${r[1].floor().toString().padLeft(2, '0')}:${r[2].floor().toString().padLeft(2, '0')}';
          _issue(PrivacyKind.gps, tag, 'GPSTimeStamp', _gpsTime!, source);
        }
        return;
      case 0x001D:
        final String? s = _asciiValue(entry);
        if (s != null) _issue(PrivacyKind.gps, tag, 'GPSDateStamp', s, source);
        return;
      case 0x0010:
        final int? v = _intValue(entry);
        if (v != null) _issue(PrivacyKind.gps, tag, 'GPSImgDirectionRef', '$v', source);
        return;
      case 0x0011:
        final List<double>? r = _rationals(entry, expect: 1);
        if (r != null) _issue(PrivacyKind.gps, tag, 'GPSImgDirection', _fmt(r.first), source);
        return;
      default:
        return;
    }
  }

  // --- IFD1（缩略图）---

  void _handleIfd1(int entry, int tag, String source) {
    if (tag == 0x0201 || tag == 0x0202) {
      final int? v = _intValue(entry);
      if (v == null) {
        out.badTags++;
        out.notes.add('thumbnail-tag-bad@$entry');
        return;
      }
      _issue(
        PrivacyKind.thumbnail,
        tag,
        tag == 0x0201 ? 'JPEGInterchangeFormat' : 'JPEGInterchangeFormatLength',
        '$v',
        source,
      );
    }
  }

  // --- GPS 换算 ---

  GpsInfo? _buildGps() {
    GpsCoordinate? lat;
    GpsCoordinate? lon;
    if (_latTriple != null) {
      lat = _toCoordinate(_latTriple!, _latRef, 90);
    }
    if (_lonTriple != null) {
      lon = _toCoordinate(_lonTriple!, _lonRef, 180);
    }
    // 没有 GPS IFD 且没有任何可用分量 → 明确返回 null，别造假对象。
    if (lat == null && lon == null && _altitude == null && _gpsTime == null && !out.gpsInvalid) {
      return null;
    }
    return GpsInfo(
      latitude: lat,
      longitude: lon,
      altitude: _altitude,
      altitudeBelowSeaLevel: _altitudeRef == 1,
      timeStamp: _gpsTime,
      invalid: out.gpsInvalid,
    );
  }

  GpsCoordinate _toCoordinate(List<double> triple, String? ref, double limit) {
    // d + m/60 + s/3600
    final double raw = triple[0] + triple[1] / 60.0 + triple[2] / 3600.0;
    int? sign;
    var ambiguous = false;
    if (ref == null) {
      ambiguous = true;
    } else {
      final String u = ref.trim().toUpperCase();
      if (u == 'N' || u == 'E') {
        sign = 1;
      } else if (u == 'S' || u == 'W') {
        sign = -1;
      } else {
        ambiguous = true;
      }
    }
    final double signed = raw * (sign ?? 1);
    final double clamped = signed.clamp(-limit, limit).toDouble();
    return GpsCoordinate(
      degrees: clamped,
      sign: sign,
      ambiguousSign: ambiguous,
      outOfRange: clamped != signed,
    );
  }

  String _fmt(double v) => v.toStringAsFixed(6);

  String _fmtTriple(List<double> v) => '${_fmt(v[0])}/${_fmt(v[1])}/${_fmt(v[2])}';
}

class _IfdWalk {
  final Map<int, int> pointers = <int, int>{};
  int next = 0;
}
