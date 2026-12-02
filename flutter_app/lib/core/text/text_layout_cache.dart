// file: lib/core/text/text_layout_cache.dart

import 'text_scale_key.dart';

/// 一次文本布局的结果（由上层 layout 回调算出后塞回来）
class TextLayoutEntry {
  const TextLayoutEntry({
    required this.lineCount,
    required this.height,
    required this.maxIntrinsicWidth,
    required this.computedAtMs,
  });

  final int lineCount;
  final double height;
  final double maxIntrinsicWidth;
  final int computedAtMs;

  /// 脏值判定：负行数 / NaN / 无穷 / 负高度 一律不让进缓存。
  bool get isSane =>
      lineCount >= 0 &&
      !height.isNaN &&
      !height.isInfinite &&
      height >= 0 &&
      !maxIntrinsicWidth.isNaN &&
      !maxIntrinsicWidth.isInfinite;

  @override
  String toString() =>
      'TextLayoutEntry(lines: $lineCount, height: $height, '
      'maxIntrinsicWidth: $maxIntrinsicWidth, computedAtMs: $computedAtMs)';
}

class _Slot {
  _Slot({required this.key, required this.entry, required this.stale});

  final TextScaleKey key;
  TextLayoutEntry entry;
  bool stale;
}

class TextLayoutCache {
  TextLayoutCache({this.maxEntries = 2000, this.maxTotalHeight = 0.0});

  /// >0：按条数做 LRU；<=0：不限条数（不是禁用缓存）
  final int maxEntries;

  /// >0：再按 height 总和做第二道配额；<=0：不做高度配额
  final double maxTotalHeight;

  /// 默认 Map 字面量即 LinkedHashMap：插入序 = LRU 序（头最旧、尾最新）
  final Map<String, _Slot> _slots = <String, _Slot>{};

  TextScaleKey _currentKey = TextScaleKey.of(1.0);

  double _totalHeight = 0.0;
  int _hits = 0;
  int _misses = 0;
  int _rejected = 0;

  int get length => _slots.length;

  int get hits => _hits;

  int get misses => _misses;

  /// 被 put 拒收的脏 entry 数（诊断用）
  int get rejected => _rejected;

  /// hits/(hits+misses)，分母 0 返回 0.0（不能是 NaN）
  double get hitRate {
    final int total = _hits + _misses;
    if (total == 0) {
      return 0.0;
    }
    return _hits / total;
  }

  int get staleCount {
    int n = 0;
    for (final _Slot slot in _slots.values) {
      if (slot.stale) {
        n++;
      }
    }
    return n;
  }

  /// 当前缓存里的高度总和（配额诊断用）
  double get totalHeight => _totalHeight;

  String _composeKey(String text, double width, TextScaleKey key) {
    // 脏宽度先归零，避免 NaN/负值把同一段文本拆成很多条
    final double w = (!width.isFinite || width < 0) ? 0.0 : width;
    // width 量化到 0.1：320.0001 与 320.0 必须同一条
    return '${key.quantized}|${w.toStringAsFixed(1)}|$text';
  }

  /// 取缓存；未命中返回 null。stale 条目仍可读（上层要先读完再 sweep）。
  TextLayoutEntry? get(String text, double width, TextScaleKey key) {
    final String k = _composeKey(text, width, key);
    final _Slot? slot = _slots.remove(k);
    if (slot == null) {
      _misses++;
      return null;
    }
    _hits++;
    _slots[k] = slot; // 重新插入到尾部 = 刷新 recency
    return slot.entry;
  }

  /// 写缓存。同一 (text,width,key) 已存在时覆盖并刷新 recency。
  void put(String text, double width, TextScaleKey key, TextLayoutEntry entry) {
    if (!entry.isSane) {
      _rejected++; // 脏值直接拒收，不抛异常
      return;
    }
    final String k = _composeKey(text, width, key);
    final _Slot? old = _slots.remove(k);
    if (old != null) {
      _totalHeight -= old.entry.height;
    }
    // 只有"原本就 stale"的槽位才可能保留 stale 标记；
    // 且仅当新 key 与当前生效 key 不等价时才保留——否则说明又回到了旧字号，直接复活。
    final bool wasStale = old?.stale ?? false;
    final bool stale = wasStale && !key.sameAs(_currentKey);

    _slots[k] = _Slot(key: key, entry: entry, stale: stale);
    _totalHeight += entry.height;

    _evictForCount();
    _evictForHeight();
  }

  /// 字号整体变了：只保留与新 key "等价" 的条目，其余标记为 stale。
  /// 返回本次被标记的条数。不删条目——上层可能要先读完再放。
  int invalidateForScale(TextScaleKey newKey) {
    _currentKey = newKey;
    int marked = 0;
    // 只改 slot 的标记位、不改 Map 结构，所以没有 ConcurrentModification 风险
    for (final _Slot slot in _slots.values) {
      if (slot.key.sameAs(newKey)) {
        // 与新字号等价的条目：保持原样（已 stale 的也不自动复活，
        // 否则"再来一次仍然恢复旧状态"会破坏幂等；复活只发生在 put 时）
        continue;
      }
      if (!slot.stale) {
        slot.stale = true;
        marked++;
      }
    }
    return marked; // 重复调用返回 0（已是 stale 的不再计数）
  }

  /// 立即丢弃所有 stale 条目，返回丢弃数
  int sweepStale() {
    final List<String> doomed = <String>[];
    _slots.forEach((String k, _Slot slot) {
      if (slot.stale) {
        doomed.add(k);
      }
    });
    // 先收集后删除：边遍历边 remove 会抛 ConcurrentModificationError
    for (final String k in doomed) {
      final _Slot? removed = _slots.remove(k);
      if (removed != null) {
        _totalHeight -= removed.entry.height;
      }
    }
    return doomed.length;
  }

  /// 精确清空（销毁/换主题才用）
  void clear() {
    _slots.clear();
    _totalHeight = 0.0;
  }

  void _evictOldest() {
    if (_slots.isEmpty) {
      return;
    }
    final String oldestKey = _slots.keys.first;
    final _Slot? removed = _slots.remove(oldestKey);
    if (removed != null) {
      _totalHeight -= removed.entry.height;
    }
  }

  void _evictForCount() {
    if (maxEntries <= 0) {
      return; // 不限条数
    }
    while (_slots.length > maxEntries && _slots.isNotEmpty) {
      _evictOldest();
    }
  }

  void _evictForHeight() {
    if (maxTotalHeight <= 0) {
      return;
    }
    // 保留最后 1 条：单条就超配额时它必须留得住，其余全部淘汰。
    // 1e-9 是浮点累加的容差，避免 100.00000000000001 > 100 触发误淘汰。
    while (_totalHeight > maxTotalHeight + 1e-9 && _slots.length > 1) {
      _evictOldest();
    }
  }
}
