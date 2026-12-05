// file: lib/core/paging/page_merge.dart

/// 一条列表项的最小抽象（分页只需要稳定键 + 位置戳）。
class PageRow {
  const PageRow({required this.key, required this.sortStamp});
  final String key; // 稳定唯一键
  final int sortStamp; // 服务端排序戳（越大越靠前；用于判断"新数据插入头部"）
}

/// 一页响应。
class PageResponse {
  const PageResponse({
    required this.generation, // 该请求发起时的代次
    required this.requestCursor,
    required this.rows,
    required this.nextCursor, // null = 到底
    required this.ok,
  });
  final int generation;
  final String? requestCursor;
  final List<PageRow> rows;
  final String? nextCursor;
  final bool ok;
}

enum MergeAction { append, prepend, replace, ignore }

class MergeOutcome {
  const MergeOutcome({
    required this.action,
    required this.rows, // 合并后的完整列表（永不 null）
    required this.nextCursor,
    required this.hasMore,
    required this.added,
    required this.removed, // 被更新的同键版本替换掉的旧版本数
    required this.reason, // 'ok' | 'stale-generation' | 'stale-cursor' | 'failed' | 'bad-input'
  });
  final MergeAction action;
  final List<PageRow> rows;
  final String? nextCursor;
  final bool hasMore;
  final int added;
  final int removed;
  final String reason;
}

/// 内部条目：携带到达序号，用于 (sortStamp desc, 到达序 asc) 的显式二级排序，
/// 不依赖 List.sort 的稳定性。
class _Entry {
  const _Entry(this.row, this.seq);
  final PageRow row;
  final int seq;
}

/// 分页合并器（有状态）。
///
/// 显式维护四要素：代次 generation → 游标 nextCursor → 去重键集合 → 已加载区间，
/// 乱序/过期响应按闸门整包丢弃。
class PageMerger {
  PageMerger({int pageSize = 20}) : pageSize = pageSize < 1 ? 20 : pageSize;

  final int pageSize;

  int _generation = 0;
  List<_Entry> _entries = <_Entry>[];
  String? _nextCursor;
  bool _hasMore = true;
  int _nextSeq = 0;

  /// 当前代次。刷新时 +1；任何 generation < 当前值的响应一律丢弃。
  int get generation => _generation;

  List<PageRow> get rows =>
      List<PageRow>.unmodifiable(_entries.map((e) => e.row));

  String? get nextCursor => _nextCursor;

  bool get hasMore => _hasMore;

  /// 发起刷新：代次 +1、清空已加载区间、游标回到 null。
  /// 返回新的代次，调用方带着它去请求第一页。
  int beginRefresh() {
    _generation += 1;
    _entries = <_Entry>[];
    _nextCursor = null;
    _hasMore = true; // 到底语义可逆：新代次恢复 hasMore
    return _generation;
  }

  /// 本地删除（乐观更新）：返回被删掉的条数。
  /// 只动 rows，不改 nextCursor / hasMore（继续按服务端游标翻页）。
  int removeWhere(bool Function(PageRow) test) {
    final before = _entries.length;
    _entries = _entries.where((e) => !test(e.row)).toList();
    return before - _entries.length;
  }

  /// 应用一页响应。永不抛异常。
  MergeOutcome apply(PageResponse resp) {
    // 闸门 1：代次（优先级最高，过期请求的失败也无意义）。
    // resp.generation < 0 时只要当前代次 >= 0 也必然命中本分支，不会抛。
    if (resp.generation < _generation) {
      return _reject('stale-generation');
    }
    // 闸门 2：失败。
    if (!resp.ok) {
      return _reject('failed');
    }
    // 闸门 3：游标。空串游标按 null 处理。
    final String? reqCursor = _normCursor(resp.requestCursor);
    final bool cursorMatch = reqCursor == _nextCursor;
    // 例外：requestCursor == null 且 rows 为空 → 合法首屏/空页。
    final bool emptyFirstScreen = reqCursor == null && resp.rows.isEmpty;
    if (!cursorMatch && !emptyFirstScreen) {
      return _reject('stale-cursor');
    }

    // 过滤坏条目：空串 key 直接剔除，不参与 added/removed 计数。
    final List<PageRow> valid = <PageRow>[];
    var badItems = 0;
    for (final PageRow r in resp.rows) {
      if (r.key.isEmpty) {
        badItems += 1;
      } else {
        valid.add(r);
      }
    }
    final String reason = badItems > 0 ? 'bad-input' : 'ok';

    // 空页语义（规则 8）：
    // - rows 空 + nextCursor null  → 到底，hasMore=false，added=0；
    // - rows 空 + nextCursor 非空 → 后端在翻空页，不覆盖游标，append，added=0。
    if (resp.rows.isEmpty) {
      final String? respNext = _normCursor(resp.nextCursor);
      if (respNext == null) {
        _nextCursor = null;
        _hasMore = false;
      }
      // respNext 非空：游标与 hasMore 均保持原值。
      return MergeOutcome(
        action: MergeAction.append,
        rows: rows,
        nextCursor: _nextCursor,
        hasMore: _hasMore,
        added: 0,
        removed: 0,
        reason: reason,
      );
    }

    // 首屏 / 刚刷新：状态里没有任何行 → replace（优先级高于 prepend/append）。
    if (_entries.isEmpty) {
      final List<_Entry> fresh = <_Entry>[
        for (final PageRow r in valid) _Entry(r, _nextSeq++),
      ];
      final _DedupResult d = _dedupAndSort(fresh);
      _entries = d.entries;
      _nextCursor = _normCursor(resp.nextCursor);
      _hasMore = _nextCursor != null;
      return MergeOutcome(
        action: MergeAction.replace,
        rows: rows,
        nextCursor: _nextCursor,
        hasMore: _hasMore,
        added: valid.length,
        removed: d.removed,
        reason: reason,
      );
    }

    // 常规合并：旧区间在前（到达序小），新页在后（到达序大）；
    // 同 key 后者覆盖前者，再按 (sortStamp desc, 到达序 asc) 全序排列。
    final String originalFirstKey = _entries.first.row.key;
    final List<_Entry> combined = <_Entry>[
      ..._entries,
      for (final PageRow r in valid) _Entry(r, _nextSeq++),
    ];
    final _DedupResult d = _dedupAndSort(combined);
    _entries = d.entries;
    _nextCursor = _normCursor(resp.nextCursor);
    _hasMore = _nextCursor != null;

    // prepend 判定：响应第一条在最终列表里的位置 < 原首条的位置。
    MergeAction action = MergeAction.append;
    if (valid.isNotEmpty) {
      final String firstNewKey = valid.first.key;
      final int idxNew = _indexOfKey(firstNewKey);
      final int idxOrig = _indexOfKey(originalFirstKey);
      if (idxNew >= 0 && (idxOrig < 0 || idxNew < idxOrig)) {
        action = MergeAction.prepend;
      }
    }

    return MergeOutcome(
      action: action,
      rows: rows,
      nextCursor: _nextCursor,
      hasMore: _hasMore,
      added: valid.length,
      removed: d.removed,
      reason: reason,
    );
  }

  int _indexOfKey(String key) {
    for (var i = 0; i < _entries.length; i++) {
      if (_entries[i].row.key == key) return i;
    }
    return -1;
  }

  /// 先按 key 去重（到达序大的覆盖到达序小的），再按
  /// (sortStamp desc, 到达序 asc) 显式全序排序。返回 removed = 被覆盖消失的旧版本数。
  _DedupResult _dedupAndSort(List<_Entry> input) {
    final Map<String, _Entry> byKey = <String, _Entry>{};
    var removed = 0;
    for (final _Entry e in input) {
      if (byKey.containsKey(e.row.key)) removed += 1;
      byKey[e.row.key] = e; // 后到的覆盖先到的
    }
    final List<_Entry> merged = byKey.values.toList()
      ..sort((a, b) {
        final int byStamp = b.row.sortStamp.compareTo(a.row.sortStamp);
        if (byStamp != 0) return byStamp;
        return a.seq.compareTo(b.seq); // 相同戳：先到先居前
      });
    return _DedupResult(merged, removed);
  }

  MergeOutcome _reject(String reason) => MergeOutcome(
        action: MergeAction.ignore,
        rows: rows, // 原样返回，状态一字节不改
        nextCursor: _nextCursor,
        hasMore: _hasMore,
        added: 0,
        removed: 0,
        reason: reason,
      );

  static String? _normCursor(String? c) =>
      (c == null || c.isEmpty) ? null : c;
}

class _DedupResult {
  const _DedupResult(this.entries, this.removed);
  final List<_Entry> entries;
  final int removed;
}

