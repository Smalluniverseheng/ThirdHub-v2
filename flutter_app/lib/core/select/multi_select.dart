// file: lib/core/select/multi_select.dart

/// 列表里的一条，key 必须全局唯一且稳定。
class SelectableItem {
  const SelectableItem({required this.key, this.selectable = true});

  /// 全局唯一且稳定的标识；空串属于脏数据，所有入口一律忽略。
  final String key;

  /// 为 false 时任何路径都不会把它放进选中集合（但仍可作为区间里的"洞"被跳过）。
  final bool selectable;

  @override
  String toString() => 'SelectableItem($key, selectable: $selectable)';
}

/// 一份不可变的选中快照（对外只读，绝不把内部 Set 直接吐出去）。
class SelectionSnapshot {
  const SelectionSnapshot({
    required this.selected,
    required this.anchor,
    required this.count,
    required this.full,
  });

  /// 空快照，供初始态与测试复用。
  static const SelectionSnapshot empty = SelectionSnapshot(
    selected: <String>{},
    anchor: null,
    count: 0,
    full: false,
  );

  /// [Set.unmodifiable] 生成的副本：外部对它 add/remove 只会抛错，动不到控制器。
  final Set<String> selected;

  /// 区间锚点（key），可能指向一个当前已被取消选中的条目。
  final String? anchor;

  /// 恒等于 `selected.length`。
  final int count;

  /// 是否已达上限；`maxSelect <= 0` 时恒为 false。
  final bool full;

  @override
  String toString() =>
      'SelectionSnapshot(count: $count, anchor: $anchor, full: $full, '
      'selected: $selected)';
}

/// 多选状态机：吃「用户动作 + 当前可见顺序」，吐「新的选中集合 + 计数 + 能否继续选」。
///
/// 三个不变量贯穿所有入口：
/// 1. 不可选条目永远进不了 [snapshot].selected；
/// 2. 上限只限制"加"，取消方向永远放行；
/// 3. 任何入参都不抛异常，脏数据按规则 11 消化。
class MultiSelectController {
  /// [maxSelect] <= 0 表示不限。
  MultiSelectController({this.maxSelect = 0});

  final int maxSelect;

  final Set<String> _selected = <String>{};
  String? _anchor;

  /// 归一化上限：0 与负数都表示不限。
  int get _cap => maxSelect > 0 ? maxSelect : 0;

  bool get _capped => _cap > 0;

  SelectionSnapshot get snapshot => SelectionSnapshot(
        // 每次拷贝：调用方拿到的旧快照不会被后续变更"隔空改写"。
        selected: Set<String>.unmodifiable(_selected),
        anchor: _anchor,
        count: _selected.length,
        full: _capped && _selected.length >= _cap,
      );

  bool get isEmpty => _selected.isEmpty;

  bool get isFull => _capped && _selected.length >= _cap;

  /// 普通点击：设置锚点并切换选中。返回本次是否**成功改变**了状态。
  ///
  /// 顺序固定：校验 → 上限闸门 → 设锚点 → 切换。
  /// 上限闸门之所以在设锚点之前，是因为"拒绝"必须做到状态一字不改。
  bool tap(String key, List<SelectableItem> visible) {
    final index = _VisibleIndex(visible);
    if (key.isEmpty) return false;
    if (!index.contains(key)) return false;
    if (!index.isSelectable(key)) return false;

    final wasSelected = _selected.contains(key);
    if (!wasSelected && isFull) return false;

    _anchor = key;
    if (wasSelected) {
      _selected.remove(key);
      // 全部取消后锚点无区间可依，归 null（规则 4 第三句）。
      if (_selected.isEmpty) _anchor = null;
    } else {
      _selected.add(key);
    }
    return true;
  }

  /// Shift/区间点击：从锚点到 key 之间全选（不切换，只加选）。
  ///
  /// 返回选中集合是否真的发生了变化；锚点为 null（或锚点当前不在 visible 里）
  /// 时退化为 [tap] 并返回 false —— 没有区间可言，但这一次点击仍要建立锚点。
  /// 锚点本身不动：它必须一直是"上一次单击的那条"。
  bool selectRangeTo(String key, List<SelectableItem> visible) {
    final index = _VisibleIndex(visible);
    // 端点校验放在算区间之前：target 空/不存在/不可选一律不改状态。
    if (key.isEmpty) return false;
    if (!index.contains(key)) return false;
    if (!index.isSelectable(key)) return false;

    final anchor = _anchor;
    if (anchor == null || !index.contains(anchor)) {
      tap(key, visible);
      return false;
    }
    // 锚点存在但已变成不可选：区间端点非法，什么都不改。
    if (!index.isSelectable(anchor)) return false;

    final i = index.indexOf(anchor);
    final j = index.indexOf(key);
    final lo = i <= j ? i : j;
    final hi = i <= j ? j : i;

    var changed = false;
    for (var p = lo; p <= hi; p++) {
      final k = index.keyAt(p);
      if (!index.isSelectable(k)) continue; // 跳过洞，端点已在上面校验过
      if (_selected.contains(k)) continue; // 只加不切
      if (isFull) break; // 上限只限制加：装不下的部分放弃，不挤掉已选的
      _selected.add(k);
      changed = true;
    }
    return changed;
  }

  /// 只设锚点不选（用户长按进入多选但还没勾）。空 key 忽略。
  void setAnchor(String key) {
    if (key.isEmpty) return;
    _anchor = key;
  }

  /// 清空全部选中与锚点。
  void clear() {
    _selected.clear();
    _anchor = null;
  }

  /// 只取消某一个（不动锚点）。返回是否真的取消了。
  bool deselect(String key) {
    if (key.isEmpty) return false;
    // 锚点刻意不跟着变：清掉一条之后区间还得能接着连。
    return _selected.remove(key);
  }

  /// 全选可见的可选条目，受 [maxSelect] 限制（按 visible 顺序取前 N）。
  int selectAll(List<SelectableItem> visible) {
    final index = _VisibleIndex(visible);
    var added = 0;
    for (var p = 0; p < index.length; p++) {
      final k = index.keyAt(p);
      if (!index.isSelectable(k)) continue;
      if (_selected.contains(k)) continue; // 已选的不重复计数
      if (isFull) break;
      _selected.add(k);
      added++;
    }
    return added;
  }

  /// 反选可见的可选条目，受 [maxSelect] 限制（放不下的部分不翻，返回实际翻转条数）。
  int invert(List<SelectableItem> visible) {
    final index = _VisibleIndex(visible);
    var changed = 0;
    for (var p = 0; p < index.length; p++) {
      final k = index.keyAt(p);
      if (!index.isSelectable(k)) continue;
      if (_selected.contains(k)) {
        _selected.remove(k); // 取消一定成功，不受上限影响
        changed++;
      } else if (!isFull) {
        _selected.add(k);
        changed++;
      }
      // 余量耗尽时既不 add 也不 break：后面的已选项仍要继续取消。
    }
    return changed;
  }

  /// 数据源变更后的对账：从 selected 里移除「真没了」的 key。
  ///
  /// [existingKeys] 必须是**当前数据源的全量 key**，不是"当前可见的" ——
  /// 被筛选隐藏但仍存在的条目必须留下来。
  int pruneTo(Set<String> existingKeys) {
    final removed = <String>[];
    for (final k in _selected) {
      if (!existingKeys.contains(k)) removed.add(k);
    }
    for (final k in removed) {
      _selected.remove(k);
    }
    // 锚点指向的 key 若已不在数据源里，锚点本身也失效。
    final anchor = _anchor;
    if (anchor != null && !existingKeys.contains(anchor)) _anchor = null;
    return removed.length;
  }
}

/// `visible` 的归一化视图：空 key 丢弃、重复 key 只认第一次出现（含其 selectable 值）。
///
/// 每个入口都重新建一次，换来"状态永远自洽"，代价是 O(n) —— n 是可见条目数，可接受。
class _VisibleIndex {
  _VisibleIndex(List<SelectableItem> items) {
    for (final item in items) {
      if (item.key.isEmpty) continue;
      if (_index.containsKey(item.key)) continue;
      _index[item.key] = _keys.length;
      _keys.add(item.key);
      _selectable[item.key] = item.selectable;
    }
  }

  final List<String> _keys = <String>[];
  final Map<String, int> _index = <String, int>{};
  final Map<String, bool> _selectable = <String, bool>{};

  int get length => _keys.length;

  bool contains(String key) => _index.containsKey(key);

  /// 调用前必须先 [contains]。
  int indexOf(String key) => _index[key]!;

  String keyAt(int position) => _keys[position];

  /// 不存在的 key 视为不可选，省掉调用方的判空分支。
  bool isSelectable(String key) => _selectable[key] ?? false;
}
