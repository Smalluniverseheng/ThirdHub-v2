// file: lib/core/image/prefetch_plan.dart
// TH-032 图片预热计划：纯 Dart，仅用 dart:core 自带的 List/Map/MapEntry。
// 不 import package:flutter，不依赖任何第三方包，不下载任何东西。

enum PrefetchTier { aboveFold, aheadOfScroll, behindScroll }

enum ScrollDirection { up, down, idle }

class ViewportWindow {
  final int firstIndex;
  final int lastIndex;
  final int itemCount;

  const ViewportWindow({
    required this.firstIndex,
    required this.lastIndex,
    required this.itemCount,
  });
}

class ScrollSample {
  final int firstIndex;
  final int lastIndex;
  final int velocityPxPerSec;
  final int atMs;

  const ScrollSample({
    required this.firstIndex,
    required this.lastIndex,
    required this.velocityPxPerSec,
    required this.atMs,
  });
}

class PrefetchRequest {
  final String key;
  final int index;
  final PrefetchTier tier;
  final int priority;

  const PrefetchRequest({
    required this.key,
    required this.index,
    required this.tier,
    required this.priority,
  });

  @override
  bool operator ==(Object other) {
    return other is PrefetchRequest && other.key == key;
  }

  @override
  int get hashCode => _hashString(key);

  static int _hashString(String s) {
    // 标准库没有 Object.hash，这里手写 31 进位哈希，避免版本敏感 API。
    int h = 0;
    for (int i = 0; i < s.length; i++) {
      h = ((h * 31) + s.codeUnitAt(i)) & 0x7fffffff;
    }
    return h;
  }
}

class PrefetchPlan {
  final List<PrefetchRequest> requests;
  final ScrollDirection direction;
  final bool reversed;

  const PrefetchPlan({
    required this.requests,
    required this.direction,
    required this.reversed,
  });
}

class _Candidate {
  final String key;
  final int index;
  final PrefetchTier tier;
  final int distance;

  const _Candidate(this.key, this.index, this.tier, this.distance);
}

class PrefetchPlanner {
  static const int _fastVelocityThreshold = 1200;

  final int lookAhead;
  final int lookBehind;
  final int historySize;

  final List<ScrollSample> _history = <ScrollSample>[];

  PrefetchPlanner({
    required this.lookAhead,
    required this.lookBehind,
    int historySize = 3,
  }) : this.historySize = historySize < 1 ? 1 : historySize;

  PrefetchPlan plan({
    required ViewportWindow window,
    required ScrollSample sample,
    required bool Function(String key) isCached,
    required String Function(int index) keyOf,
  }) {
    _record(sample);
    final List<ScrollSample> hist = List<ScrollSample>.unmodifiable(_history);
    final ScrollDirection direction = _directionOf(sample, hist);
    final bool reversed = _wasReversal(sample, hist, direction);

    // UI 层瞬态：空列表 / 反序窗口不抛异常，直接返回空计划。
    if (window.itemCount <= 0) {
      return const PrefetchPlan(
        requests: const <PrefetchRequest>[],
        direction: ScrollDirection.idle,
        reversed: false,
      );
    }

    int f = window.firstIndex;
    int l = window.lastIndex;
    // 标准库没有 clampToRange，这里用三元表达式替代。
    f = f < 0 ? 0 : (f > window.itemCount - 1 ? window.itemCount - 1 : f);
    l = l < 0 ? 0 : (l > window.itemCount - 1 ? window.itemCount - 1 : l);
    if (f > l) {
      return PrefetchPlan(
        requests: const <PrefetchRequest>[],
        direction: direction,
        reversed: reversed,
      );
    }

    final List<_Candidate> candidates = <_Candidate>[];
    for (int i = f; i <= l; i++) {
      final String k = keyOf(i);
      if (isCached(k)) continue;
      candidates.add(_Candidate(k, i, PrefetchTier.aboveFold, i - f));
    }

    final int speed = sample.velocityPxPerSec < 0
        ? -sample.velocityPxPerSec
        : sample.velocityPxPerSec;
    int aheadCount = speed >= _fastVelocityThreshold ? lookAhead * 2 : lookAhead;
    if (aheadCount > lookAhead * 2) aheadCount = lookAhead * 2;
    if (aheadCount < 0) aheadCount = 0;
    int behindCount = lookBehind < 0 ? 0 : lookBehind;

    void addRange(
      int from,
      int to,
      PrefetchTier tier,
      int Function(int index) distanceOf,
    ) {
      for (int i = from; i <= to; i++) {
        if (i < 0 || i > window.itemCount - 1) continue;
        final String k = keyOf(i);
        if (isCached(k)) continue;
        candidates.add(_Candidate(k, i, tier, distanceOf(i)));
      }
    }

    if (direction == ScrollDirection.down) {
      addRange(l + 1, l + aheadCount, PrefetchTier.aheadOfScroll, (int i) => i - l);
      addRange(f - behindCount, f - 1, PrefetchTier.behindScroll, (int i) => f - i);
    } else if (direction == ScrollDirection.up) {
      addRange(f - aheadCount, f - 1, PrefetchTier.aheadOfScroll, (int i) => f - i);
      addRange(l + 1, l + behindCount, PrefetchTier.behindScroll, (int i) => i - l);
    } else {
      // 静止：不猜方向，两侧都按 lookBehind 给 aheadOfScroll。
      addRange(f - behindCount, f - 1, PrefetchTier.aheadOfScroll, (int i) => f - i);
      addRange(l + 1, l + behindCount, PrefetchTier.aheadOfScroll, (int i) => i - l);
    }

    // 去重：同一 key 只留最高档（tier 数值最小），同档取距离近、index 小。
    final Map<String, _Candidate> best = <String, _Candidate>{};
    for (final _Candidate c in candidates) {
      final _Candidate? old = best[c.key];
      if (old == null || _isBetter(c, old)) best[c.key] = c;
    }

    final List<_Candidate> list = best.values.toList();
    list.sort(_compareCandidate);

    final List<PrefetchRequest> requests = <PrefetchRequest>[];
    for (int i = 0; i < list.length; i++) {
      final _Candidate c = list[i];
      // 标准库没有稳定排名生成器，这里直接用排序后的下标作最终排序分。
      requests.add(PrefetchRequest(
        key: c.key,
        index: c.index,
        tier: c.tier,
        priority: i,
      ));
    }

    return PrefetchPlan(
      requests: List<PrefetchRequest>.unmodifiable(requests),
      direction: direction,
      reversed: reversed,
    );
  }

  void _record(ScrollSample s) {
    // 同一 atMs 视为同一次采样：覆盖而不是追加，保证同输入重复 plan 幂等。
    if (_history.isNotEmpty && _history[_history.length - 1].atMs == s.atMs) {
      _history[_history.length - 1] = s;
      return;
    }
    _history.add(s);
    while (_history.length > historySize) {
      _history.removeAt(0);
    }
  }

  ScrollDirection _directionOf(ScrollSample current, List<ScrollSample> hist) {
    if (hist.isEmpty) return ScrollDirection.idle;
    // 采样不足时没有中位数可用，只能用首末差做引导（标准库没有中位数 API）。
    if (hist.length < 3) {
      final int d = current.firstIndex - hist[0].firstIndex;
      if (d > 0) return ScrollDirection.down;
      if (d < 0) return ScrollDirection.up;
      return ScrollDirection.idle;
    }
    // 三角权重（中心样本更重且左右对称）：比"最后两帧差值"更能压住 20px 抖动。
    final List<MapEntry<int, int>> entries = <MapEntry<int, int>>[];
    int total = 0;
    for (int i = 0; i < hist.length; i++) {
      final int edge = i < hist.length - 1 - i ? i : hist.length - 1 - i;
      final int w = 1 + edge;
      entries.add(MapEntry<int, int>(hist[i].firstIndex, w));
      total += w;
    }
    entries.sort((MapEntry<int, int> a, MapEntry<int, int> b) =>
        a.key.compareTo(b.key));
    final int half = (total + 1) ~/ 2;
    int acc = 0;
    int median = entries[0].key;
    for (final MapEntry<int, int> e in entries) {
      acc += e.value;
      if (acc >= half) {
        median = e.key;
        break;
      }
    }
    final int d = current.firstIndex - median;
    if (d > 0) return ScrollDirection.down;
    if (d < 0) return ScrollDirection.up;
    return ScrollDirection.idle;
  }

  bool _wasReversal(
    ScrollSample current,
    List<ScrollSample> hist,
    ScrollDirection direction,
  ) {
    if (hist.length < 2 || direction == ScrollDirection.idle) return false;
    final int delta = current.firstIndex - hist[hist.length - 2].firstIndex;
    if (delta == 0) return false;
    if (delta > 0) return direction == ScrollDirection.up;
    return direction == ScrollDirection.down;
  }

  bool _isBetter(_Candidate a, _Candidate b) {
    if (a.tier.index != b.tier.index) return a.tier.index < b.tier.index;
    if (a.distance != b.distance) return a.distance < b.distance;
    return a.index < b.index;
  }

  int _compareCandidate(_Candidate a, _Candidate b) {
    if (a.tier.index != b.tier.index) return a.tier.index - b.tier.index;
    if (a.distance != b.distance) return a.distance - b.distance;
    if (a.index != b.index) return a.index - b.index;
    return a.key.compareTo(b.key);
  }
}
