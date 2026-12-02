// file: lib/core/video/frame_feature.dart

/// 单帧的统计特征。全部由解码侧算出，本模块只读。
///
/// 时间单位统一为 ms；所有比值区间均为闭区间 [0,1]。
class FrameFeature {
  /// 构造时完成直方图归一化（总和为 1）并冻结为只读列表。
  ///
  /// 这里不用 const：归一化与 List.unmodifiable 都是运行期操作，
  /// 不可能写进 const 构造器的 initializer；行为要求优先于签名形状。
  FrameFeature({
    required this.timeMs,
    required this.meanLuma,
    required this.lumaVariance,
    required this.edgeEnergy,
    required this.brightRatio,
    required List<double> histogram,
  })  : _wellFormed = _check(
          timeMs,
          meanLuma,
          lumaVariance,
          edgeEnergy,
          brightRatio,
          histogram,
        ),
        histogram = List<double>.unmodifiable(_normalize(histogram));

  /// 帧时间戳，ms，必须 >= 0。
  final int timeMs;

  /// 平均亮度 0..1（闭区间）。
  final double meanLuma;

  /// 亮度方差 0..0.25（归一化后，闭区间）。
  final double lumaVariance;

  /// 边缘能量，越大越清晰，0..1（闭区间）。
  final double edgeEnergy;

  /// 亮像素占比 0..1（闭区间），用于识别过曝。
  final double brightRatio;

  /// 16 桶灰度直方图，构造时已归一化到总和 1，对外只读。
  final List<double> histogram;

  final bool _wellFormed;

  /// 结构合法：时间非负、四个比值有限且在闭区间 [0,1]、
  /// 直方图 16 桶且每桶有限非负、总和 > 0。
  bool get isWellFormed => _wellFormed;

  static bool _unit(double v) => v.isFinite && v >= 0.0 && v <= 1.0;

  static bool _check(
    int timeMs,
    double meanLuma,
    double lumaVariance,
    double edgeEnergy,
    double brightRatio,
    List<double> h,
  ) {
    if (timeMs < 0) return false;
    if (!_unit(meanLuma) ||
        !_unit(lumaVariance) ||
        !_unit(edgeEnergy) ||
        !_unit(brightRatio)) {
      return false;
    }
    if (h.length != 16) return false;
    var sum = 0.0;
    for (final v in h) {
      if (!v.isFinite || v < 0.0) return false;
      sum += v;
    }
    return sum.isFinite && sum > 0.0;
  }

  static List<double> _normalize(List<double> src) {
    final out = List<double>.filled(16, 0.0);
    if (src.length != 16) return out;
    var sum = 0.0;
    for (final v in src) {
      if (v.isFinite && v > 0.0) sum += v;
    }
    if (!sum.isFinite || !(sum > 0.0)) return out;
    for (var i = 0; i < 16; i++) {
      final v = src[i];
      out[i] = (v.isFinite && v > 0.0) ? v / sum : 0.0;
    }
    return out;
  }
}

/// 判定结果（供上层 UI 标注"为什么没选它"）。
enum FrameReject {
  none, // 通过
  tooDark, // 平均亮度低于下限
  tooBright, // 过曝
  flat, // 方差过低 = 纯色/纯黑
  blurry, // 边缘能量过低 = 模糊
  transition, // 与前后帧直方图距离同时偏大 = 转场
  invalid // 结构不合法的脏帧，永不参与打分
}

/// 两个已归一化直方图的 L1 距离，取值 [0,2]；非有限分量按 0 处理。
double histogramL1Distance(FrameFeature a, FrameFeature b) {
  var s = 0.0;
  for (var i = 0; i < 16; i++) {
    final d = (a.histogram[i] - b.histogram[i]).abs();
    if (d.isFinite) s += d;
  }
  return s;
}
