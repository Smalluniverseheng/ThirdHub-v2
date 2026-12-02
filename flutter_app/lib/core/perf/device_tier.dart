// file: lib/core/perf/device_tier.dart

/// 设备性能档位。index 越大越强：升档 = index + 1，降档 = index - 1。
enum DeviceTier {
  low,
  mid,
  high;

  /// 档位序号，供「降一档 / 升一档」做边界判断。
  int get rank => index;

  /// 由序号反查档位，越界夹到 [low, high]，永不抛异常。
  static DeviceTier fromRank(int rank) {
    final int maxRank = DeviceTier.values.length - 1;
    if (rank <= 0) {
      return DeviceTier.low;
    }
    if (rank >= maxRank) {
      return DeviceTier.high;
    }
    return DeviceTier.values[rank];
  }
}

/// 打分表的一段：value >= [minInclusive] 即命中，记 [points] 分。
/// 表按 minInclusive 升序，取「最后一个命中项」，所以 <=0 的输入自然落到兜底段。
class ScoreBand {
  const ScoreBand({required this.minInclusive, required this.points});

  final int minInclusive;
  final int points;
}

const int _intMin = -2147483648;

/// RAM（MB）：<1.5G=0，[1.5G,2.5G)=1，[2.5G,4G)=2，>=4G=3。
const List<ScoreBand> ramScoreBands = <ScoreBand>[
  ScoreBand(minInclusive: _intMin, points: 0),
  ScoreBand(minInclusive: 1536, points: 1),
  ScoreBand(minInclusive: 2560, points: 2),
  ScoreBand(minInclusive: 4096, points: 3),
];

/// 核心数：<4=0，[4,6)=1，[6,8)=2，>=8=3。
const List<ScoreBand> cpuScoreBands = <ScoreBand>[
  ScoreBand(minInclusive: _intMin, points: 0),
  ScoreBand(minInclusive: 4, points: 1),
  ScoreBand(minInclusive: 6, points: 2),
  ScoreBand(minInclusive: 8, points: 3),
];

/// 刷新率：<60=0，[60,90)=1，[90,120)=2，>=120=3。
const List<ScoreBand> refreshScoreBands = <ScoreBand>[
  ScoreBand(minInclusive: _intMin, points: 0),
  ScoreBand(minInclusive: 60, points: 1),
  ScoreBand(minInclusive: 90, points: 2),
  ScoreBand(minInclusive: 120, points: 3),
];

/// sdkInt：<26=0，[26,30)=1，>=30=2。
const List<ScoreBand> sdkScoreBands = <ScoreBand>[
  ScoreBand(minInclusive: _intMin, points: 0),
  ScoreBand(minInclusive: 26, points: 1),
  ScoreBand(minInclusive: 30, points: 2),
];

/// ActivityManager.isLowRamDevice() 为真时扣分，系统比我们的启发式更可信。
const int lowRamPenalty = 2;

/// 满分 3+3+3+2 = 11，最低 -2。
const int highTierScoreThreshold = 9;
const int midTierScoreThreshold = 5;

/// 设备特征快照（不可变）。全部为原始值，缺省填 0 表示「未知」。
class TierInputs {
  const TierInputs({
    required this.ramMb,
    required this.cpuCores,
    required this.refreshHz,
    required this.isLowRamDevice,
    required this.sdkInt,
  });

  final int ramMb;
  final int cpuCores;
  final int refreshHz;
  final bool isLowRamDevice;
  final int sdkInt;

  @override
  String toString() =>
      'TierInputs(ramMb: $ramMb, cpuCores: $cpuCores, refreshHz: $refreshHz, '
      'isLowRamDevice: $isLowRamDevice, sdkInt: $sdkInt)';
}

/// 查表取分：value 低于所有区间时仍命中第一段（兜底 0 分）。
int pointsFor(List<ScoreBand> bands, int value) {
  int points = 0;
  for (final ScoreBand band in bands) {
    if (value >= band.minInclusive) {
      points = band.points;
    }
  }
  return points;
}

/// 可解释的总分：RAM + 核心数 + 刷新率 + sdkInt - 低内存惩罚。
int scoreOf(TierInputs i) {
  int score = 0;
  score += pointsFor(ramScoreBands, i.ramMb);
  score += pointsFor(cpuScoreBands, i.cpuCores);
  score += pointsFor(refreshScoreBands, i.refreshHz);
  score += pointsFor(sdkScoreBands, i.sdkInt);
  if (i.isLowRamDevice) {
    score -= lowRamPenalty;
  }
  return score;
}

/// 分数 -> 档位。纯函数，任何输入（含 0 / 负数）都有确定结果。
DeviceTier classify(TierInputs i) {
  final int score = scoreOf(i);
  if (score >= highTierScoreThreshold) {
    return DeviceTier.high;
  }
  if (score >= midTierScoreThreshold) {
    return DeviceTier.mid;
  }
  return DeviceTier.low;
}
