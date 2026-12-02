// file: lib/core/photos/burst_config.dart

/// 一张照片的去抖输入指纹
class PhotoPrint {
  const PhotoPrint({
    required this.id,          // 稳定唯一 id，非空
    required this.takenAtMs,   // 拍摄时间，毫秒
    required this.hashHex,     // 16 个十六进制字符（64 bit），大小写不敏感；非法给空串
    required this.sharpness,   // 清晰度分 0.0~1.0，越大越清楚；非法给 0.0
    required this.luma,        // 平均亮度 0.0~1.0；非法给 0.5
    this.saturation = 0.5,     // 平均饱和度 0.0~1.0；非法给 0.5
  });

  final String id;
  final int takenAtMs;
  final String hashHex;
  final double sharpness;
  final double luma;
  final double saturation;
}

class BurstConfig {
  const BurstConfig({
    this.burstWindowMs = 3000,   // 时间窗：相邻两张 <= 该值才算同一场景
    this.simThreshold = 10,      // 与「上一张」的汉明距离阈值（含）
    this.driftCap = 22,          // 与「组内第一张」的汉明距离上界（含）——防链式漂移
    this.minBurstSize = 2,       // 少于该张数不算连拍，全部原样保留
    this.sharpnessWeight = 0.6,  // 打分权重（与 exposureWeight 之和必须为 1）
    this.exposureWeight = 0.4,
    this.targetLuma = 0.5,       // 理想亮度
    this.hashBits = 64,          // 有效哈希位数，1~64
  });

  final int burstWindowMs;
  final int simThreshold;
  final int driftCap;
  final int minBurstSize;
  final double sharpnessWeight;
  final double exposureWeight;
  final double targetLuma;
  final int hashBits;

  /// 安全副本：所有数值夹到合法域，**不抛**。
  /// burstWindowMs < 0 → 0；simThreshold 夹 [0, hashBits]；driftCap 夹 [simThreshold, hashBits]；
  /// minBurstSize < 1 → 1；权重各自夹 [0,1] 后按 1 归一（两者都为 0 时退化成 0.5/0.5）；
  /// targetLuma 夹 [0,1]；hashBits 夹 [1,64]。
  BurstConfig get sanitized {
    final int bits = _clampInt(hashBits, 1, 64);
    final int sim = _clampInt(simThreshold, 0, bits);
    // 下界用已夹过的 sim，保证 driftCap >= simThreshold 恒成立。
    final int drift = _clampInt(driftCap, sim, bits);
    final int window = burstWindowMs < 0 ? 0 : burstWindowMs;
    final int minSize = minBurstSize < 1 ? 1 : minBurstSize;

    double sw = _clampFinite(sharpnessWeight, 0.0, 1.0, 0.5);
    double ew = _clampFinite(exposureWeight, 0.0, 1.0, 0.5);
    final double sum = sw + ew;
    if (sum <= 0.0) {
      sw = 0.5;
      ew = 0.5;
    } else {
      sw = sw / sum;
      ew = ew / sum;
    }

    return BurstConfig(
      burstWindowMs: window,
      simThreshold: sim,
      driftCap: drift,
      minBurstSize: minSize,
      sharpnessWeight: sw,
      exposureWeight: ew,
      targetLuma: _clampFinite(targetLuma, 0.0, 1.0, 0.5),
      hashBits: bits,
    );
  }
}

// 整数域夹取：全程 int 比较，避免 num.clamp 返回 num 后再转 int。
int _clampInt(int value, int lo, int hi) {
  if (value < lo) return lo;
  if (value > hi) return hi;
  return value;
}

// NaN 走 fallback；Infinity 由上下界比较收敛；有限值走普通夹取。
double _clampFinite(double value, double lo, double hi, double fallback) {
  if (value.isNaN) return fallback;
  if (value < lo) return lo;
  if (value > hi) return hi;
  return value;
}
