// file: lib/core/image/decode_budget.dart

import 'dart:math' as math;

/// 1MB 的字节数，集中一处，避免 `1024 * 1024` 在各分支里各写一遍而漂移。
const int _bytesPerMb = 1024 * 1024;

/// 图片缓存的抽象：真机上是 `PaintingBinding.instance.imageCache`。
///
/// 这里只保留本层真正用到的五个成员，因此本文件不 import flutter。
abstract class ImageCacheLike {
  int get maximumSizeBytes;
  set maximumSizeBytes(int value);
  int get currentSizeBytes;
  void clear();
  bool evict(Object key);
}

/// 一张图“这次该解多大”。
///
/// `width == 0` 或 `height == 0` 表示“这一维不限制”（Flutter 语义：保持原尺寸）。
/// 两个都为 0 时整张图按原尺寸解码。
class DecodeTarget {
  const DecodeTarget({
    required this.width,
    required this.height,
    required this.keySuffix,
  });

  /// 目标解码宽度；0 表示不限制。
  final int width;

  /// 目标解码高度；0 表示不限制。
  final int height;

  /// 必须能唯一定位“这个尺寸”，拼进缓存键。
  final String keySuffix;

  bool get isUnbounded => width == 0 && height == 0;

  /// 拼缓存键：同一张原图在两个尺寸下必须得到两个不同的键，
  /// 否则网格与查看器会互相把对方的缓存条目顶掉。
  String cacheKeyFor(Object baseKey) => '$baseKey$keySuffix';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DecodeTarget &&
        other.width == width &&
        other.height == height &&
        other.keySuffix == keySuffix;
  }

  @override
  int get hashCode => Object.hash(width, height, keySuffix);

  @override
  String toString() => 'DecodeTarget(${width}x$height, keySuffix: $keySuffix)';
}

/// 解码尺寸 + 缓存预算的纯逻辑桥。
///
/// 不依赖任何 UI 框架与文件系统 API，也不读时钟、不用随机数，
/// 所以能在纯 Dart 测试里跑。
class DecodeBudget {
  DecodeBudget({
    required this.cache,
    required this.deviceMemoryMb,
    this.minCacheBytes = 32 * _bytesPerMb,
    this.maxCacheMb = 256,
  })  : assert(minCacheBytes >= 0, 'minCacheBytes 不能为负'),
        assert(maxCacheMb >= 0, 'maxCacheMb 不能为负');

  /// 由外部注入；真机上换成真正的 ImageCache 适配器。
  final ImageCacheLike cache;

  /// 设备总内存（MB），只用来定档，不参与逐字节计算。
  final int deviceMemoryMb;

  /// 预算下限：再怎么压缩也不能低于它，否则缓存形同失效。
  final int minCacheBytes;

  /// 预算上限（MB），防止高档设备把整个进程内存吃光。
  final int maxCacheMb;

  int _degradedCount = 0;
  int _lastAppliedBytes = 0;

  /// 因为 dpr 非法（NaN / Infinity / <= 0）而退化到 1.0 的次数。
  int get degradedCount => _degradedCount;

  /// 最近一次 [applyBudget] 实际下发的字节数。
  int get lastAppliedBytes => _lastAppliedBytes;

  /// 已登记的缓存键，按“最近一次 track 的顺序”排列（旧 → 新）。
  List<Object> get trackedKeys => List<Object>.unmodifiable(_trackedKeys);

  /// 需要一个稳定顺序来驱动逐条 evict；ImageCacheLike 不提供枚举能力，
  /// 所以由调用方告知“当前缓存里有哪些键”。
  final Set<Object> _trackedKeys = <Object>{};

  /// 登记一个缓存键；重复登记会把它移到队尾（近似 LRU，先进先出地先淘汰）。
  void track(Object key) {
    _trackedKeys.remove(key);
    _trackedKeys.add(key);
  }

  void trackAll(Iterable<Object> keys) {
    for (final Object key in keys) {
      track(key);
    }
  }

  void forget(Object key) {
    _trackedKeys.remove(key);
  }

  void resetTracking() {
    _trackedKeys.clear();
  }

  /// 按“显示区域 + dpr + 原图尺寸 + 页面类型”算解码目标。
  ///
  /// 顺序：显示尺寸 × dpr → 向上取整并取偶 → （全屏时放宽约束盒）→ 按原图等比收缩（绝不放大）。
  DecodeTarget targetFor({
    required double displayWidth,
    required double displayHeight,
    required double devicePixelRatio,
    required int originalWidth,
    required int originalHeight,
    bool fullScreen = false,
  }) {
    final double dpr = _sanitizeDevicePixelRatio(devicePixelRatio);

    final int widthBudget = _scaledEvenExtent(displayWidth, dpr);
    final int heightBudget = _scaledEvenExtent(displayHeight, dpr);

    int boxWidth = widthBudget;
    int boxHeight = heightBudget;
    if (fullScreen) {
      // 全屏看图时不该被“格子宽度”裁住：约束盒的短边抬到长边，横图也能用满屏高。
      final int widest = math.max(widthBudget, heightBudget);
      if (widest > 0) {
        boxWidth = widest;
        boxHeight = widest;
      }
    }

    final bool hasOriginalWidth = originalWidth > 0;
    final bool hasOriginalHeight = originalHeight > 0;

    int targetWidth;
    int targetHeight;

    if (hasOriginalWidth && hasOriginalHeight && boxWidth > 0 && boxHeight > 0) {
      // 原图两个维度都已知：按等比缩放算，避免 cacheWidth/cacheHeight 同时下发时把图拉变形。
      final double scale = math.min(
        boxWidth / originalWidth.toDouble(),
        boxHeight / originalHeight.toDouble(),
      );
      if (!scale.isFinite || scale <= 0) {
        targetWidth = originalWidth;
        targetHeight = originalHeight;
      } else if (scale >= 1.0) {
        // 不放大：放大解码既浪费内存，也不会更清晰。
        targetWidth = originalWidth;
        targetHeight = originalHeight;
      } else {
        targetWidth = _alignEvenDown((originalWidth * scale).ceil());
        targetHeight = _alignEvenDown((originalHeight * scale).ceil());
      }
    } else {
      // 原图未知（<= 0）：直接用计算值，绝不返回 0（0 在 Flutter 里是“不限制”）。
      targetWidth = _clampToOriginal(boxWidth, hasOriginalWidth ? originalWidth : 0);
      targetHeight = _clampToOriginal(boxHeight, hasOriginalHeight ? originalHeight : 0);
    }

    return DecodeTarget(
      width: targetWidth,
      height: targetHeight,
      keySuffix: '@${targetWidth}x$targetHeight',
    );
  }

  /// 档位基线：低档 < 3GB，中档 < 6GB，其余为高档。
  int get tierBaseBytes {
    if (deviceMemoryMb < 3072) return 64 * _bytesPerMb;
    if (deviceMemoryMb < 6144) return 128 * _bytesPerMb;
    return 256 * _bytesPerMb;
  }

  /// 把预算下发到 cache；返回实际设置的字节数。
  ///
  /// `ratioOfBudget` 为 0 / 负数 / NaN / Infinity 时按下限，而不是 0 ——
  /// 0 会让缓存彻底失效，每帧都要重解码。
  int applyBudget({required double ratioOfBudget}) {
    final int upper = math.max(0, maxCacheMb) * _bytesPerMb;
    final int lower = upper <= 0 ? 0 : math.min(math.max(minCacheBytes, 1), upper);
    final bool ratioIsUsable = ratioOfBudget.isFinite && ratioOfBudget > 0;
    final int raw = ratioIsUsable ? (tierBaseBytes * ratioOfBudget).round() : lower;
    final int bytes = raw < lower ? lower : (raw > upper ? upper : raw);
    cache.maximumSizeBytes = bytes;
    _lastAppliedBytes = bytes;
    return bytes;
  }

  /// 预算缩小时按“不驱逐正在显示的”原则腾地方。
  ///
  /// 只驱逐通过 [track] 登记过的键（ImageCacheLike 没有枚举能力）；
  /// 返回实际腾出的字节数。`targetBytes >= currentSizeBytes` 时直接返回 0 且不 evict。
  int trim(int targetBytes, {Set<Object> pinned = const <Object>{}}) {
    final int startBytes = cache.currentSizeBytes;
    if (targetBytes >= startBytes) return 0;

    final int goal = targetBytes < 0 ? 0 : targetBytes;
    final List<Object> order = _trackedKeys.toList(growable: false);

    for (final Object key in order) {
      if (cache.currentSizeBytes <= goal) break;
      if (pinned.contains(key)) continue;
      cache.evict(key);
      _trackedKeys.remove(key);
    }

    final int endBytes = cache.currentSizeBytes;
    return startBytes > endBytes ? startBytes - endBytes : 0;
  }

  double _sanitizeDevicePixelRatio(double raw) {
    if (!raw.isFinite || raw <= 0) {
      _degradedCount += 1;
      return 1.0;
    }
    return raw;
  }

  /// 显示尺寸 × dpr，先向上取整，再取偶（等价于 `ceil` 后 `& ~1`）。
  int _scaledEvenExtent(double extent, double dpr) {
    if (!extent.isFinite || extent <= 0) return 0;
    final double scaled = extent * dpr;
    if (!scaled.isFinite || scaled <= 0) return 0;
    return _alignEvenDown(scaled.ceil());
  }

  /// 向下取到偶数；极小值退到 2，绝不产生 0（0 意味着“不限制”，会把整张原图解出来）。
  int _alignEvenDown(int value) {
    if (value <= 0) return 0;
    if (value <= 2) return 2;
    return value.isEven ? value : value - 1;
  }

  int _clampToOriginal(int computed, int original) {
    if (computed <= 0) return original > 0 ? original : 0;
    if (original <= 0) return computed;
    return math.min(computed, original);
  }
}
