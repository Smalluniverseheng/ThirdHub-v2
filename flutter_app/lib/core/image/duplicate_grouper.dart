// file: lib/core/image/duplicate_grouper.dart

import 'perceptual_hash.dart';

class HashItem {
  const HashItem({
    required this.id,
    required this.hash,
    required this.pixelCount,
    this.takenAtMs,
  });

  final String id;
  final int hash;
  final int pixelCount; // 用来选"留哪张"
  final int? takenAtMs;

  @override
  String toString() => 'HashItem($id, ${hash.toRadixString(16)}, $pixelCount, $takenAtMs)';
}

class DuplicateGroup {
  DuplicateGroup({
    required List<HashItem> members,
    required this.keeper,
    required this.worstDistance,
  }) : members = List<HashItem>.unmodifiable(members);

  final List<HashItem> members; // members.first == keeper
  final HashItem keeper;
  final int worstDistance; // 组内与 keeper 的最大距离

  /// 略：pixelCount 之和 - keeper.pixelCount（不是真实字节数）。
  int get savedBytesEstimate =>
      members.fold<int>(0, (sum, item) => sum + item.pixelCount) - keeper.pixelCount;

  @override
  String toString() =>
      'DuplicateGroup(${members.map((m) => m.id).join(",")}; '
      'keeper=${keeper.id}; worst=$worstDistance)';
}

/// 并查集：路径压缩 + 按秩合并。传递闭包只能由它保证，与比较顺序无关。
class _UnionFind {
  _UnionFind(int n)
      : _parent = List<int>.generate(n, (i) => i),
        _rank = List<int>.filled(n, 0);

  final List<int> _parent;
  final List<int> _rank;

  int find(int x) {
    var root = x;
    while (_parent[root] != root) {
      root = _parent[root];
    }
    while (_parent[x] != x) {
      final next = _parent[x];
      _parent[x] = root;
      x = next;
    }
    return root;
  }

  void union(int a, int b) {
    var ra = find(a);
    var rb = find(b);
    if (ra == rb) return;
    if (_rank[ra] < _rank[rb]) {
      final tmp = ra;
      ra = rb;
      rb = tmp;
    }
    _parent[rb] = ra;
    if (_rank[ra] == _rank[rb]) _rank[ra]++;
  }
}

/// keeper 规则的唯一来源，返回负数表示 a 优于 b：
/// pixelCount 大者胜 → takenAtMs 更早者胜 → id 字典序小者胜。
/// takenAtMs 为 null 视为"时间未知"，晚于任何非空时间；都 null 时再比 id。
int _compareKeeper(HashItem a, HashItem b) {
  final byPixels = b.pixelCount.compareTo(a.pixelCount);
  if (byPixels != 0) return byPixels;
  final at = a.takenAtMs;
  final bt = b.takenAtMs;
  if (at == null && bt != null) return 1;
  if (at != null && bt == null) return -1;
  if (at != null && bt != null) {
    final byTime = at.compareTo(bt);
    if (byTime != 0) return byTime;
  }
  return a.id.compareTo(b.id);
}

/// 分桶规则：bucketKey = (hash >> 48) & 0xFFFF（即 bit 48..63，高 16 位），
/// 只有同桶才两两比较；桶按 key 升序处理，桶内按 id 升序（再按 hash、pixelCount 兜底）排序，
/// 只取前 maxBucketScan 个候选，因此截断与遍历顺序无关。
/// maxBucketScan <= 0 按 1 处理；截断只影响比较集、不影响成员资格，所以不会丢项。
/// threshold >= 64 时任意两项距离都 <= 64，直接全并，绕过分桶漏连。
List<DuplicateGroup> groupDuplicates(
  List<HashItem> items, {
  int threshold = 10,
  bool rotationInvariant = false,
  int maxBucketScan = 64,
}) {
  if (items.isEmpty) return const <DuplicateGroup>[];
  final effectiveThreshold = threshold < 0 ? 0 : (threshold > 64 ? 64 : threshold);
  final scanLimit = maxBucketScan < 1 ? 1 : maxBucketScan;
  final copy = List<HashItem>.from(items); // 不改入参
  final uf = _UnionFind(copy.length);

  int distance(int a, int b) =>
      rotationInvariant ? minRotationDistance(a, b) : hammingDistance(a, b);

  if (effectiveThreshold == 64) {
    for (int i = 1; i < copy.length; i++) {
      uf.union(0, i);
    }
  } else {
    final buckets = <int, List<int>>{};
    for (int i = 0; i < copy.length; i++) {
      final key = (copy[i].hash >> 48) & 0xFFFF;
      (buckets[key] ??= <int>[]).add(i);
    }
    final keys = buckets.keys.toList()..sort();
    for (final key in keys) {
      final idx = List<int>.from(buckets[key]!);
      idx.sort((a, b) {
        final byId = copy[a].id.compareTo(copy[b].id);
        if (byId != 0) return byId;
        final byHash = copy[a].hash.compareTo(copy[b].hash);
        if (byHash != 0) return byHash;
        return copy[a].pixelCount.compareTo(copy[b].pixelCount);
      });
      final limit = idx.length < scanLimit ? idx.length : scanLimit;
      final scanned = idx.sublist(0, limit);
      for (int i = 0; i < scanned.length; i++) {
        for (int j = i + 1; j < scanned.length; j++) {
          if (distance(copy[scanned[i]].hash, copy[scanned[j]].hash) <= effectiveThreshold) {
            uf.union(scanned[i], scanned[j]);
          }
        }
      }
    }
  }

  final byRoot = <int, List<HashItem>>{};
  for (int i = 0; i < copy.length; i++) {
    (byRoot[uf.find(i)] ??= <HashItem>[]).add(copy[i]);
  }

  final groups = <DuplicateGroup>[];
  for (final members in byRoot.values) {
    members.sort((a, b) => a.id.compareTo(b.id)); // 余下成员按 id 升序
    var keeper = members.first;
    for (final m in members.skip(1)) {
      if (_compareKeeper(m, keeper) < 0) keeper = m;
    }
    final ordered = <HashItem>[keeper];
    for (final m in members) {
      if (!identical(m, keeper)) ordered.add(m);
    }
    var worst = 0;
    for (final m in ordered) {
      final d = distance(keeper.hash, m.hash);
      if (d > worst) worst = d;
    }
    groups.add(DuplicateGroup(members: ordered, keeper: keeper, worstDistance: worst));
  }
  groups.sort((a, b) => a.keeper.id.compareTo(b.keeper.id));
  return groups;
}

/// 分位数口径：排序后线性插值取 p50/p95；
/// 阈值取相邻样本最大间隙的中点（双峰样本里正好落在两峰之间），
/// 无显著间隙（<2）时退化为 p50/p95 的中点。空样本返回 (0, 0, 0)。
({int threshold, double p50, double p95}) suggestThreshold(List<int> sampleDistances) {
  if (sampleDistances.isEmpty) return (threshold: 0, p50: 0.0, p95: 0.0);
  final sorted = List<int>.from(sampleDistances)..sort();

  double quantile(double p) {
    final pos = (sorted.length - 1) * p;
    final lo = pos.floor();
    final hi = pos.ceil();
    if (lo == hi) return sorted[lo].toDouble();
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
  }

  final p50 = quantile(0.5);
  final p95 = quantile(0.95);
  var gap = 0;
  var mid = 0.0;
  for (int i = 1; i < sorted.length; i++) {
    final g = sorted[i] - sorted[i - 1];
    if (g > gap) {
      gap = g;
      mid = (sorted[i - 1] + sorted[i]) / 2.0;
    }
  }
  final raw = gap >= 2 ? mid : (p50 + p95) / 2.0;
  final clamped = raw < 0 ? 0.0 : (raw > 64 ? 64.0 : raw);
  return (threshold: clamped.round(), p50: p50, p95: p95);
}
