// file: lib/core/media/media_item.dart
//
// 媒体库的数据模型与扫描参数（纯 Dart：不 import flutter，不依赖任何第三方包）。
//
// 取舍：判定"是不是媒体文件"只看扩展名的小写集合，**不读文件头**。
// 3~8 万文件逐个 open + 读前几十字节，会带来同量级的随机 I/O 与文件句柄开销，
// 首屏时间上是负收益；改名文件（.mp4 手改成 .jpg）交给解码层按解码失败兜底。

/// 默认纳入扫描的图片扩展名（全小写、不含点）。
const Set<String> kImageExtensions = <String>{
  'jpg',
  'jpeg',
  'png',
  'gif',
  'webp',
  'bmp',
  'heic',
  'heif',
  'avif',
  'dng',
  'tif',
  'tiff',
};

/// 默认纳入扫描的视频扩展名（全小写、不含点）。
const Set<String> kVideoExtensions = <String>{
  'mp4',
  'mov',
  'm4v',
  '3gp',
  '3g2',
  'webm',
  'mkv',
  'avi',
  'ts',
  'flv',
};

/// 默认媒体扩展名总集合（显式罗列，避免依赖 const 展开的行为差异）。
const Set<String> kDefaultMediaExtensions = <String>{
  'jpg',
  'jpeg',
  'png',
  'gif',
  'webp',
  'bmp',
  'heic',
  'heif',
  'avif',
  'dng',
  'tif',
  'tiff',
  'mp4',
  'mov',
  'm4v',
  '3gp',
  '3g2',
  'webm',
  'mkv',
  'avi',
  'ts',
  'flv',
};

/// 默认不进入的目录名（单段按目录名匹配，多段按路径后缀匹配）。
const Set<String> kDefaultExcludeDirNames = <String>{
  '.thumbnails',
  'Android/data',
  'Android/obb',
  '.trash',
  '.cache',
};

/// 归一化路径：反斜杠转换、合并重复斜杠、去掉末尾斜杠、消解 `.` 与 `..`。
///
/// 去重的"同一文件"判定完全建立在这套归一化上，所以它必须是纯函数、可单测。
String normalizePath(String path) {
  final String unified = path.replaceAll('\\', '/');
  final bool isAbsolute = unified.startsWith('/');
  final List<String> parts = unified.split('/');
  final List<String> stack = <String>[];
  for (final String part in parts) {
    if (part.isEmpty || part == '.') {
      continue;
    }
    if (part == '..') {
      if (stack.isNotEmpty) {
        stack.removeLast();
      }
      continue;
    }
    stack.add(part);
  }
  final String joined = stack.join('/');
  if (isAbsolute) {
    return '/$joined';
  }
  return joined;
}

/// 取路径最后一段（归一化后）。根路径返回空串。
String pathBaseName(String path) {
  final String p = normalizePath(path);
  final int slash = p.lastIndexOf('/');
  if (slash < 0) {
    return p;
  }
  return p.substring(slash + 1);
}

/// 取小写扩展名（不含点）。无扩展名、隐藏文件（`.nomedia`）返回空串。
String pathExtension(String path) {
  final String name = pathBaseName(path);
  final int dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) {
    return '';
  }
  return name.substring(dot + 1).toLowerCase();
}

/// 一个已确认的媒体条目。
///
/// `width` / `height` 这里恒为 null：读尺寸要读文件头，与"不读文件头"的取舍冲突，
/// 由后续解码/缩略图阶段回填。
class MediaItem {
  const MediaItem({
    required this.path,
    required this.sizeBytes,
    required this.modifiedAt,
    this.width,
    this.height,
    this.isVideo = false,
  });

  /// 归一化后的绝对路径，同时充当去重键。
  final String path;

  /// 文件字节数。
  final int sizeBytes;

  /// 修改时间，毫秒时间戳（`DateTime.millisecondsSinceEpoch`）。
  final int modifiedAt;

  /// 像素宽（本层不读取，保持 null）。
  final int? width;

  /// 像素高（本层不读取，保持 null）。
  final int? height;

  /// 是否视频（按扩展名判定）。
  final bool isVideo;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is MediaItem &&
        other.path == path &&
        other.sizeBytes == sizeBytes &&
        other.modifiedAt == modifiedAt &&
        other.width == width &&
        other.height == height &&
        other.isVideo == isVideo;
  }

  // 手写 hash 组合，不依赖 Object.hash 的版本可用性。
  @override
  int get hashCode {
    int h = path.hashCode;
    h = 0x1fffffff & (h * 31 + sizeBytes.hashCode);
    h = 0x1fffffff & (h * 31 + modifiedAt.hashCode);
    h = 0x1fffffff & (h * 31 + (width ?? -1).hashCode);
    h = 0x1fffffff & (h * 31 + (height ?? -1).hashCode);
    h = 0x1fffffff & (h * 31 + (isVideo ? 1 : 0));
    return h;
  }

  @override
  String toString() =>
      'MediaItem($path, $sizeBytes B, mtime=$modifiedAt, video=$isVideo)';
}

/// 一次扫描的输入参数。构造时做防御性拷贝，扫描过程中不会被外部改动。
class MediaQuery {
  MediaQuery({
    required List<String> roots,
    Set<String>? includeExtensions,
    Set<String>? excludeDirNames,
    this.minBytes = 0,
    this.maxDepth = 6,
  })  : assert(minBytes >= 0, 'minBytes 不能为负'),
        assert(maxDepth >= 0, 'maxDepth 不能为负'),
        roots = List<String>.unmodifiable(roots),
        includeExtensions = Set<String>.unmodifiable(
          includeExtensions ?? kDefaultMediaExtensions,
        ),
        excludeDirNames = Set<String>.unmodifiable(
          excludeDirNames ?? kDefaultExcludeDirNames,
        );

  /// 要扫的根目录（原样保存，扫描时统一归一化）。
  final List<String> roots;

  /// 纳入的扩展名（全小写、不含点）。
  final Set<String> includeExtensions;

  /// 不进入的目录：单段按目录名比，多段按路径后缀比（如 `Android/data`）。
  final Set<String> excludeDirNames;

  /// 小于此字节数的文件直接丢弃（用于过滤占位图 / 0 字节残留文件）。
  final int minBytes;

  /// 相对根目录的最大深度，根为 0。
  final int maxDepth;

  /// 目录是否命中排除规则。根目录由调用方自行豁免（根永远要扫）。
  bool isExcludedDir(String dirPath) {
    final String path = normalizePath(dirPath);
    for (final String rule in excludeDirNames) {
      final String r = normalizePath(rule);
      if (r.isEmpty) {
        continue;
      }
      if (r.contains('/')) {
        if (path == r || path.endsWith('/$r')) {
          return true;
        }
      } else if (pathBaseName(path) == r) {
        return true;
      }
    }
    return false;
  }

  /// 该扩展名是否属于视频。
  bool isVideoExtension(String ext) => kVideoExtensions.contains(ext.toLowerCase());

  @override
  String toString() =>
      'MediaQuery(roots=$roots, ext=${includeExtensions.length}, '
      'exclude=$excludeDirNames, minBytes=$minBytes, maxDepth=$maxDepth)';
}

/// 单条目录级错误（list 失败、stat 抛异常等）。错误只记录、不中断整体扫描。
class MediaScanError {
  const MediaScanError({required this.path, required this.message});

  final String path;
  final String message;

  @override
  String toString() => 'MediaScanError($path: $message)';
}

/// 一次扫描的结果快照。
class MediaScanResult {
  MediaScanResult({
    required this.items,
    required this.scannedDirs,
    required this.skippedDirs,
    required this.errors,
    required this.elapsedMs,
    required this.canceled,
    this.reusedDirs = 0,
    this.duplicatePathCount = 0,
    this.suspectSameImageCount = 0,
    this.suspectSameImageGroups = 0,
    this.fromCache = false,
    this.exceededErrorLimit = false,
  });

  /// 去重后的媒体条目。
  final List<MediaItem> items;

  /// 真正执行了 list 的目录数。
  final int scannedDirs;

  /// 因深度超限 / 队列上限而没进去的目录（不算错误）。
  final List<String> skippedDirs;

  /// 目录级错误。
  final List<MediaScanError> errors;

  /// 墙钟耗时（毫秒）。
  final int elapsedMs;

  /// 是否被取消（取消时返回的是部分结果，不抛异常）。
  final bool canceled;

  /// 直接复用增量缓存、没有发生 list 的目录数。
  final int reusedDirs;

  /// 被"同路径归一化后重复"挡掉的条目数。
  final int duplicatePathCount;

  /// 被判定"疑似同一张图"（size + mtime 相同）的额外条目数（只计数，不删文件）。
  final int suspectSameImageCount;

  /// 疑似同图分组数。
  final int suspectSameImageGroups;

  /// 是否整轮命中根目录 mtime 缓存（零遍历）。
  final bool fromCache;

  /// 是否因错误数达上限而提前结束。
  final bool exceededErrorLimit;

  @override
  String toString() => 'MediaScanResult(items=${items.length}, '
      'scannedDirs=$scannedDirs, reusedDirs=$reusedDirs, '
      'skipped=${skippedDirs.length}, errors=${errors.length}, '
      'elapsedMs=$elapsedMs, canceled=$canceled, fromCache=$fromCache)';
}
