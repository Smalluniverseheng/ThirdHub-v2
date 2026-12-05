// file: lib/core/layout/masonry_layout.dart

/// 瀑布流布局求解器：纯 Dart、无 Flutter / dart:io / 时间 / 随机依赖。
///
/// 坐标原点在左上角，y 向下增长。内部所有长度都是「微单位」整数
/// （1 px = 64 微单位），对外出口才转 `double`，因此不存在浮点累加漂移。

/// 1 像素对应的微单位数。
const int kMicroUnitsPerPixel = 64;

/// 像素 -> 微单位整数（1/64 px 量化）。非有限值返回 0，由调用方净化。
int quantizeToMicros(double pixels) {
  if (!pixels.isFinite) return 0;
  return (pixels * kMicroUnitsPerPixel).round();
}

/// 微单位整数 -> 像素。
double microsToPixels(int micros) => micros / kMicroUnitsPerPixel;

/// 不可变矩形值对象（不依赖 `dart:ui` 的 `Rect`）。
class MasonryRect {
  const MasonryRect({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final double x;
  final double y;
  final double width;
  final double height;

  double get right => x + width;
  double get bottom => y + height;

  /// 逐位相等（不做 epsilon 容忍，坐标是确定性的量化结果）。
  bool sameAs(MasonryRect other) =>
      x == other.x && y == other.y && width == other.width && height == other.height;

  @override
  bool operator ==(Object other) => other is MasonryRect && sameAs(other);

  @override
  int get hashCode => Object.hash(x, y, width, height);

  @override
  String toString() =>
      'MasonryRect(x: $x, y: $y, w: $width, h: $height)';
}

/// 布局输入条目：稳定 id + 期望高度（像素）。
class MasonryItem {
  const MasonryItem({required this.id, required this.height});

  final String id;
  final double height;

  @override
  String toString() => 'MasonryItem($id, $height)';
}

/// 布局输出条目：不可变，携带最终 (列, x, y, w, h)。
class LayoutEntry {
  const LayoutEntry({
    required this.id,
    required this.index,
    required this.column,
    required this.rect,
  });

  final String id;

  /// 在条目序列中的位置（顺序 = 内容顺序，布局不改变它）。
  final int index;
  final int column;
  final MasonryRect rect;

  double get x => rect.x;
  double get y => rect.y;
  double get width => rect.width;
  double get height => rect.height;

  @override
  bool operator ==(Object other) =>
      other is LayoutEntry &&
      other.id == id &&
      other.index == index &&
      other.column == column &&
      other.rect == rect;

  @override
  int get hashCode => Object.hash(id, index, column, rect);

  @override
  String toString() => 'LayoutEntry(#$index "$id" col=$column $rect)';
}

/// 单次写操作的结果。失败时 [ok] 为 false 且 [reason] 非空，状态不变。
class LayoutChange {
  const LayoutChange._({
    required this.ok,
    this.reason,
    this.entries = const <LayoutEntry>[],
    this.shifted = const <LayoutEntry>[],
    this.rejectedItems = 0,
  });

  /// 成功。[entries] 是本次新增/删除的条目，[shifted] 是因本次操作位移的条目。
  factory LayoutChange.ok({
    List<LayoutEntry> entries = const <LayoutEntry>[],
    List<LayoutEntry> shifted = const <LayoutEntry>[],
  }) =>
      LayoutChange._(ok: true, entries: entries, shifted: shifted);

  /// 失败（原子回滚）。[rejectedItems] 记入 [MasonryLayout.rejectedCount]。
  factory LayoutChange.rejected(String reason, {int rejectedItems = 1}) =>
      LayoutChange._(ok: false, reason: reason, rejectedItems: rejectedItems);

  final bool ok;
  final String? reason;
  final List<LayoutEntry> entries;
  final List<LayoutEntry> shifted;
  final int rejectedItems;

  /// 本次写入的主条目（新增的 / 被删除的）。
  LayoutEntry? get entry => entries.isEmpty ? null : entries.first;

  @override
  String toString() => ok
      ? 'LayoutChange.ok(entry: $entry, shifted: ${shifted.length})'
      : 'LayoutChange.rejected($reason)';
}

/// 全量重排报告。
class ReflowReport {
  const ReflowReport({required this.movedCount, this.moved = const <LayoutEntry>[]});

  final int movedCount;

  /// 分配结果（列或 y）发生变化的条目。
  final List<LayoutEntry> moved;

  static const ReflowReport none = ReflowReport(movedCount: 0);

  @override
  String toString() => 'ReflowReport(moved: $movedCount)';
}

class _Node {
  _Node({
    required this.id,
    required this.hMicros,
    required this.col,
    required this.yMicros,
  });

  final String id;
  final int hMicros;
  int col;
  int yMicros;
}

class _ColStats {
  const _ColStats(this.heights, this.counts);

  final List<int> heights;
  final List<int> counts;
}

/// 瀑布流布局器。可变状态 + 不可变出口；所有运算走整数微单位。
class MasonryLayout {
  /// 构造：入口净化（规则 1）。视口非法时得到一个「空布局」。
  factory MasonryLayout({
    required double viewportWidth,
    int columnCount = 2,
    double gutter = 0.0,
    double verticalGap = 0.0,
    double minItemHeight = 1.0,
    int maxItems = 5000,
  }) {
    var badColumns = 0;
    var cols = columnCount;
    if (cols <= 0) {
      cols = 1;
      badColumns = 1;
    }
    final valid = viewportWidth.isFinite && viewportWidth > 0.0;
    final width = valid ? viewportWidth : 0.0;

    var gapPx = gutter;
    if (!gapPx.isFinite || gapPx < 0.0) gapPx = 0.0;
    if (valid && gapPx >= width) gapPx = width * 0.5;

    var vGap = verticalGap;
    if (!vGap.isFinite || vGap < 0.0) vGap = 0.0;

    var minH = minItemHeight;
    if (!minH.isFinite || minH <= 0.0) minH = 1.0;

    var capacity = maxItems;
    if (capacity <= 0) capacity = 1;

    final layout = MasonryLayout._raw(
      viewportValid: valid,
      viewportWidth: width,
      columnCount: cols,
      gutter: gapPx,
      verticalGap: vGap,
      minItemHeight: minH,
      maxItems: capacity,
    );
    layout._badColumnCount = badColumns;
    return layout;
  }

  /// 零条目、各列高为 0 的空布局（等价于 `viewportWidth <= 0` 的净化结果）。
  factory MasonryLayout.empty() =>
      MasonryLayout(viewportWidth: 0.0, columnCount: 1);

  MasonryLayout._raw({
    required this.viewportValid,
    required this.viewportWidth,
    required this.columnCount,
    required this.gutter,
    required this.verticalGap,
    required this.minItemHeight,
    required this.maxItems,
  })  : _heights = List<int>.filled(columnCount, 0, growable: true),
        _counts = List<int>.filled(columnCount, 0, growable: true),
        _minMicros = quantizeToMicros(minItemHeight) < 1
            ? 1
            : quantizeToMicros(minItemHeight) {
    _recomputeGeometry();
  }

  /// 视口是否合法。非法时布局恒为空，任何写入都被拒绝。
  final bool viewportValid;
  final double viewportWidth;

  /// 当前列数（`<= 0` 已在入口净化为 1）。
  int columnCount;

  /// 净化后的列间隔（`>= 0`，且 `< viewportWidth`）。
  final double gutter;
  final double verticalGap;
  final double minItemHeight;
  final int maxItems;

  final List<_Node> _items = <_Node>[];
  final List<int> _heights;
  final List<int> _counts;
  final int _minMicros;

  int _colWidthMicros = 0;
  int _gutterMicros = 0;
  int _gapMicros = 0;

  int _badColumnCount = 0;
  int _badHeight = 0;
  int _clampedNegative = 0;
  int _rejected = 0;
  int _submitted = 0;
  String? _lastReason;

  // ---------------------------------------------------------------- 只读视图

  /// 累计提交条目数（= [placed] + [rejectedCount]），单调口径，不含删除回退。
  int get itemCount => _submitted;

  /// 当前实际放置的条目数。
  int get placed => _items.length;

  /// 累计被拒绝的条目数（批次原子拒绝按条目数计）。
  int get rejectedCount => _rejected;

  int get badColumnCount => _badColumnCount;
  int get badHeight => _badHeight;
  int get clampedNegative => _clampedNegative;

  /// 最近一次拒绝原因，成功写入后清空。
  String? get lastRejectionReason => _lastReason;

  bool get isEmpty => _items.isEmpty;

  /// 量化后的列宽（像素），所有列等宽。
  double get columnWidth => microsToPixels(_colWidthMicros);

  int get columnWidthMicros => _colWidthMicros;

  /// 实际生效的列间隔（极端窄视口下会被压缩以保证不越界）。
  double get effectiveGutter => microsToPixels(_gutterMicros);

  /// 各列最终高度（像素）。
  List<double> get columnHeights =>
      List<double>.unmodifiable(_heights.map(microsToPixels));

  /// 各列最终高度（微单位整数），恒等式 ② 用它做精确比较。
  List<int> get columnHeightMicros =>
      List<int>.unmodifiable(List<int>.from(_heights));

  int columnHeightMicrosAt(int col) =>
      (col < 0 || col >= _heights.length) ? 0 : _heights[col];

  /// 当前布局快照（按内容顺序）。
  List<LayoutEntry> get entries {
    final out = <LayoutEntry>[];
    for (var i = 0; i < _items.length; i++) {
      out.add(_entry(_items[i], i));
    }
    return List<LayoutEntry>.unmodifiable(out);
  }

  LayoutEntry? entryAt(int index) {
    if (index < 0 || index >= _items.length) return null;
    return _entry(_items[index], index);
  }

  List<String> get ids => List<String>.unmodifiable(_items.map((n) => n.id));

  // ---------------------------------------------------------------- 写操作

  /// 追加到末尾：只给新条目分配列与 y，已有条目逐位不变（规则 5）。
  LayoutChange append(MasonryItem item) => _placeAt(_items.length, item);

  /// 在 [index] 处插入：列选择只看 index 之前的列高，index 之后同列条目下移。
  LayoutChange insertAt(int index, MasonryItem item) => _placeAt(index, item);

  /// 批量追加，全成功或全回滚（规则 8）。
  LayoutChange appendBatch(List<MasonryItem> items) {
    if (items.isEmpty) return LayoutChange.ok();
    if (!viewportValid) return _reject('invalid-viewport', items.length);
    if (_items.length + items.length > maxItems) {
      return _reject('max-items', items.length);
    }
    if (_submitted + items.length < 0) {
      return _reject('negative-item-count', items.length);
    }

    final temp = _copy();
    for (var i = 0; i < items.length; i++) {
      final change = temp._placeAt(temp._items.length, items[i]);
      if (!change.ok) {
        return _reject(change.reason ?? 'batch-item-rejected', items.length);
      }
    }
    if (temp._items.length > maxItems || temp._submitted < 0) {
      return _reject('batch-overflow', items.length);
    }

    final oldLength = _items.length;
    _adopt(temp);
    final added = <LayoutEntry>[];
    for (var i = oldLength; i < _items.length; i++) {
      added.add(_entry(_items[i], i));
    }
    _lastReason = null;
    return LayoutChange.ok(entries: List<LayoutEntry>.unmodifiable(added));
  }

  /// 删除并回填（规则 7）：后续同列条目上移，不重新平衡。
  LayoutChange removeAt(int index) {
    if (index < 0 || index >= _items.length) {
      return LayoutChange.rejected('index-out-of-range');
    }
    final node = _items[index];
    final col = node.col;
    final countBefore = _counts[col];
    final withdraw = node.hMicros + (countBefore > 1 ? _gapMicros : 0);
    final raw = _heights[col] - withdraw;
    if (raw < 0) _clampedNegative++;

    final tail = <_Node>[];
    for (var i = index; i < _items.length; i++) {
      tail.add(_items[i]);
    }
    final tailBefore = <int>[for (final n in tail) n.yMicros];

    _items.removeAt(index);
    _repack();

    final shifted = <LayoutEntry>[];
    for (var i = 0; i < tail.length; i++) {
      if (tail[i].yMicros != tailBefore[i]) {
        shifted.add(_entry(tail[i], index + i));
      }
    }
    if (_submitted > 0) _submitted--;
    _lastReason = null;
    return LayoutChange.ok(
      entries: <LayoutEntry>[_entry(node, index)],
      shifted: List<LayoutEntry>.unmodifiable(shifted),
    );
  }

  /// 显式全量重排（规则 9）：只有这里和 [setColumnCount] 会重新分配列。
  ReflowReport reflowAll() {
    if (_items.isEmpty) {
      _repack();
      return ReflowReport.none;
    }
    final oldCols = <int>[for (final n in _items) n.col];
    final oldYs = <int>[for (final n in _items) n.yMicros];

    final heights = List<int>.filled(columnCount, 0);
    final counts = List<int>.filled(columnCount, 0);
    for (final node in _items) {
      final col = _pickColumn(heights);
      node.col = col;
      if (counts[col] > 0) heights[col] += _gapMicros;
      heights[col] += node.hMicros;
      counts[col]++;
    }
    _repack();

    final moved = <LayoutEntry>[];
    for (var i = 0; i < _items.length; i++) {
      if (_items[i].col != oldCols[i] || _items[i].yMicros != oldYs[i]) {
        moved.add(_entry(_items[i], i));
      }
    }
    return ReflowReport(movedCount: moved.length, moved: List<LayoutEntry>.unmodifiable(moved));
  }

  /// 改变列数：顺序与内容不变，自动 reflow 一次并返回位移条目数（规则 10）。
  ReflowReport setColumnCount(int n) {
    var target = n;
    if (target <= 0) {
      target = 1;
      _badColumnCount++;
    }
    if (target == columnCount) return ReflowReport.none;
    columnCount = target;
    _heights.length = 0;
    _counts.length = 0;
    for (var i = 0; i < columnCount; i++) {
      _heights.add(0);
      _counts.add(0);
    }
    _recomputeGeometry();
    return reflowAll();
  }

  // ---------------------------------------------------------------- 校验

  /// 该列是否「密实」：逐条 y 递推严格等于 Σ 高度 + gap，末端等于列高（规则 11）。
  bool verifyDense(int col) {
    if (col < 0 || col >= columnCount) return false;
    var expected = 0;
    var count = 0;
    for (final node in _items) {
      if (node.col != col) continue;
      if (count > 0) expected += _gapMicros;
      if (node.yMicros != expected) return false;
      expected += node.hMicros;
      count++;
    }
    return expected == _heights[col];
  }

  /// 所有条目坐标不越界。
  bool verifyBounds() {
    if (!viewportValid) return _items.isEmpty;
    final limit = viewportWidth + 1e-9;
    for (final node in _items) {
      if (node.col < 0 || node.col >= columnCount) return false;
      final x = microsToPixels(_xMicros(node.col));
      if (x < 0.0) return false;
      if (x + columnWidth > limit) return false;
      if (node.yMicros < 0) return false;
    }
    return true;
  }

  /// 恒等式 ① + ② + 密实 + 不越界 的联合检查。
  bool verifyInvariants() {
    if (_submitted != _items.length + _rejected) return false;
    if (!verifyBounds()) return false;
    for (var col = 0; col < columnCount; col++) {
      var sum = 0;
      var count = 0;
      for (final node in _items) {
        if (node.col != col) continue;
        sum += node.hMicros;
        count++;
      }
      final expected = count == 0 ? 0 : sum + _gapMicros * (count - 1);
      if (expected != _heights[col]) return false;
      if (!verifyDense(col)) return false;
    }
    return true;
  }

  // ---------------------------------------------------------------- 内部

  List<int> get _columnHeightsView => _heights;

  LayoutChange _reject(String reason, int count) {
    _rejected += count;
    _submitted += count;
    _lastReason = reason;
    return LayoutChange.rejected(reason, rejectedItems: count);
  }

  LayoutChange _placeAt(int index, MasonryItem item) {
    if (!viewportValid) return _reject('invalid-viewport', 1);
    if (_items.length >= maxItems) return _reject('max-items', 1);

    var at = index;
    if (at < 0) at = 0;
    if (at > _items.length) at = _items.length;

    final malformed = !item.height.isFinite || item.height <= 0.0;
    var h = malformed ? _minMicros : quantizeToMicros(item.height);
    if (h < _minMicros) h = _minMicros;
    if (malformed) _badHeight++;

    final stats = _prefixStats(at);
    final col = _pickColumn(stats.heights);
    final y = stats.counts[col] > 0 ? stats.heights[col] + _gapMicros : 0;
    final node = _Node(id: item.id, hMicros: h, col: col, yMicros: y);

    final tail = <_Node>[];
    for (var i = at; i < _items.length; i++) {
      tail.add(_items[i]);
    }
    final tailBefore = <int>[for (final n in tail) n.yMicros];

    _items.insert(at, node);
    _repack();

    final shifted = <LayoutEntry>[];
    for (var i = 0; i < tail.length; i++) {
      if (tail[i].yMicros != tailBefore[i]) {
        shifted.add(_entry(tail[i], at + 1 + i));
      }
    }
    _submitted++;
    _lastReason = null;
    return LayoutChange.ok(
      entries: <LayoutEntry>[_entry(node, at)],
      shifted: List<LayoutEntry>.unmodifiable(shifted),
    );
  }

  /// index 之前的列高与前缀计数 —— 中间插入的列选择只允许看这里（规则 6）。
  _ColStats _prefixStats(int index) {
    final heights = List<int>.filled(columnCount, 0);
    final counts = List<int>.filled(columnCount, 0);
    final limit = index > _items.length ? _items.length : index;
    for (var i = 0; i < limit; i++) {
      final node = _items[i];
      final col = node.col;
      if (counts[col] > 0) heights[col] += _gapMicros;
      heights[col] += node.hMicros;
      counts[col]++;
    }
    return _ColStats(heights, counts);
  }

  /// `(height, columnIndex)` 字典序取最小 —— 并列必取索引小（规则 4）。
  int _pickColumn(List<int> heights) {
    var best = 0;
    for (var c = 1; c < heights.length; c++) {
      final h = heights[c];
      final bestH = heights[best];
      if (h < bestH || (h == bestH && c < best)) best = c;
    }
    return best;
  }

  /// 规范化重建：按内容顺序把每列 y 重新压紧，纯整数运算，幂等。
  void _repack() {
    if (!viewportValid) {
      for (var i = 0; i < _heights.length; i++) {
        _heights[i] = 0;
        _counts[i] = 0;
      }
      return;
    }
    for (var i = 0; i < _heights.length; i++) {
      _heights[i] = 0;
      _counts[i] = 0;
    }
    for (final node in _items) {
      final col = node.col;
      if (col < 0 || col >= columnCount) {
        node.col = 0;
        node.yMicros = 0;
        continue;
      }
      if (_counts[col] > 0) _heights[col] += _gapMicros;
      node.yMicros = _heights[col];
      _heights[col] += node.hMicros;
      _counts[col]++;
    }
  }

  int _xMicros(int col) =>
      col <= 0 ? 0 : col * (_colWidthMicros + _gutterMicros);

  LayoutEntry _entry(_Node node, int index) => LayoutEntry(
        id: node.id,
        index: index,
        column: node.col,
        rect: MasonryRect(
          x: microsToPixels(_xMicros(node.col)),
          y: microsToPixels(node.yMicros),
          width: microsToPixels(_colWidthMicros),
          height: microsToPixels(node.hMicros),
        ),
      );

  /// 列宽量化到 1/64 px，并在取整后做一次上界修正，保证不越界（规则 2）。
  void _recomputeGeometry() {
    _gapMicros = quantizeToMicros(verticalGap);
    if (!viewportValid) {
      _colWidthMicros = 0;
      _gutterMicros = 0;
      return;
    }
    final total = quantizeToMicros(viewportWidth);
    var gm = quantizeToMicros(gutter);
    if (gm < 0) gm = 0;
    if (columnCount > 1 && total - gm * (columnCount - 1) < columnCount) {
      gm = total > columnCount ? (total - columnCount) ~/ (columnCount - 1) : 0;
    }
    _gutterMicros = gm;
    final available = total - gm * (columnCount - 1);
    var q = available <= 0 ? 0 : (available / columnCount).round();
    if (q < 0) q = 0;
    while (q > 0 && (columnCount - 1) * (gm + q) + q > total) {
      q--;
    }
    _colWidthMicros = q;
  }

  MasonryLayout _copy() {
    final clone = MasonryLayout._raw(
      viewportValid: viewportValid,
      viewportWidth: viewportWidth,
      columnCount: columnCount,
      gutter: gutter,
      verticalGap: verticalGap,
      minItemHeight: minItemHeight,
      maxItems: maxItems,
    );
    clone._colWidthMicros = _colWidthMicros;
    clone._gutterMicros = _gutterMicros;
    clone._gapMicros = _gapMicros;
    clone._badColumnCount = _badColumnCount;
    clone._badHeight = _badHeight;
    clone._clampedNegative = _clampedNegative;
    clone._rejected = _rejected;
    clone._submitted = _submitted;
    clone._lastReason = _lastReason;
    for (final node in _items) {
      clone._items.add(_Node(
        id: node.id,
        hMicros: node.hMicros,
        col: node.col,
        yMicros: node.yMicros,
      ));
    }
    clone._repack();
    return clone;
  }

  void _adopt(MasonryLayout other) {
    _items
      ..clear()
      ..addAll(other._items);
    _heights
      ..clear()
      ..addAll(other._heights);
    _counts
      ..clear()
      ..addAll(other._counts);
    columnCount = other.columnCount;
    _colWidthMicros = other._colWidthMicros;
    _gutterMicros = other._gutterMicros;
    _gapMicros = other._gapMicros;
    _badColumnCount = other._badColumnCount;
    _badHeight = other._badHeight;
    _clampedNegative = other._clampedNegative;
    _rejected = other._rejected;
    _submitted = other._submitted;
    _lastReason = other._lastReason;
  }

  @override
  String toString() => 'MasonryLayout(cols: $columnCount, placed: $placed, '
      'heights: ${_columnHeightsView.map(microsToPixels).toList()})';
}
