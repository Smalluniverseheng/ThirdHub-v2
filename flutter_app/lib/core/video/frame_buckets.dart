// file: lib/core/video/frame_buckets.dart

import 'frame_feature.dart';
import 'frame_selector.dart';

/// 把一段时长切成 n 个等长桶，每桶各选代表帧（进度条预览条带用）。
///
/// 桶边界左闭右开 [k*dur/n, (k+1)*dur/n)，最后一桶右端闭合，
/// 因此 timeMs < 0 或 >= totalDurationMs 的帧直接丢弃且不报错。
List<FrameSelection> selectPerBucket(
  List<FrameFeature> frames,
  int bucketCount,
  int totalDurationMs,
  SelectionConfig cfg,
) {
  if (bucketCount <= 0 || totalDurationMs <= 0) {
    return const <FrameSelection>[];
  }

  final grouped = List<List<FrameFeature>>.generate(
    bucketCount,
    (_) => <FrameFeature>[],
  );

  for (final f in frames) {
    if (f.timeMs < 0 || f.timeMs >= totalDurationMs) continue;
    final idx = (f.timeMs * bucketCount) ~/ totalDurationMs;
    final k = idx >= bucketCount ? bucketCount - 1 : idx;
    grouped[k].add(f);
  }

  final out = <FrameSelection>[];
  for (final bucket in grouped) {
    if (bucket.isEmpty) {
      out.add(FrameSelection(
        picked: const <FrameFeature>[],
        rejected: const <FrameReject>[],
        usedFallback: false,
      ));
      continue;
    }
    out.add(selectRepresentativeFrames(bucket, cfg));
  }
  return List<FrameSelection>.unmodifiable(out);
}
