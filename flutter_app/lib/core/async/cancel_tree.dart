// file: lib/core/async/cancel_tree.dart
//
// TH-138 取消令牌树：级联取消 / 原因优先级 / 超时聚合 / 幂等收口。
//
// 硬约束（验收口径）：
//   * 纯 Dart：不 import Flutter、不 import dart:io，不用 DateTime.now / Timer / Future，
//     时间一律由调用方通过 nowMs 注入；
//   * 全路径不 throw：非法输入降级为"被拒绝的返回值 + 计数器"，树结构原子不变；
//   * 深树遍历一律显式栈，不用递归（1000 层在 dart2js 下会爆栈）。

/// 取消原因，优先级从低到高：completed < failed < parentCancelled < timeout < userCancel。
///
/// 枚举的 [priority] 是唯一排序口径，不要依赖 index（index 只是恰好同向）。
enum CancelReason {
  completed(0),
  failed(1),
  parentCancelled(2),
  timeout(3),
  userCancel(4);

  const CancelReason(this.priority);

  /// 严重度，越大越"该被上层优先展示"。
  final int priority;

  /// [this] 是否比 [other] 更严重。
  bool outranks(CancelReason other) => priority > other.priority;

  /// 合并两个同时到达的原因：高优先级胜出；平级保留 [first]（先到者）。
  static CancelReason? pick(CancelReason? first, CancelReason? second) {
    if (first == null) {
      return second;
    }
    if (second == null) {
      return first;
    }
    return second.outranks(first) ? second : first;
  }
}

/// 节点终态。`alive` 表示还在跑。
enum CancelStatus { alive, cancelled, completed, failed }

/// 节点的一次不可变快照。
class CancelNodeView {
  const CancelNodeView({
    required this.id,
    required this.status,
    required this.reason,
    required this.originId,
    required this.deadlineMs,
    required this.depth,
    required this.createdAtMs,
    required this.usedMs,
    required this.requestedAtMs,
    required this.result,
    required this.error,
  });

  final String id;
  final CancelStatus status;
  final CancelReason? reason;

  /// 真正的发起者（不是被级联的中间节点）。
  final String? originId;

  /// 绝对到期时刻；无超时（且祖先也无超时）时为 [CancelTree.neverDeadline]。
  final int deadlineMs;

  /// 根到本节点的层数，根 = 0。
  final int depth;

  final int createdAtMs;

  /// 已存活时长，只增不减（时钟回拨不倒退）。
  final int usedMs;

  /// 进入终态的时刻。
  final int? requestedAtMs;

  final Object? result;
  final Object? error;

  bool get isTerminated => status != CancelStatus.alive;

  bool get hasDeadline => deadlineMs < CancelTree.neverDeadline;

  @override
  String toString() =>
      'CancelNodeView($id, $status, reason: $reason, origin: $originId, '
      'deadline: $deadlineMs, depth: $depth, used: $usedMs)';
}

/// 全树不可变快照，自带恒等式自检。
class CancelSnapshot {
  CancelSnapshot({required this.nowMs, required List<CancelNodeView> nodes})
      : nodes = List<CancelNodeView>.unmodifiable(nodes) {
    for (final CancelNodeView n in this.nodes) {
      if (n.status == CancelStatus.cancelled) {
        _cancelled++;
        final CancelReason bucket = n.reason ?? CancelReason.parentCancelled;
        _byReason[bucket] = (_byReason[bucket] ?? 0) + 1;
      } else if (n.status == CancelStatus.completed) {
        _completed++;
      } else if (n.status == CancelStatus.failed) {
        _failed++;
      } else {
        _alive++;
      }
    }
  }

  final int nowMs;
  final List<CancelNodeView> nodes;

  int _alive = 0;
  int _cancelled = 0;
  int _completed = 0;
  int _failed = 0;
  final Map<CancelReason, int> _byReason = <CancelReason, int>{};

  int get alive => _alive;
  int get cancelled => _cancelled;
  int get completed => _completed;
  int get failed => _failed;
  int get total => nodes.length;

  /// 未出现的原因为 0。
  Map<CancelReason, int> get cancelledByReason =>
      Map<CancelReason, int>.unmodifiable(_byReason);

  CancelNodeView? byId(String id) {
    for (final CancelNodeView n in nodes) {
      if (n.id == id) {
        return n;
      }
    }
    return null;
  }

  /// 恒等式一：alive + cancelled + completed + failed == total。
  bool get isBalanced => _alive + _cancelled + _completed + _failed == total;

  /// 恒等式二：cancelledByReason 各分量之和 == cancelled。
  bool get isReasonBalanced {
    int sum = 0;
    for (final int v in _byReason.values) {
      sum += v;
    }
    return sum == _cancelled;
  }

  bool get isSelfConsistent => isBalanced && isReasonBalanced;

  @override
  String toString() => 'CancelSnapshot(now: $nowMs, total: $total, alive: $_alive, '
      'cancelled: $_cancelled, completed: $_completed, failed: $_failed, '
      'byReason: $_byReason)';
}

/// 树管理器。所有 EntryPoint 都是同步的，不产生任何 Future / Timer。
class CancelTree {
  CancelTree();

  /// 无超时哨兵。取 1<<52 而非 1<<62：在 dart2js 下 int 退化为 double，
  /// 只有 <= 2^53 的整数才精确，用 2^62 会在 Web 上丢精度。
  static const int neverDeadline = 1 << 52;

  /// timeoutMs 的封顶值（1<<51），保证 now + span 不会越过 [neverDeadline]。
  static const int maxSpanMs = 1 << 51;

  final Map<String, _Node> _nodes = <String, _Node>{};
  final List<String> _roots = <String>[];
  final List<String> _rejects = <String>[];
  int _seq = 0;
  int _now = 0;
  int _redundantCancels = 0;
  int _lateCompletions = 0;
  int _duplicateDisposals = 0;
  int _badInputs = 0;
  int _callbackFailures = 0;

  /// 单调时钟：只增不减（回拨被吞掉），这是"usedMs 只增不减"的支点。
  int get nowMs => _now;
  int get nodeCount => _nodes.length;

  /// 同一节点被重复取消的次数。
  int get redundantCancels => _redundantCancels;

  /// 已取消/已终止节点上被判拒的 complete 次数。
  int get lateCompletions => _lateCompletions;

  /// 已 dispose 节点上再次 complete/cancel 的次数（同时保证回调不重复触发）。
  int get duplicateDisposals => _duplicateDisposals;

  /// 非法输入次数（一律拒绝，不改树）。
  int get badInputs => _badInputs;

  /// 回调自身抛异常被吞掉的次数（保证宿主代码不把异常带进取消路径）。
  int get callbackFailures => _callbackFailures;

  List<String> get roots => List<String>.unmodifiable(_roots);
  List<String> get rejects => List<String>.unmodifiable(_rejects);
  Iterable<String> get ids => _nodes.keys;

  bool get hasAlive =>
      _nodes.values.any((_Node n) => n.status == CancelStatus.alive);

  // ---------------------------------------------------------------------------
  // 建树
  // ---------------------------------------------------------------------------

  /// 建节点。[parentId] 为 null 建根。
  ///
  /// 成功返回 null；被拒返回原因串（并计入 [badInputs]）。所有校验都在
  /// 任何结构变更之前完成，因此不存在"注册一半"的节点。
  String? create(
    String? parentId,
    String id, {
    num? timeoutMs,
    num? nowMs,
    void Function()? onDispose,
  }) {
    if (id.isEmpty) {
      return _reject('create: empty id');
    }
    if (_nodes.containsKey(id)) {
      return _reject('create: duplicate id "$id"');
    }

    _Node? parent;
    if (parentId != null) {
      parent = _nodes[parentId];
      if (parent == null) {
        return _reject('create: unknown parent "$parentId"');
      }
      final String? cycle = _checkCycle(id, parentId);
      if (cycle != null) {
        return _reject(cycle);
      }
    }

    bool hasOwn = false;
    int own = 0;
    if (timeoutMs != null) {
      final int? parsed = _toInt(timeoutMs);
      if (parsed == null) {
        return _reject('create: non-finite timeoutMs ($timeoutMs)');
      }
      if (parsed <= 0) {
        return _reject('create: timeoutMs must be > 0, got $parsed');
      }
      own = parsed > maxSpanMs ? maxSpanMs : parsed;
      hasOwn = true;
    }

    int now;
    if (nowMs == null) {
      now = _now;
    } else {
      final int? parsed = _toInt(nowMs);
      if (parsed == null) {
        return _reject('create: non-finite nowMs ($nowMs)');
      }
      now = _advanceTo(parsed);
    }

    // effectiveTimeout = min(自身 timeoutMs, 父剩余)；父无超时视为无穷。
    final int cap = parent == null ? neverDeadline : parent.deadlineMs;
    final int deadline =
        hasOwn ? _minInt(_saturatingAdd(now, own), cap) : cap;

    final _Node node = _Node(
      id: id,
      parentId: parentId,
      depth: parent == null ? 0 : parent.depth + 1,
      deadlineMs: deadline,
      createdAtMs: now,
      seq: _seq++,
    );
    if (onDispose != null) {
      node.disposers.add(onDispose);
    }

    _nodes[id] = node;
    if (parent == null) {
      _roots.add(id);
    } else {
      parent.children.add(node);
    }
    return null;
  }

  /// 追加 onDispose 回调；节点已进入终态则拒绝（返回 false）。
  bool addDisposeHook(String id, void Function() hook) {
    final _Node? node = _nodes[id];
    if (node == null) {
      _reject('addDisposeHook: unknown id "$id"');
      return false;
    }
    if (node.disposed) {
      _duplicateDisposals++;
      return false;
    }
    node.disposers.add(hook);
    return true;
  }

  // ---------------------------------------------------------------------------
  // 取消 / 完成 / 失败
  // ---------------------------------------------------------------------------

  /// 取消 [id] 及其整棵子树（自上而下标记）。
  ///
  /// 返回 true 表示本次调用真的改变了状态。重复取消返回 false 且只增加
  /// [redundantCancels]，不改状态、不改原因、不改 requestedAtMs。
  bool cancel(
    String id, {
    CancelReason reason = CancelReason.userCancel,
    String? originId,
    num? nowMs,
  }) {
    final _Node? node = _nodes[id];
    if (node == null) {
      _reject('cancel: unknown id "$id"');
      return false;
    }
    final int now;
    if (nowMs == null) {
      now = _now;
    } else {
      final int? parsed = _toInt(nowMs);
      if (parsed == null) {
        _reject('cancel: non-finite nowMs ($nowMs)');
        return false;
      }
      now = _advanceTo(parsed);
    }

    if (node.status == CancelStatus.cancelled) {
      // 幂等：优先于原因优先级，先到者的原因固化。
      _redundantCancels++;
      return false;
    }
    if (node.status != CancelStatus.alive) {
      _duplicateDisposals++;
      return false;
    }

    _cancelSubtree(node, reason, originId ?? id, now);
    return true;
  }

  /// 提交结果。节点已取消时**必须拒绝**（坑三的正面防线）。
  bool complete(String id, [Object? result]) {
    final _Node? node = _nodes[id];
    if (node == null) {
      _reject('complete: unknown id "$id"');
      return false;
    }
    if (node.status == CancelStatus.cancelled) {
      _lateCompletions++;
      return false;
    }
    if (node.status != CancelStatus.alive) {
      _duplicateDisposals++;
      return false;
    }

    // 残留活子节点先收口：父完成后再有子节点回调，就是"打在死对象上"。
    _cancelAliveDescendants(node, _now);
    node.status = CancelStatus.completed;
    node.reason = CancelReason.completed;
    node.originId = node.id;
    node.requestedAtMs = _now;
    node.result = result;
    _disposeSubtreeReverse(node);
    return true;
  }

  /// 标记失败并作废其子树（子树记 parentCancelled，origin 是失败的节点）。
  bool fail(String id, [Object? error]) {
    final _Node? node = _nodes[id];
    if (node == null) {
      _reject('fail: unknown id "$id"');
      return false;
    }
    if (node.status != CancelStatus.alive) {
      _duplicateDisposals++;
      return false;
    }

    _cancelAliveDescendants(node, _now);
    node.status = CancelStatus.failed;
    node.reason = CancelReason.failed;
    node.originId = node.id;
    node.requestedAtMs = _now;
    node.error = error;
    _disposeSubtreeReverse(node);
    return true;
  }

  // ---------------------------------------------------------------------------
  // 时间推进
  // ---------------------------------------------------------------------------

  /// 唯一的推进入口：一次调用把"本次时间跳跃导致的所有到期"处理干净。
  ///
  /// 返回 true 表示至少有一个节点因到期被取消。内部循环直到没有到期节点为止，
  /// 不允许把工作留给下一帧（坑四的"一轮内收口"）。
  bool tick(num nowMs) {
    final int? parsed = _toInt(nowMs);
    if (parsed == null) {
      _reject('tick: non-finite nowMs ($nowMs)');
      return false;
    }
    final int now = _advanceTo(parsed);
    bool changed = false;

    // 上界只是防"实现写错导致死循环"，正常情况下第二轮就收敛。
    final int guardLimit = _nodes.length * 4 + 16;
    for (int guard = 0; guard < guardLimit; guard++) {
      final List<_Node> due = <_Node>[];
      for (final _Node n in _nodes.values) {
        if (n.status == CancelStatus.alive && n.deadlineMs <= now) {
          due.add(n);
        }
      }
      if (due.isEmpty) {
        break;
      }
      due.sort((_Node a, _Node b) {
        final int byDeadline = a.deadlineMs.compareTo(b.deadlineMs);
        if (byDeadline != 0) {
          return byDeadline;
        }
        final int byDepth = a.depth.compareTo(b.depth);
        if (byDepth != 0) {
          return byDepth;
        }
        return a.seq.compareTo(b.seq);
      });
      for (final _Node n in due) {
        if (n.status != CancelStatus.alive) {
          continue;
        }
        // 到点的那一个记 timeout + origin 自己；它的子树由级联记 parentCancelled。
        _cancelSubtree(n, CancelReason.timeout, n.id, now);
        changed = true;
      }
    }
    return changed;
  }

  // ---------------------------------------------------------------------------
  // 快照
  // ---------------------------------------------------------------------------

  CancelSnapshot snapshot([num? nowMs]) {
    if (nowMs != null) {
      final int? parsed = _toInt(nowMs);
      if (parsed != null) {
        _advanceTo(parsed);
      }
    }
    final List<CancelNodeView> views = <CancelNodeView>[];
    for (final _Node n in _nodes.values) {
      views.add(_view(n, _now));
    }
    return CancelSnapshot(nowMs: _now, nodes: views);
  }

  CancelNodeView? view(String id) {
    final _Node? node = _nodes[id];
    if (node == null) {
      return null;
    }
    return _view(node, _now);
  }

  CancelStatus? statusOf(String id) => _nodes[id]?.status;

  CancelReason? reasonOf(String id) => _nodes[id]?.reason;

  String? originOf(String id) => _nodes[id]?.originId;

  int? requestedAtOf(String id) => _nodes[id]?.requestedAtMs;

  int? deadlineOf(String id) => _nodes[id]?.deadlineMs;

  int? depthOf(String id) => _nodes[id]?.depth;

  Object? resultOf(String id) => _nodes[id]?.result;

  // ---------------------------------------------------------------------------
  // 纯函数校验器（可脱离树单测：成环的 parent 链）
  // ---------------------------------------------------------------------------

  /// 校验把 [newId] 挂到 [parentId] 下是否会成环。
  ///
  /// [parentOf] 是"子 -> 父"的扁平映射（根节点的值为 null 或缺键）。
  static String? validateParentChain(
    Map<String, String?> parentOf,
    String newId,
    String? parentId,
  ) {
    if (parentId == null) {
      return null;
    }
    if (parentId == newId) {
      return 'invalid parent: "$newId" cannot be its own parent';
    }
    final Set<String> seen = <String>{};
    String? cursor = parentId;
    int steps = 0;
    final int limit = parentOf.length + 2;
    while (cursor != null) {
      if (cursor == newId) {
        return 'invalid parent: cycle reaches "$newId"';
      }
      if (!seen.add(cursor)) {
        return 'invalid parent: cycle at "$cursor"';
      }
      cursor = parentOf[cursor];
      steps++;
      if (steps > limit) {
        return 'invalid parent: chain longer than node count';
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // 内部实现
  // ---------------------------------------------------------------------------

  /// 自上而下标记整棵子树，然后按"子先父后"触发 dispose。
  ///
  /// 标记顺序决定"任何时刻读到祖先状态都已是 cancelled"；dispose 方向相反，
  /// 保证释放资源时子节点的句柄先归还。
  void _cancelSubtree(
    _Node root,
    CancelReason reason,
    String originId,
    int now,
  ) {
    final CancelReason descendantReason = _descendantReason(reason);
    final List<_Node> stack = <_Node>[root];
    while (stack.isNotEmpty) {
      final _Node n = stack.removeLast();
      if (n.status == CancelStatus.alive) {
        n.status = CancelStatus.cancelled;
        n.reason = CancelReason.pick(
          n.reason,
          identical(n, root) ? reason : descendantReason,
        );
        n.originId = originId;
        n.requestedAtMs = now;
      }
      for (int i = n.children.length - 1; i >= 0; i--) {
        stack.add(n.children[i]);
      }
    }
    _disposeSubtreeReverse(root);
  }

  /// 级联时后代拿到的原因：`timeout` / `failed` / `completed` 只属于"真正发生者"，
  /// 后代一律降为 `parentCancelled`；`userCancel` / `parentCancelled` 整体继承。
  static CancelReason _descendantReason(CancelReason reason) {
    switch (reason) {
      case CancelReason.timeout:
      case CancelReason.failed:
      case CancelReason.completed:
        return CancelReason.parentCancelled;
      case CancelReason.parentCancelled:
      case CancelReason.userCancel:
        return reason;
    }
  }

  /// 把 [node] 之下还活着的后代逐个作废（先序，祖先的级联会顺带收掉后代）。
  void _cancelAliveDescendants(_Node node, int now) {
    final List<_Node> stack = <_Node>[];
    for (int i = node.children.length - 1; i >= 0; i--) {
      stack.add(node.children[i]);
    }
    while (stack.isNotEmpty) {
      final _Node n = stack.removeLast();
      if (n.status == CancelStatus.alive) {
        _cancelSubtree(n, CancelReason.parentCancelled, node.id, now);
      } else {
        for (int i = n.children.length - 1; i >= 0; i--) {
          stack.add(n.children[i]);
        }
      }
    }
  }

  /// 逆前序 == 后代必先于祖先，天然满足"子先父后"，且不需要递归。
  void _disposeSubtreeReverse(_Node root) {
    final List<_Node> order = <_Node>[];
    final List<_Node> stack = <_Node>[root];
    while (stack.isNotEmpty) {
      final _Node n = stack.removeLast();
      if (n.status != CancelStatus.alive) {
        order.add(n);
      }
      for (int i = n.children.length - 1; i >= 0; i--) {
        stack.add(n.children[i]);
      }
    }
    for (int i = order.length - 1; i >= 0; i--) {
      _runDisposers(order[i]);
    }
  }

  void _runDisposers(_Node node) {
    if (node.disposed) {
      return;
    }
    node.disposed = true;
    for (final void Function() hook in node.disposers) {
      try {
        hook();
      } catch (_) {
        // 宿主回调不应该把异常带进取消路径。
        _callbackFailures++;
      }
    }
  }

  CancelNodeView _view(_Node n, int now) => CancelNodeView(
        id: n.id,
        status: n.status,
        reason: n.reason,
        originId: n.originId,
        deadlineMs: n.deadlineMs,
        depth: n.depth,
        createdAtMs: n.createdAtMs,
        usedMs: now > n.createdAtMs ? now - n.createdAtMs : 0,
        requestedAtMs: n.requestedAtMs,
        result: n.result,
        error: n.error,
      );

  String? _checkCycle(String newId, String parentId) {
    final Set<String> seen = <String>{};
    String? cursor = parentId;
    int steps = 0;
    final int limit = _nodes.length + 2;
    while (cursor != null) {
      if (cursor == newId) {
        return 'create: cycle reaches "$newId"';
      }
      if (!seen.add(cursor)) {
        return 'create: cycle at "$cursor"';
      }
      cursor = _nodes[cursor]?.parentId;
      steps++;
      if (steps > limit) {
        return 'create: parent chain too long';
      }
    }
    return null;
  }

  String _reject(String message) {
    _badInputs++;
    if (_rejects.length >= 32) {
      _rejects.removeAt(0);
    }
    _rejects.add(message);
    return message;
  }

  int _advanceTo(int value) {
    if (value > _now) {
      _now = value;
    }
    return _now;
  }

  /// num -> int 的边界转换：NaN / Infinity 返回 null（交给调用方降级）。
  static int? _toInt(num value) {
    if (value is int) {
      return value;
    }
    final double d = value.toDouble();
    if (d.isNaN || d.isInfinite) {
      return null;
    }
    return d.truncate();
  }

  static int _saturatingAdd(int a, int b) {
    if (b > 0 && a > neverDeadline - b) {
      return neverDeadline;
    }
    return a + b;
  }

  static int _minInt(int a, int b) => a < b ? a : b;
}

class _Node {
  _Node({
    required this.id,
    required this.parentId,
    required this.depth,
    required this.deadlineMs,
    required this.createdAtMs,
    required this.seq,
  });

  final String id;
  final String? parentId;
  final int depth;
  final int deadlineMs;
  final int createdAtMs;
  final int seq;
  final List<_Node> children = <_Node>[];
  final List<void Function()> disposers = <void Function()>[];

  CancelStatus status = CancelStatus.alive;
  CancelReason? reason;
  String? originId;
  int? requestedAtMs;
  bool disposed = false;
  Object? result;
  Object? error;
}
