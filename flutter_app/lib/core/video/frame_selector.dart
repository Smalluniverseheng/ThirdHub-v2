// file: lib/core/video/frame_selector.dart

import 'frame_feature.dart';
import 'frame_scoring.dart';

class SelectionConfig {
  const SelectionConfig({
    this.maxPicked = 1,
    this.minGapMs = 0,
    this.minScore = 0.0,
    this.allowFallback = true,
  });

  /// 该段最多选几张；<=0 时返回空且不降级。
  final int maxPicked;

  /// 已选帧之间的最小时间差，ms；<=0 表示不约束。
  final int minGapMs;

  /// 低于此分不选。
  final double minScore;

  /// 全被淘汰时是否降级选"最不差"的一张。
  final bool allowFallback;
}

class FrameSelection {
  FrameSelection({
    required List<FrameFeature> picked,
    required List<FrameReject> rejected,
    required this.usedFallback,
  })  : picked = List<FrameFeature>.unmodifiable(picked),
        rejected = List<FrameReject>.unmodifiable(rejected);

  /// 按 timeMs 升序。
  final List<FrameFeature> picked;

  /// 与输入同序的淘汰原因；选中项为 none。
  final List<FrameReject> rejected;

  final bool usedFallback;
}

class _Candidate {
  const _Candidate(this.feature, this.score);
  final FrameFeature feature;
  final double score;
}

/// 贪心 + 间隔约束：按分数降序，同分按 timeMs 升序，结果可复现。
///
/// [scorer] 为可选注入点，便于单测固定权重；默认行为不依赖外部状态。
FrameSelection selectRepresentativeFrames(
  List<FrameFeature> frames,
  SelectionConfig cfg, {
  FrameScorer scorer = const FrameScorer(),
}) {
  if (frames.isEmpty) {
    return FrameSelection(
      picked: const <FrameFeature>[],
      rejected: const <FrameReject>[],
      usedFallback: false,
    );
  }

  var startMs = frames.first.timeMs;
  var endMs = frames.first.timeMs;
  for (final f in frames) {
    if (f.timeMs < startMs) startMs = f.timeMs;
    if (f.timeMs > endMs) endMs = f.timeMs;
  }

  final rejected = List<FrameReject>.filled(frames.length, FrameReject.none);
  final totals = List<double>.filled(frames.length, 0.0);
  final candidates = <_Candidate>[];

  for (var i = 0; i < frames.length; i++) {
    final f = frames[i];
    final prev = i > 0 ? frames[i - 1] : null;
    final next = i + 1 < frames.length ? frames[i + 1] : null;
    final s = scorer.scoreWithNeighbors(
      f,
      prev,
      next,
      segmentStartMs: startMs,
      segmentEndMs: endMs,
    );
    totals[i] = s.total;
    rejected[i] = s.reject;
    if (s.reject == FrameReject.none) {
      candidates.add(_Candidate(f, s.total));
    }
  }

  candidates.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    return a.feature.timeMs.compareTo(b.feature.timeMs);
  });

  final minScore = cfg.minScore.isFinite ? cfg.minScore : 0.0;
  final minGap = cfg.minGapMs > 0 ? cfg.minGapMs : 0;
  final pickedTimes = <int>[];
  final picked = <FrameFeature>[];

  if (cfg.maxPicked > 0) {
    for (final c in candidates) {
      if (picked.length >= cfg.maxPicked) break;
      if (c.score < minScore) continue;
      if (minGap > 0) {
        var tooClose = false;
        for (final t in pickedTimes) {
          if ((t - c.feature.timeMs).abs() < minGap) {
            tooClose = true;
            break;
          }
        }
        if (tooClose) continue;
      }
      picked.add(c.feature);
      pickedTimes.add(c.feature.timeMs);
    }
  }

  var usedFallback = false;
  if (picked.isEmpty && cfg.maxPicked > 0 && cfg.allowFallback) {
    var bestIndex = -1;
    var bestScore = double.negativeInfinity;
    for (var i = 0; i < frames.length; i++) {
      final f = frames[i];
      if (!f.isWellFormed) continue;
      final t = totals[i];
      if (bestIndex < 0 ||
          t > bestScore ||
          (t == bestScore && f.timeMs < frames[bestIndex].timeMs)) {
        bestIndex = i;
        bestScore = t;
      }
    }
    if (bestIndex >= 0) {
      picked.add(frames[bestIndex]);
      rejected[bestIndex] = FrameReject.none;
      usedFallback = true;
    }
  }

  picked.sort((a, b) => a.timeMs.compareTo(b.timeMs));

  return FrameSelection(
    picked: picked,
    rejected: rejected,
    usedFallback: usedFallback,
  );
}
