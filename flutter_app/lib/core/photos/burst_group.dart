// file: lib/core/photos/burst_group.dart

/// 一组（一个场景）
class BurstGroup {
  const BurstGroup({
    required this.photoIds,    // 组内成员 id，按 (takenAtMs, id) 升序
    required this.bestId,      // 代表帧 id；组内只有 1 张时就是它自己
    required this.isBurst,     // photoIds.length >= minBurstSize
    required this.bestScore,   // 代表帧得分，0.0~1.0
  });

  final List<String> photoIds;
  final String bestId;
  final bool isBurst;
  final double bestScore;
}

/// 单张照片的处置结论
class PhotoDecision {
  const PhotoDecision({
    required this.id,
    required this.keep,        // 是否保留在时间线上
    required this.groupIndex,  // 属于第几组（0 基），不参与分组时为 -1
    required this.isBest,
    required this.score,
    this.reason,               // 'single' / 'burst-best' / 'burst-worse' / 'dark' / null
  });

  final String id;
  final bool keep;
  final int groupIndex;
  final bool isBest;
  final double score;
  final String? reason;
}

class BurstResult {
  const BurstResult({
    required this.groups,
    required this.decisions,   // 与**排序后**的入参同序
    required this.badHashes,   // hashHex 非法（长度不对/非 hex）的 id，升序
  });

  final List<BurstGroup> groups;
  final List<PhotoDecision> decisions;
  final List<String> badHashes;

  /// 保留张数（keep == true 的数量）
  int get keptCount {
    int count = 0;
    for (final PhotoDecision d in decisions) {
      if (d.keep) count++;
    }
    return count;
  }
}
