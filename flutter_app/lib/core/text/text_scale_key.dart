// file: lib/core/text/text_scale_key.dart

/// 字号缩放的规范化版本。
/// 为什么要量化：拖动滑块会产生 1.0001、1.0002… 这种连续值，
/// 每一档都当新 key 等于缓存永不命中。
class TextScaleKey {
  const TextScaleKey._(this.quantized);

  /// 量化精度 1/1000（即 0.1%），非法输入一律落到 1.0。
  factory TextScaleKey.of(double scale) {
    // NaN / Infinity / <=0 / >10 都视为脏输入，统一归一到基准字号
    if (scale.isNaN || scale.isInfinite || scale <= 0 || scale > 10) {
      return const TextScaleKey._(1000);
    }
    final int q = (scale * 1000).round();
    // 极端边界（如 1e-9 量化后为 0）也兜到基准值，保证 scale 恒 > 0
    if (q <= 0) {
      return const TextScaleKey._(1000);
    }
    return TextScaleKey._(q);
  }

  /// 基准字号 1.0 的常量实例，避免热路径反复分配。
  static const TextScaleKey identity = TextScaleKey._(1000);

  /// scale*1000 四舍五入后的整数
  final int quantized;

  double get scale => quantized / 1000.0;

  /// 与另一个 key 是否"等价"（量化后相同）
  bool sameAs(TextScaleKey other) => quantized == other.quantized;

  /// 相对变化是否达到阈值（用于决定要不要真的重排）
  bool changedEnoughFrom(TextScaleKey other, {double threshold = 0.02}) {
    final double a = scale;
    final double b = other.scale;
    if (a == b) {
      return false;
    }
    // 阈值 <=0 时退化为"只要不相等就算变了"
    if (threshold <= 0) {
      return true;
    }
    final double diff = (a - b).abs();
    final double base = a > b ? a : b;
    if (base <= 0) {
      return true;
    }
    return diff / base >= threshold;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TextScaleKey && other.quantized == quantized);

  /// 必须只由 quantized 决定：相等对象 hashCode 必须相等
  @override
  int get hashCode => quantized.hashCode;

  @override
  String toString() => 'TextScaleKey(${scale.toStringAsFixed(3)})';
}
