// file: lib/core/photos/burst_deduper.dart

import 'burst_config.dart';
import 'burst_group.dart';

class BurstDeduper {
  const BurstDeduper({this.config = const BurstConfig()});

  final BurstConfig config;

  // 每次运算都走安全副本，外部传入的非法配置不会污染判定。
  BurstConfig get _cfg => config.sanitized;

  /// 64 位十六进制 → 汉明距离；任一非法返回 -1（不抛）。
  /// 按无符号位串逐 4 位比较，只数低 hashBits 位；不把 16 进制串解析成有符号整数。
  int hamming(String a, String b) => _hammingBits(a, b, _cfg.hashBits);

  /// 单张打分，0.0~1.0（见规则 5）。
  double score(PhotoPrint p) {
    final BurstConfig c = _cfg;
    final double luma = _finite(p.luma);
    final double sat = _finite(p.saturation);
    final double sharp = _finite(p.sharpness);

    final double exposureRaw = 1.0 - ((luma - c.targetLuma).abs() * 2.0);
    final double exposure =
        exposureRaw.isFinite ? _clampD(exposureRaw, 0.0, 1.0) : 0.0;
    final double satBonus = 0.1 * _clampD(sat, 0.0, 1.0);
    final double raw =
        c.sharpnessWeight * sharp + c.exposureWeight * exposure + satBonus;
    if (!raw.isFinite) return 0.0;
    return _clampD(raw / 1.1, 0.0, 1.0);
  }

  BurstResult run(List<PhotoPrint> photos) {
    final BurstConfig c = _cfg;
    final List<PhotoPrint> sorted = List<PhotoPrint>.from(photos);
    sorted.sort((PhotoPrint a, PhotoPrint b) {
      final int byTime = a.takenAtMs.compareTo(b.takenAtMs);
      if (byTime != 0) return byTime;
      return a.id.compareTo(b.id);
    });

    // groups 内放排序后下标，天然保持 (takenAtMs, id) 升序。
    final List<List<int>> groups = <List<int>>[];
    final List<int> groupOf = List<int>.filled(sorted.length, -1);
    final Set<String> bad = <String>{};

    for (int i = 0; i < sorted.length; i++) {
      final PhotoPrint p = sorted[i];
      if (!_validHash(p.hashHex)) bad.add(p.id);

      bool startsNew = true;
      if (groups.isNotEmpty) {
        final PhotoPrint prev = sorted[i - 1];
        final PhotoPrint first = sorted[groups.last.first];
        final int dt = p.takenAtMs - prev.takenAtMs;
        final int gap = dt < 0 ? 0 : dt; // 规则 3：负差按 0
        final int dPrev = _hammingBits(prev.hashHex, p.hashHex, c.hashBits);
        final int dFirst = _hammingBits(first.hashHex, p.hashHex, c.hashBits);
        startsNew = !(gap <= c.burstWindowMs &&
            dPrev >= 0 &&
            dPrev <= c.simThreshold &&
            dFirst >= 0 &&
            dFirst <= c.driftCap);
      }

      if (startsNew) {
        groups.add(<int>[i]);
      } else {
        groups.last.add(i);
      }
      groupOf[i] = groups.length - 1;
    }

    final List<double> scores = <double>[];
    for (final PhotoPrint p in sorted) {
      scores.add(score(p));
    }

    final List<BurstGroup> outGroups = <BurstGroup>[];
    final List<int> bestOfGroup = <int>[];
    final List<bool> burstOfGroup = <bool>[];

    for (final List<int> g in groups) {
      int best = g.first;
      for (int k = 1; k < g.length; k++) {
        final int idx = g[k];
        final double s = scores[idx];
        final double bs = scores[best];
        if (s > bs) {
          best = idx;
        } else if (s == bs) {
          // 平票：takenAtMs 小者胜；再平票：id 字典序小者胜。
          final int byTime =
              sorted[idx].takenAtMs.compareTo(sorted[best].takenAtMs);
          if (byTime < 0 ||
              (byTime == 0 && sorted[idx].id.compareTo(sorted[best].id) < 0)) {
            best = idx;
          }
        }
      }

      final bool isBurst = g.length >= c.minBurstSize;
      bestOfGroup.add(best);
      burstOfGroup.add(isBurst);
      outGroups.add(BurstGroup(
        photoIds: List<String>.unmodifiable(<String>[
          for (final int idx in g) sorted[idx].id,
        ]),
        bestId: sorted[best].id,
        isBurst: isBurst,
        bestScore: scores[best],
      ));
    }

    final List<PhotoDecision> decisions = <PhotoDecision>[];
    for (int i = 0; i < sorted.length; i++) {
      final int gi = groupOf[i];
      final bool isBurst = burstOfGroup[gi];
      final bool isBest = isBurst && i == bestOfGroup[gi];
      bool keep;
      String reason;
      if (!isBurst) {
        keep = true;
        reason = 'single';
        // 极暗兜底只作用于单张非连拍；连拍组里的暗帧保持 burst-worse。
        if (groups[gi].length == 1 && sorted[i].luma < 0.04) {
          keep = false;
          reason = 'dark';
        }
      } else if (isBest) {
        keep = true;
        reason = 'burst-best';
      } else {
        keep = false;
        reason = 'burst-worse';
      }

      decisions.add(PhotoDecision(
        id: sorted[i].id,
        keep: keep,
        groupIndex: gi,
        isBest: isBest,
        score: scores[i],
        reason: reason,
      ));
    }

    final List<String> badList = bad.toList()..sort();
    return BurstResult(
      groups: List<BurstGroup>.unmodifiable(outGroups),
      decisions: List<PhotoDecision>.unmodifiable(decisions),
      badHashes: List<String>.unmodifiable(badList),
    );
  }
}

// 逐字符校验：恰好 16 个 [0-9a-fA-F]，不用正则也可避免额外依赖。
bool _validHash(String h) {
  if (h.length != 16) return false;
  for (int i = 0; i < 16; i++) {
    final int c = h.codeUnitAt(i);
    final bool digit = c >= 0x30 && c <= 0x39;
    final bool lower = c >= 0x61 && c <= 0x66;
    final bool upper = c >= 0x41 && c <= 0x46;
    if (!digit && !lower && !upper) return false;
  }
  return true;
}

int _hexValue(int c) {
  if (c <= 0x39) return c - 0x30;
  if (c >= 0x61) return c - 0x61 + 10;
  return c - 0x41 + 10;
}

// 每个字符 4 位，从最低半字节往高位扫；移位只在 0..3，避开 1<<63 溢出成负数。
int _hammingBits(String a, String b, int bits) {
  if (!_validHash(a) || !_validHash(b)) return -1;
  int diff = 0;
  for (int i = 0; i < 16; i++) {
    final int nibbleBase = (15 - i) * 4;
    if (nibbleBase >= bits) continue;
    final int x = _hexValue(a.codeUnitAt(i)) ^ _hexValue(b.codeUnitAt(i));
    for (int j = 0; j < 4; j++) {
      if (nibbleBase + j >= bits) break;
      if ((x & (1 << j)) != 0) diff++;
    }
  }
  return diff;
}

double _finite(double value) => value.isFinite ? value : 0.0;

double _clampD(double value, double lo, double hi) {
  if (value.isNaN) return lo;
  if (value < lo) return lo;
  if (value > hi) return hi;
  return value;
}
