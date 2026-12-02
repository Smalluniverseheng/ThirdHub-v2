// file: lib/core/video/frame_scoring.dart

import 'frame_feature.dart';

/// 硬阈值与判定参数（集中在此，避免散落魔数）。
class FrameFilterSettings {
  const FrameFilterSettings({
    this.minMeanLuma = 0.04,
    this.maxMeanLuma = 0.96,
    this.maxBrightRatio = 0.92,
    this.minLumaVariance = 0.002,
    this.minEdgeEnergy = 0.08,
    this.varianceReference = 0.25,
    this.transitionHistDistance = 0.55,
  });

  final double minMeanLuma;
  final double maxMeanLuma;
  final double maxBrightRatio;
  final double minLumaVariance;
  final double minEdgeEnergy;
  final double varianceReference;
  final double transitionHistDistance;
}

/// 打分权重（集中在此，禁止散落）。
class ScoreWeights {
  const ScoreWeights({
    this.lumaSweetSpot = 0.18,
    this.variance = 0.28,
    this.edge = 0.34,
    this.centerBias = 0.20,
  });

  final double lumaSweetSpot;
  final double variance;
  final double edge;
  final double centerBias;
}

/// 单帧打分结果；parts 恒定含四个键，未计算项填 0.0。
class FrameScore {
  FrameScore({
    required this.total,
    required this.reject,
    required Map<String, double> parts,
  }) : parts = Map<String, double>.unmodifiable(parts);

  final double total;
  final FrameReject reject;
  final Map<String, double> parts;
}

class FrameScorer {
  const FrameScorer({
    this.weights = const ScoreWeights(),
    this.settings = const FrameFilterSettings(),
  });

  final ScoreWeights weights;
  final FrameFilterSettings settings;

  static const double _lumaLow = 0.25;
  static const double _lumaHigh = 0.78;

  /// 硬阈值过滤 → 加权打分。脏帧直接返回 reject 且 total=0。
  FrameScore score(
    FrameFeature f, {
    required int segmentStartMs,
    required int segmentEndMs,
  }) {
    return scoreWithNeighbors(
      f,
      null,
      null,
      segmentStartMs: segmentStartMs,
      segmentEndMs: segmentEndMs,
    );
  }

  /// 转场判定需要前后邻居；null 表示段首/段尾，此时不判转场。
  FrameScore scoreWithNeighbors(
    FrameFeature f,
    FrameFeature? prev,
    FrameFeature? next, {
    required int segmentStartMs,
    required int segmentEndMs,
  }) {
    final parts = <String, double>{
      'lumaSweetSpot': 0.0,
      'variance': 0.0,
      'edge': 0.0,
      'centerBias': 0.0,
    };

    FrameScore out(FrameReject r) =>
        FrameScore(total: 0.0, reject: r, parts: parts);

    // 判定顺序固定：结构合法 → 太暗 → 过曝 → 平 → 模糊 → 转场 → 打分
    if (!f.isWellFormed) return out(FrameReject.invalid);
    if (f.meanLuma < settings.minMeanLuma) return out(FrameReject.tooDark);
    if (f.meanLuma > settings.maxMeanLuma ||
        f.brightRatio > settings.maxBrightRatio) {
      return out(FrameReject.tooBright);
    }
    if (f.lumaVariance <= settings.minLumaVariance) {
      return out(FrameReject.flat);
    }
    if (f.edgeEnergy < settings.minEdgeEnergy) return out(FrameReject.blurry);

    final p = (prev != null && prev.isWellFormed) ? prev : null;
    final n = (next != null && next.isWellFormed) ? next : null;
    if (p != null && n != null) {
      final dp = histogramL1Distance(f, p);
      final dn = histogramL1Distance(f, n);
      if (dp > settings.transitionHistDistance &&
          dn > settings.transitionHistDistance) {
        return out(FrameReject.transition);
      }
    }

    parts['lumaSweetSpot'] = _lumaSweetSpot(f.meanLuma);
    parts['variance'] = _ratio01(f.lumaVariance, settings.varianceReference);
    parts['edge'] = _clamp01(f.edgeEnergy);
    parts['centerBias'] =
        _centerBias(f.timeMs, segmentStartMs, segmentEndMs);

    return FrameScore(
      total: _weighted(parts),
      reject: FrameReject.none,
      parts: parts,
    );
  }

  static double _clamp01(double v) {
    if (!v.isFinite) return 0.0;
    if (v <= 0.0) return 0.0;
    if (v >= 1.0) return 1.0;
    return v;
  }

  static double _ratio01(double v, double ref) {
    if (!ref.isFinite || !(ref > 0.0)) return 0.0;
    return _clamp01(v / ref);
  }

  /// 甜点区间闭区间 [0.25,0.78] 满分；外部线性衰减，0.0 与 1.0 处归零。
  static double _lumaSweetSpot(double l) {
    if (l >= _lumaLow && l <= _lumaHigh) return 1.0;
    if (l < _lumaLow) return _clamp01(l / _lumaLow);
    return _clamp01((1.0 - l) / (1.0 - _lumaHigh));
  }

  /// 段中心 = start + (end-start)/2；halfSpan<=0 的单点段恒给 1.0。
  static double _centerBias(int t, int start, int end) {
    final half = (end - start) / 2.0;
    if (!half.isFinite || !(half > 0.0)) return 1.0;
    final center = start + half;
    final d = (t - center).abs() / half;
    return _clamp01(1.0 - d);
  }

  /// 权重和 <=0 或含非有限值时按等权；负权重视为 0。
  double _weighted(Map<String, double> p) {
    final w = <String, double>{
      'lumaSweetSpot': weights.lumaSweetSpot,
      'variance': weights.variance,
      'edge': weights.edge,
      'centerBias': weights.centerBias,
    };
    var sum = 0.0;
    for (final v in w.values) {
      if (v.isFinite && v > 0.0) sum += v;
    }
    var total = 0.0;
    if (sum.isFinite && sum > 0.0) {
      for (final key in w.keys) {
        final ww = w[key]!;
        if (ww.isFinite && ww > 0.0) {
          total += ww * p[key]! / sum;
        }
      }
    } else {
      final each = 1.0 / w.length;
      for (final key in w.keys) {
        total += p[key]! * each;
      }
    }
    return _clamp01(total);
  }
}
