// file: lib/core/tree/tree_flatten.dart

/// 一个树节点（平铺输入）。
class TreeNode {
  const TreeNode({
    required this.id,
    this.parentId,
    this.label = '',
    this.rowHeight = 48.0,
  });

  final String id;
  final String? parentId;
  final String label;
  final double rowHeight;
}

/// 一行可见结果。
class FlatRow {
  const FlatRow({
    required this.id,
    required this.depth,
    required this.hasChildren,
    required this.expanded,
    required this.top,
  });

  final String id;

  /// 可见链上的深度，根为 0。**由结构算出，不来自入参。**
  final int depth;

  final bool hasChildren;

  /// 该行自身是否处于展开态（叶子恒 false）。
  final bool expanded;

  /// 该行顶边相对内容起点的偏移（前缀和）。
  final double top;
}

/// 折叠后选中项被藏起来的接管结果。
class SelectionHandoff {
  const SelectionHandoff({this.selectedId, required this.changed});

  /// 接管后的选中 id；null 表示清空。
  final String? selectedId;

  /// 与传入的 selectedId 相比是否变了。
  final bool changed;
}

/// 把「平铺节点 + 展开集 + 过滤词」解算成可见行序列。
///
/// 纯逻辑：不依赖 Flutter / dart:io / 时钟，可在任意 Dart 环境直接跑。
class TreeFlattener {
  TreeFlattener({
    required List<TreeNode> nodes,
    Set<String> expanded = const <String>{},
    int defaultExpandDepth = 0,
  })  : _defaultExpandDepth = defaultExpandDepth < 0 ? 0 : defaultExpandDepth,
        _explicit = <String>{...expanded} {
    _build(nodes);
  }

  /// 深度阈值：`depth < _defaultExpandDepth` 视为默认展开。
  final int _defaultExpandDepth;

  /// 用户显式打开的节点（只有非叶节点会进来）。
  final Set<String> _explicit;

  /// 用户显式关闭的节点：用于压过 `_defaultExpandDepth`，否则阈值内的节点
  /// 一旦 "关不掉"，toggle 就成了死键。清空它 == 回到初始态。
  final Set<String> _explicitCollapsed = <String>{};

  final Map<String, TreeNode> _nodes = <String, TreeNode>{};
  final Map<String, String?> _parent = <String, String?>{};
  final List<String> _allIds = <String>[];
  final Map<String, List<String>> _children = <String, List<String>>{};
  final Map<String, int> _depth = <String, int>{};

  List<String> _roots = <String>[];
  int _badNodes = 0;
  int _cyclesBroken = 0;
  int _orphanRoots = 0;

  List<FlatRow> _rows = <FlatRow>[];
  final Map<String, int> _indexById = <String, int>{};
  final Map<String, double> _topById = <String, double>{};
  double _contentHeight = 0;

  String? _filter;
  Set<String>? _visible;
  int _forcedOpen = 0;

  /// 输入里的脏节点数（空 id / 重复 id / 自环 / 成环被断开）。
  int get badNodes => _badNodes;

  /// 环被断开的次数（一个环记 1 次，不是环上边数）。
  int get cyclesBroken => _cyclesBroken;

  /// 因为 parentId 指向不存在的节点而升为根的个数。
  int get orphanRoots => _orphanRoots;

  /// 全部节点 id（输入序，已去重）。
  List<String> get allIds => _allIds;

  /// 当前可见行。只读视图，调用方不得修改。
  List<FlatRow> get rows => _rows;

  /// 内容总高（所有可见行高之和）。
  double get contentHeight => _contentHeight;

  /// 过滤词变更后是否发生了"强制展开祖先"（仅用于观测，不影响状态）。
  int get forcedOpenByFilter => _forcedOpen;

  /// 过滤期间被命中的节点 id（供 UI 高亮）；不过滤时为空。
  Set<String> get matchedIds => _matched;

  final Set<String> _matched = <String>{};

  // ---------------------------------------------------------------- 建树

  void _build(List<TreeNode> nodes) {
    // 第一趟：只做 id -> node。父可以排在子后面，所以这一趟绝不能挂边。
    for (final n in nodes) {
      if (n.id.isEmpty) {
        _badNodes++;
        continue;
      }
      if (_nodes.containsKey(n.id)) {
        // 重复 id 只认第一次出现。
        _badNodes++;
        continue;
      }
      _nodes[n.id] = n;
      _allIds.add(n.id);
      _parent[n.id] = null;
    }

    // 第二趟：才按 parentId 挂边。
    for (final id in _allIds) {
      final raw = _nodes[id]!.parentId;
      if (raw == null || raw.isEmpty) continue; // 根
      if (raw == id) {
        // 自环：单独计数，按根处理。
        _badNodes++;
        _cyclesBroken++;
        continue;
      }
      if (!_nodes.containsKey(raw)) {
        // 孤儿：升为根，不丢、不抛。
        _orphanRoots++;
        continue;
      }
      _parent[id] = raw;
    }

    _breakCycles();

    // 根顺序 = 输入序（直接按 allIds 过滤，不做 sort）。
    _roots = <String>[];
    for (final id in _allIds) {
      if (_parent[id] == null) _roots.add(id);
    }

    // 子顺序 = 输入序（按 allIds 追加，不做 sort）。
    for (final id in _allIds) {
      _children[id] = <String>[];
    }
    for (final id in _allIds) {
      final p = _parent[id];
      if (p != null) _children[p]!.add(id);
    }

    // 结构深度（环已断，必为 DAG，可安全下推）。
    _depth.clear();
    for (final r in _roots) {
      _assignDepth(r, 0);
    }

    _rebuild();
  }

  /// 断环：从每个未定序节点沿 parent 链上溯，命中"当前路径内"的节点即为回边，
  /// 断开它并把它升为根。一个环必然且只会命中一条回边 => 计数恰好 1。
  ///
  /// 之所以要"逐个未定序节点"而不是"只从根 DFS"：纯环（环上每个节点都指向环内）
  /// 没有任何根能到达它，只从根 DFS 会整圈漏掉，节点直接消失。
  void _breakCycles() {
    final settled = <String>{};
    for (final start in _allIds) {
      if (settled.contains(start)) continue;
      final path = <String>[];
      final inPath = <String>{};
      String? cur = start;
      while (cur != null && !settled.contains(cur) && !inPath.contains(cur)) {
        path.add(cur);
        inPath.add(cur);
        cur = _parent[cur];
      }
      if (cur != null && inPath.contains(cur)) {
        // path 末位节点的父正是 cur，这条边就是回边。
        _parent[path.last] = null;
        _cyclesBroken++;
        _badNodes++;
      }
      settled.addAll(path);
    }
  }

  void _assignDepth(String id, int depth) {
    // 迭代式：极深的链也不会打爆调用栈。
    final stack = <MapEntry<String, int>>[MapEntry<String, int>(id, depth)];
    while (stack.isNotEmpty) {
      final f = stack.removeLast();
      if (_depth.containsKey(f.key)) continue;
      _depth[f.key] = f.value;
      final kids = _children[f.key];
      if (kids == null) continue;
      for (var i = kids.length - 1; i >= 0; i--) {
        stack.add(MapEntry<String, int>(kids[i], f.value + 1));
      }
    }
  }

  // ---------------------------------------------------------------- 状态判定

  bool _hasChildren(String id) {
    final kids = _children[id];
    return kids != null && kids.isNotEmpty;
  }

  /// 真实展开态（忽略过滤）。
  bool _realExpanded(String id) {
    if (!_hasChildren(id)) return false;
    if (_explicitCollapsed.contains(id)) return false;
    if (_explicit.contains(id)) return true;
    return (_depth[id] ?? 0) < _defaultExpandDepth;
  }

  /// 本帧展示态：过滤期间由"有没有可见子"决定，不读也不写 `_explicit`。
  bool _rowExpanded(String id) {
    if (!_hasChildren(id)) return false;
    final vis = _visible;
    if (vis != null) {
      for (final c in _children[id]!) {
        if (vis.contains(c)) return true;
      }
      return false;
    }
    return _realExpanded(id);
  }

  double _safeHeight(String id) {
    final h = _nodes[id]!.rowHeight;
    if (h.isNaN || h.isInfinite || h < 0) return 0.0;
    return h;
  }

  // ---------------------------------------------------------------- 重建

  /// 全量重建 rows 与两张 O(1) 查找表。任何影响可见集的操作都必须走这里。
  void _rebuild() {
    final rows = <FlatRow>[];
    final indexById = <String, int>{};
    final topById = <String, double>{};
    _indexById.clear();
    _topById.clear();

    final vis = _visible;
    var top = 0.0;

    // 迭代式先序 DFS：栈里压 (id, depth)，子按逆序压入以保住输入序。
    final stack = <MapEntry<String, int>>[];
    for (var i = _roots.length - 1; i >= 0; i--) {
      final r = _roots[i];
      if (vis != null && !vis.contains(r)) continue;
      stack.add(MapEntry<String, int>(r, _depth[r] ?? 0));
    }

    while (stack.isNotEmpty) {
      final f = stack.removeLast();
      final id = f.key;
      final expanded = _rowExpanded(id);

      final index = rows.length;
      indexById[id] = index;
      topById[id] = top;
      rows.add(FlatRow(
        id: id,
        depth: f.value,
        hasChildren: _hasChildren(id),
        expanded: expanded,
        top: top,
      ));
      top += _safeHeight(id);

      if (expanded) {
        final kids = _children[id]!;
        for (var i = kids.length - 1; i >= 0; i--) {
          final c = kids[i];
          if (vis != null && !vis.contains(c)) continue;
          stack.add(MapEntry<String, int>(c, f.value + 1));
        }
      }
    }

    _rows = rows;
    _contentHeight = top;
    _indexById.addAll(indexById);
    _topById.addAll(topById);
  }

  // ---------------------------------------------------------------- 查询

  /// 可见序列里的下标；不可见返回 -1。O(1)。
  int indexOf(String id) {
    final i = _indexById[id];
    return i ?? -1;
  }

  /// 某节点内容坐标的顶边；不可见返回 -1。
  double offsetOf(String id) {
    // 行高可以为 0，top 也可能等于 0/负值，所以用"在不在索引表"判定可见性。
    if (!_indexById.containsKey(id)) return -1;
    return _topById[id] ?? -1;
  }

  /// 该节点是否有子（哪怕子当前不可见）。
  bool hasChildren(String id) => _hasChildren(id);

  /// 该节点当前是否展开。叶子恒 false。
  bool isExpanded(String id) => _rowExpanded(id);

  // ---------------------------------------------------------------- 变更

  /// 切换展开态；未知 id 或叶子返回 false。返回切换后的状态。
  bool toggle(String id) {
    if (!_hasChildren(id)) return false;
    final next = !_realExpanded(id);
    _applyExpanded(id, next);
    return next;
  }

  /// 设置展开态；未知 id 或叶子静默忽略（叶子不写进 `_explicit`）。
  void setExpanded(String id, bool value) {
    if (!_hasChildren(id)) return;
    _applyExpanded(id, value);
  }

  void _applyExpanded(String id, bool value) {
    // 只动这一个节点：子树的展开态是它们自己的记忆，一个字不碰。
    _explicit.remove(id);
    _explicitCollapsed.remove(id);
    if (value) {
      _explicit.add(id);
    } else {
      _explicitCollapsed.add(id);
    }
    _rebuild();
  }

  /// 展开到某节点（把它的所有祖先都展开，**并真的写入展开态**）。
  bool revealAncestors(String id) {
    if (!_nodes.containsKey(id)) return false;
    var cur = _parent[id];
    while (cur != null) {
      _explicit.add(cur);
      _explicitCollapsed.remove(cur);
      cur = _parent[cur];
    }
    _rebuild();
    return true;
  }

  /// 全部折叠到 `defaultExpandDepth` 的初始状态（清空额外展开）。
  void collapseAll() {
    _explicit.clear();
    _explicitCollapsed.clear();
    _rebuild();
  }

  /// 过滤期间可见集（null = 不过滤）。**不改变展开态。**
  ///
  /// 匹配规则：label 的大小写不敏感子串匹配；`null` / 空串 / 全空白 = 关闭过滤。
  void setFilter(String? query) {
    final q = (query ?? '').trim().toLowerCase();
    _matched.clear();

    if (q.isEmpty) {
      _filter = null;
      _visible = null;
      _forcedOpen = 0;
      _rebuild();
      return;
    }

    _filter = q;
    final vis = <String>{};
    final hits = <String>[];
    for (final id in _allIds) {
      if (_nodes[id]!.label.toLowerCase().contains(q)) {
        hits.add(id);
        _matched.add(id);
      }
    }

    for (final m in hits) {
      vis.add(m);
      // 祖先：撑开路径
      var p = _parent[m];
      while (p != null) {
        vis.add(p);
        p = _parent[p];
      }
      // 后代：命中文件夹要能看见里面
      final stack = <String>[...(_children[m] ?? const <String>[])];
      while (stack.isNotEmpty) {
        final c = stack.removeLast();
        if (!vis.add(c)) continue;
        stack.addAll(_children[c] ?? const <String>[]);
      }
    }

    _visible = vis;

    // 只算"本帧被撑开、但真实态是关的"节点数；绝不写回 `_explicit`。
    var forced = 0;
    for (final id in _allIds) {
      if (!_hasChildren(id)) continue;
      if (!vis.contains(id)) continue;
      var shown = false;
      for (final c in _children[id]!) {
        if (vis.contains(c)) {
          shown = true;
          break;
        }
      }
      if (shown && !_realExpanded(id)) forced++;
    }
    _forcedOpen = forced;

    _rebuild();
  }

  /// 当前是否处于过滤态。
  bool get isFiltering => _filter != null;

  /// 折叠后的选择接管：若 selectedId 因此不可见，交给最近的可见祖先。
  SelectionHandoff handoff(String? selectedId) {
    if (selectedId == null) {
      return const SelectionHandoff(selectedId: null, changed: false);
    }
    if (_indexById.containsKey(selectedId)) {
      return SelectionHandoff(selectedId: selectedId, changed: false);
    }
    var cur = _parent[selectedId];
    while (cur != null) {
      if (_indexById.containsKey(cur)) {
        return SelectionHandoff(selectedId: cur, changed: cur != selectedId);
      }
      cur = _parent[cur];
    }
    // 未知 id 或一路到根都不可见 => 清空。结果 != 入参，故 changed 为真。
    return const SelectionHandoff(selectedId: null, changed: true);
  }
}
