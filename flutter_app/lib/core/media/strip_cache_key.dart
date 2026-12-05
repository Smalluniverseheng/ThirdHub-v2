// file: lib/core/media/strip_cache_key.dart
//
// 进度条带（TH-039）的缓存键与作废判定。
// 只依赖 dart:core：哈希自己实现，不引 crypto / convert。
//
// 事故背景：`itemKey = "$durationMs#$index"` 只跟时长走，
// columnCount / tileWidth / 图源 URL 一变，同一个键就指向另一块像素，
// 磁盘缓存（§4.22）把旧图当新图返回，预览条出现「半张是上一个视频」的鬼影。

/// 决定一批条带图「长什么样」的全部参数。任一变化都可能让旧像素失效。
///
/// [imageWidth] / [imageHeight] 是图片**真实**像素尺寸（解码后拿），
/// 它们参与指纹时先 `round()`：同一张图的宽高在两次测量里可能是 803.0 与 802.9999999，
/// 直接 `toString()` 会得到两个不同字符串，缓存永不命中。
class StripKeySpec {
  /// 图源标识。只作为哈希输入，不落盘明文（避免把带签名的 CDN URL 写进缓存索引）。
  final String sourceUrl;

  /// 视频时长（毫秒）。它变了意味着「第 i 张代表第几秒」全变，index 语义失效。
  final int durationMs;

  /// 本次请求的缩略图张数。
  final int frameCount;

  /// 每行列数。
  final int columnCount;

  /// 行数。
  final int rowCount;

  /// 真实像素宽。
  final double imageWidth;

  /// 真实像素高。
  final double imageHeight;

  const StripKeySpec({
    required this.sourceUrl,
    required this.durationMs,
    required this.frameCount,
    required this.columnCount,
    required this.rowCount,
    required this.imageWidth,
    required this.imageHeight,
  });

  /// 参与哈希的规范化串。
  ///
  /// 两个细节：
  /// - 尺寸先 `round()` 再 `toString()`：`800.0.toString()` 是 "800.0" 而 round 后是 "800"，
  ///   且极大值会走科学计数法（"1e+3"），同一张图两次算出不同指纹。
  /// - 用 `|` 分隔且各段本身不含 `|`（URL 里可能有，但其在首位且只有一段，
  ///   不影响其余数值段的解析稳定性；指纹只做相等判定，不做反解）。
  /// 注意 [frameCount] **不参与**指纹：它只决定"有多少格有内容"，
  /// 每格矩形由 (rowCount, columnCount, 图尺寸) 唯一确定。
  /// 若把 frameCount 掺进指纹，"末帧数增加可复用前 N 张"（见 [StripCacheIndex.isStale]）
  /// 就永远命中不了旧缓存 —— 两处口径必须一致。
  String get fingerprint =>
      '$sourceUrl|$durationMs|$columnCount|$rowCount'
      '|${imageWidth.round()}|${imageHeight.round()}';
}

/// 64 位 FNV-1a 的 offset basis（0xcbf29ce484222325）。
///
/// Dart 的十六进制字面量允许写到 2^64-1，超出 int 正数范围的会按补码回绕成负数，
/// 后续乘法同样按 64 位回绕（VM / AOT 上 int 溢出静默 wrap，不抛异常），
/// 所以这里不需要额外的掩码常量。
const int _fnvOffsetBasis64 = 0xcbf29ce484222325;

/// 64 位 FNV-1a 的 prime（0x100000001b3 = 1099511628211）。
const int _fnvPrime64 = 0x100000001b3;

/// 把 [input] 折成 64 位 FNV-1a 指纹，返回 16 位小写十六进制（左补 0）。
///
/// 字节来源：逐个 UTF-16 码元拆成**低字节、高字节**两次喂入（等价 UTF-16LE 字节流）。
/// 不引 dart:convert 的 utf8 encoder —— 本模块只允许 dart:core，
/// 且对「同一进程内的稳定指纹」而言，UTF-16LE 与 UTF-8 等价可用。
String _fnv1a64Hex(String input) {
  var hash = _fnvOffsetBasis64;
  for (final int unit in input.codeUnits) {
    hash = (hash ^ (unit & 0xFF)) * _fnvPrime64;
    hash = (hash ^ ((unit >> 8) & 0xFF)) * _fnvPrime64;
  }
  // 负数 int 的 toRadixString 会带 '-'，所以按 32 位高低半字各取 8 个十六进制位。
  final int high = (hash >> 32) & 0xFFFFFFFF;
  final int low = hash & 0xFFFFFFFF;
  return '${high.toRadixString(16).padLeft(8, '0')}'
      '${low.toRadixString(16).padLeft(8, '0')}';
}

/// 批次前缀键：`sp:<16 hex>`（长度恒为 19 = 3 + 16）。
///
/// 只出前缀，`:index` 由调用方拼（见 [buildStripItemKey]）：
/// 前缀会被整批写进磁盘索引，逐张拼 index 时不必重复算哈希。
String buildStripKey(StripKeySpec spec) => 'sp:${_fnv1a64Hex(spec.fingerprint)}';

/// 单张键：`sp:<16 hex>:<index>`，即完整形态 `sp:<h>:<index>`。
String buildStripItemKey(StripKeySpec spec, int index) =>
    '${buildStripKey(spec)}:$index';

/// 作废判定（纯函数，无内部状态，便于单测与并发复用）。
class StripCacheIndex {
  /// 旧批次是否必须整批作废。
  ///
  /// 任一「几何/语义」参数变化即 stale：
  /// - [StripKeySpec.durationMs]：第 i 张对应的时间点全变，index 含义失效；
  /// - [StripKeySpec.columnCount] / [StripKeySpec.rowCount]：格子位置变了，矩形全变；
  /// - [StripKeySpec.imageWidth] / [StripKeySpec.imageHeight]：`round()` 后不同才算变
  ///   （0.4px 的抖动是测量噪声，且与 isTileAligned 的 0.5 容差口径一致）；
  /// - [StripKeySpec.sourceUrl]：换图源就是另一张图。
  ///
  /// 唯一可以复用的情形：格子参数全不变、只有 [StripKeySpec.frameCount] **变大**
  /// —— 新图在末尾追加，前 N 张的矩形纹丝不动，旧缓存仍然指向正确像素。
  /// frameCount **变小**则一律 stale：末行张数变化会让后续行的位置前移。
  static bool isStale(StripKeySpec oldSpec, StripKeySpec newSpec) {
    if (oldSpec.sourceUrl != newSpec.sourceUrl) return true;
    if (oldSpec.durationMs != newSpec.durationMs) return true;
    if (oldSpec.columnCount != newSpec.columnCount) return true;
    if (oldSpec.rowCount != newSpec.rowCount) return true;
    if (oldSpec.imageWidth.round() != newSpec.imageWidth.round()) return true;
    if (oldSpec.imageHeight.round() != newSpec.imageHeight.round()) return true;
    return newSpec.frameCount < oldSpec.frameCount;
  }

  /// 需要丢弃的条目下标（升序，闭区间语义：返回的是「要删的下标集合」，不是范围）。
  ///
  /// - [stale] 为 true：返回 `[0 .. oldFrameCount-1]` 全丢；
  /// - [stale] 为 false 且 `newFrameCount < oldFrameCount`：
  ///   返回 `[newFrameCount .. oldFrameCount-1]`，只丢尾部多出来的；
  /// - `newFrameCount >= oldFrameCount`：空列表（追加不影响已有条目）。
  ///
  /// [oldFrameCount] `<= 0` 时返回空列表（没有可丢的东西，也不构造负长度列表）。
  static List<int> indexesToDrop({
    required int oldFrameCount,
    required int newFrameCount,
    required bool stale,
  }) {
    if (oldFrameCount <= 0) return const <int>[];
    if (stale) {
      return List<int>.generate(oldFrameCount, (int i) => i, growable: false);
    }
    if (newFrameCount >= oldFrameCount) return const <int>[];
    final int start = newFrameCount < 0 ? 0 : newFrameCount;
    return List<int>.generate(
      oldFrameCount - start,
      (int i) => start + i,
      growable: false,
    );
  }
}
