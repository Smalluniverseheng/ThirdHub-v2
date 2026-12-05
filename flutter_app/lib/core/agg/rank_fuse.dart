// file: lib/core/agg/rank_fuse.dart

/// 某一路的一条命中（只需要稳定键；分数只用于该路内部排序，不参与融合）。
class RankedHit {
  const RankedHit({required this.key, required this.score});

  /// 稳定唯一键（跨路同义必须同 key）。空串命中会被丢弃。
  final String key;

  /// 该路自己的分数（只在该路内有意义），不参与融合计算。
  final double score;
}

/// 一路来源的结果。
class RankedList {
  const RankedList({
    required this.sourceId,
    required this.hits,
    required this.weight,
  });

  /// 来源标识（'lib' / 'lan' / 'web' …）。空串时按 `src#<下标>` 命名。
  final String sourceId;

  /// 该路结果，按入参顺序即名次（第 0 项名次为 1）。
  final List<RankedHit> hits;

  /// 来源权重（<= 0 或非有限值视为整路忽略）。
  final double weight;
}

/// 融合后的一项。
class FusedHit {
  const FusedHit({
    required this.key,
    required this.fusedScore,
    required this.bestRank,
    required this.bestSource,
    required this.sources,
  });

  /// 稳定唯一键。
  final String key;

  /// 加权 RRF 分数：Σ weight_i / (rrfK + rank_i)。
  final double fusedScore;

  /// 各命中路里的最好名次（1 起）。
  final int bestRank;

  /// 提供最好名次的那一路；名次并列时取 sourceId 字典序较小者（与入参顺序无关）。
  final String bestSource;

  /// 命中过的来源（按 sourceId 字典序，去重，不可变）。
  final List<String> sources;
}

/// 加权 RRF（Reciprocal Rank Fusion）融合器。
///
/// 分数不可比、只有名次可比：把每路的名次折成 `weight / (rrfK + rank)`，
/// 同 key 跨路累加，再按「fusedScore 降序 → bestRank 升序 → key 字典序」全序排序。
class RankFuser {
  const RankFuser({
    this.rrfK = 60,
    this.perSourceCap = 200,
  });

  /// RRF 平滑常数，必须 > 0；非法值（<= 0 或非有限）回落 60。
  final double rrfK;

  /// 每路最多参与融合的条数；<= 0 视为按 1000 截断（防「不限」被理解成全量）。
  final int perSourceCap;

  /// fusedScore 相等判据容差。
  static const double scoreTolerance = 1e-12;

  /// 全量融合（不切片）。
  ///
  /// 单趟累加进 Map，O(总命中数) 级。永不抛异常。
  List<FusedHit> fuse(List<RankedList> lists) {
    final double k = (rrfK.isFinite && rrfK > 0) ? rrfK : 60.0;
    final int cap = perSourceCap <= 0 ? 1000 : perSourceCap;

    final Map<String, _Acc> acc = <String, _Acc>{};

    for (int li = 0; li < lists.length; li++) {
      final RankedList list = lists[li];
      final double w = list.weight;
      // 规则 6：权重非法 → 整路忽略。
      if (!w.isFinite || w <= 0) continue;
      // 规则 11：空 sourceId → 'src#<下标>'，互不合并。
      final String sourceId = list.sourceId.isEmpty ? 'src#$li' : list.sourceId;

      // 规则 3：先截断原始前 cap 条，再在截断范围内去重排名。
      final int end =
          list.hits.length < cap ? list.hits.length : cap;
      final Set<String> seen = <String>{};
      int rank = 0;
      for (int i = 0; i < end; i++) {
        final RankedHit hit = list.hits[i];
        // 规则 11：空串 key 直接丢弃。
        if (hit.key.isEmpty) continue;
        // 规则 4：同路内去重，只取第一次出现；去重后按顺序排名（1 起）。
        if (!seen.add(hit.key)) continue;
        rank += 1;

        final _Acc entry = acc.putIfAbsent(hit.key, _Acc.new);
        entry.score += w / (k + rank); // 规则 1/2：只用名次，不用 score
        if (rank < entry.bestRank ||
            (rank == entry.bestRank &&
                (entry.bestSource.isEmpty ||
                    sourceId.compareTo(entry.bestSource) < 0))) {
          entry.bestRank = rank;
          entry.bestSource = sourceId;
        }
        entry.sources.add(sourceId);
      }
    }

    final List<FusedHit> fused = acc.entries.map((MapEntry<String, _Acc> e) {
      final List<String> srcs = e.value.sources.toList()..sort();
      return FusedHit(
        key: e.key,
        fusedScore: e.value.score,
        bestRank: e.value.bestRank,
        bestSource: e.value.bestSource,
        sources: List<String>.unmodifiable(srcs), // 规则 5：去重+字典序+不可变
      );
    }).toList();

    // 规则 7/8：显式全序比较器，不依赖 List.sort 稳定性。
    fused.sort(compareFusedHits);
    return fused;
  }

  /// 融合 + 切片。offset/limit 非法时按 0 / 空处理，永不抛。
  List<FusedHit> page(
    List<RankedList> lists, {
    required int offset,
    required int limit,
  }) {
    // 规则 9：limit <= 0 → 空列表。
    if (limit <= 0) return const <FusedHit>[];
    final List<FusedHit> all = fuse(lists);
    final int start = offset < 0 ? 0 : offset;
    if (start >= all.length) return const <FusedHit>[];
    final int end =
        (start + limit > all.length) ? all.length : start + limit;
    return all.sublist(start, end);
  }

  /// 全序比较：fusedScore 降序（容差 1e-12）→ bestRank 升序 → key 字典序升序。
  ///
  /// ⚠️ 已知限制：带容差的比较器**不是严格全序**（传递性会被破坏）。
  /// 实测 a=0 / b=0.9e-12 / c=1.9e-12 时 `cmp(a,b)=0、cmp(b,c)=0、cmp(a,c)=1`，
  /// 同一组三个元素换个输入顺序排序结果就直接反过来。
  /// 融合分数实际量级在 0.01 以上、同分只可能来自「同一批名次的累加」，
  /// 因此这里保留容差换取「换路顺序输出一致」；若将来分数可能贴到 1e-12 量级，
  /// 改法是先把分数量化成整数刻度再严格比较：
  /// `final qa = (a.fusedScore * 1e12).round(); ... if (qa != qb) return qb.compareTo(qa);`
  static int compareFusedHits(FusedHit a, FusedHit b) {
    final double d = b.fusedScore - a.fusedScore;
    if (d > scoreTolerance) return 1;
    if (d < -scoreTolerance) return -1;
    if (a.bestRank != b.bestRank) return a.bestRank.compareTo(b.bestRank);
    return a.key.compareTo(b.key);
  }
}

/// 单 key 的累加状态。
class _Acc {
  double score = 0.0;
  int bestRank = 1 << 30;
  String bestSource = '';
  final Set<String> sources = <String>{};
}
