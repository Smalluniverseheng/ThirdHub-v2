// file: lib/core/diff/list_diff.dart
//
// 列表键位差异计算：把「旧 key 序列 → 新 key 序列」编译成一组最小编辑操作。
// 纯 Dart，只依赖 dart:core；不 import flutter，不 import 任何第三方包。
//
// 标准库没有「双向链表节点 + O(1) 摘链重挂」这种能力，这里用
// List.removeAt / List.insert 组合替代（重放为 O(ops * n)），行为可逐条断言。

/// 单条编辑操作的类型。
enum DiffOpKind {
  /// 新列表里多出来的 key。
  insert,

  /// 旧列表里消失的 key（含重复 key 的多余出现）。
  remove,

  /// 两个列表都有、但不在 LCS 里，因此需要重插到新位置的 key。
  move,
}

/// 一条可逐条断言的编辑操作。
///
/// 下标语义（闭/开区间写清楚，避免 off-by-one）：
/// * [from]：remove / move 记录该 key 在**原始 before** 中的下标，
///   闭区间 [0, before.length - 1]；insert 恒为 -1（无意义）。
/// * [to]：insert 是「插入下标」，语义是**插到当前列表第 to 项之前**，
///   闭区间 [0, list.length]（右端可等于长度 = 追加到末尾，是允许的边界）。
///   move 是该 key 在 after（去重后）中的**最终下标**，闭区间 [0, after.length - 1]，
///   坐标系见 [ListDiff.apply] 的 move 阶段说明。
class DiffOp {
  final DiffOpKind kind;
  final String key;
  final int from;
  final int to;

  const DiffOp(this.kind, this.key, {this.from = -1, this.to = -1});

  @override
  String toString() => 'DiffOp(${kind.name}, "$key", from: $from, to: $to)';

  @override
  bool operator ==(Object other) =>
      other is DiffOp &&
      other.kind == kind &&
      other.key == key &&
      other.from == from &&
      other.to == to;

  @override
  int get hashCode => Object.hash(kind, key, from, to);
}

/// diff 的完整结果。
///
/// [lcsLength] = 最长公共子序列长度 = **一次都不需要动**的项数（keep 集大小）。
/// 自洽式（move 也是「保留但移位」，所以必须一起减）：
///   before.length - removeCount - moveCount == lcsLength
///   after.length  - insertCount - moveCount == lcsLength
/// 当且仅当 moveCount == 0 时，才退化成 before.length - removeCount == lcsLength。
class DiffResult {
  final List<DiffOp> ops;
  final int lcsLength;

  const DiffResult(this.ops, this.lcsLength);

  bool get isEmpty => ops.isEmpty;

  int get removeCount => _count(DiffOpKind.remove);
  int get insertCount => _count(DiffOpKind.insert);
  int get moveCount => _count(DiffOpKind.move);

  int _count(DiffOpKind kind) {
    var n = 0;
    for (final DiffOp op in ops) {
      if (op.kind == kind) n += 1;
    }
    return n;
  }

  @override
  String toString() => 'DiffResult(lcs: $lcsLength, ops: [${ops.join(', ')}])';
}

/// 键位对齐 + 最小编辑集。
///
/// 契约（全部由 [ListDiff.apply] 的闭环测试兜底）：
/// 1. 重复 key 静默容错：before 中只有第一次出现参与对齐，其余出现按「删除」输出；
///    after 中重复 key 只保留第一次出现（ops 无法表达「同一 key 连插两次」）。
/// 2. 保持集用 LCS（动态规划 O(n*m)）求，回溯 tie-break 固定为：
///    `dp[i-1][j] >= dp[i][j-1]` 时走 i-1（优先丢弃 before 顶端的项）。
/// 3. 输出顺序固定：全部 remove（from 升序）→ 全部 insert（to 升序）→ 全部 move。
/// 4. 一个 key 从「有」变「有但换位」只出一条 move，绝不拆成 remove + insert。
class ListDiff {
  const ListDiff._();

  static DiffResult diff(List<String> before, List<String> after) {
    // ---- 1. 去重：before 只保留每个 key 的第一次出现 ----
    final List<String> beforeKeys = <String>[];
    final Map<String, int> firstIndex = <String, int>{};
    final List<int> duplicateIndexes = <int>[];
    for (var i = 0; i < before.length; i++) {
      final String k = before[i];
      if (firstIndex.containsKey(k)) {
        // 重复 key：静默容错，记下原始下标，稍后作为 remove 输出。
        duplicateIndexes.add(i);
      } else {
        firstIndex[k] = i;
        beforeKeys.add(k);
      }
    }

    // after 同样去重（保留第一次出现）：apply 的结果等于「去重后的 after」。
    final List<String> afterKeys = <String>[];
    final Set<String> afterSeen = <String>{};
    for (final String k in after) {
      if (afterSeen.add(k)) afterKeys.add(k);
    }

    final int nb = beforeKeys.length;
    final int na = afterKeys.length;

    // ---- 2. LCS 动态规划：dp[i][j] = beforeKeys[0..i) 与 afterKeys[0..j) 的 LCS 长度 ----
    // 下标 i ∈ [1, nb]、j ∈ [1, na]，dp[0][*] / dp[*][0] 恒为 0（空序列，闭区间端点）。
    final List<List<int>> dp = List<List<int>>.generate(
      nb + 1,
      (_) => List<int>.filled(na + 1, 0),
      growable: false,
    );
    for (var i = 1; i <= nb; i++) {
      for (var j = 1; j <= na; j++) {
        if (beforeKeys[i - 1] == afterKeys[j - 1]) {
          dp[i][j] = dp[i - 1][j - 1] + 1;
        } else {
          dp[i][j] = dp[i - 1][j] >= dp[i][j - 1] ? dp[i - 1][j] : dp[i][j - 1];
        }
      }
    }

    // ---- 3. 回溯求 keep 集，tie-break 固定：
    // 不相等时若 dp[i-1][j] >= dp[i][j-1] 就走 i-1（优先把 before 顶端的项判为「不留」）。
    // 这条规则决定了 move 的具体数量：换方向会换出另一组同样最大长度的 keep 集。
    final Set<String> keep = <String>{};
    var bi = nb;
    var ai = na;
    while (bi > 0 && ai > 0) {
      if (beforeKeys[bi - 1] == afterKeys[ai - 1]) {
        keep.add(beforeKeys[bi - 1]);
        bi -= 1;
        ai -= 1;
      } else if (dp[bi - 1][ai] >= dp[bi][ai - 1]) {
        bi -= 1;
      } else {
        ai -= 1;
      }
    }

    // ---- 4. 分类：删 / 增 / 移 ----
    // 删除 = 重复出现的多余项 + 在 after 里彻底不存在的 key。
    final List<DiffOp> removes = <DiffOp>[];
    for (final int i in duplicateIndexes) {
      removes.add(DiffOp(DiffOpKind.remove, before[i], from: i));
    }
    for (var u = 0; u < nb; u++) {
      final String k = beforeKeys[u];
      if (!afterSeen.contains(k)) {
        removes.add(DiffOp(DiffOpKind.remove, k, from: firstIndex[k]!));
      }
    }
    removes.sort((DiffOp a, DiffOp b) => a.from.compareTo(b.from));

    // remove 之后的内存态：只留下「after 里也有的 key」，保持 before 的相对顺序。
    // 注意此时「待移动项」还在列表里（它们不算删除，稍后由 move 阶段整体抽出）。
    final List<String> working = <String>[];
    for (var u = 0; u < nb; u++) {
      final String k = beforeKeys[u];
      if (afterSeen.contains(k)) working.add(k);
    }

    final Set<String> moved = <String>{};
    for (var u = 0; u < nb; u++) {
      final String k = beforeKeys[u];
      if (!keep.contains(k) && afterSeen.contains(k)) moved.add(k);
    }

    // 插入：按 after 顺序走一遍「不动项」的骨架，新 key 落在骨架的对应间隙里。
    // to 是**当前列表**（remove 全部生效 + 之前的 insert 已生效）里的下标，闭区间 [0, length]。
    final List<DiffOp> inserts = <DiffOp>[];
    var cursor = 0;
    for (var v = 0; v < na; v++) {
      final String k = afterKeys[v];
      if (moved.contains(k)) continue; // 交给 move 阶段
      if (firstIndex.containsKey(k)) {
        // 已存在于 before（即 keep 集成员）：跳过它前面的待移动项，指针右移一位。
        while (cursor < working.length && moved.contains(working[cursor])) {
          cursor += 1;
        }
        if (cursor < working.length && working[cursor] == k) cursor += 1;
      } else {
        inserts.add(DiffOp(DiffOpKind.insert, k, to: cursor));
        working.insert(cursor, k);
        cursor += 1;
      }
    }

    // 移动：after 里出现的顺序即最终顺序，to = 该 key 在 after 中的下标。
    final List<DiffOp> moves = <DiffOp>[];
    for (var v = 0; v < na; v++) {
      final String k = afterKeys[v];
      if (keep.contains(k)) continue; // 原地不动
      if (!firstIndex.containsKey(k)) continue; // 新 key，已在 insert 里处理
      moves.add(DiffOp(DiffOpKind.move, k, from: firstIndex[k]!, to: v));
    }

    final List<DiffOp> ops = <DiffOp>[];
    ops.addAll(removes);
    ops.addAll(inserts);
    ops.addAll(moves);
    return DiffResult(List<DiffOp>.unmodifiable(ops), dp[nb][na]);
  }

  /// 按 remove → insert → move 的顺序重放 [ops]。
  ///
  /// 三个阶段各自的坐标系（这是最容易踩坑的地方）：
  /// * remove 阶段：from 是**原始 before** 的下标，所以必须**降序**删除，
  ///   否则前面的删除会让后面的下标整体左移而失效。
  /// * insert 阶段：to 是当前列表下标，语义是「插到第 to 项之前」，
  ///   按 to 升序执行，右端闭区间 [0, list.length] 表示可追加到末尾。
  /// * move 阶段：先把所有待移动项**整体抽出**（其余元素保持相对顺序），
  ///   再按 to 升序逐个插回。抽出后列表长度正好等于 after 长度，
  ///   所以 move.to 可以直接用「该 key 在 after 中的下标」这个坐标系。
  ///   （逐条边抽边插会在部分排列上产生错位，抽出-重插是等价且始终成立的实现。）
  static List<String> apply(List<String> before, List<DiffOp> ops) {
    final List<String> list = List<String>.of(before);

    // ---- 阶段 1：remove（降序，保底跳过越界下标，不抛异常） ----
    final List<int> removeIndexes = <int>[];
    for (final DiffOp op in ops) {
      if (op.kind == DiffOpKind.remove) removeIndexes.add(op.from);
    }
    removeIndexes.sort((int a, int b) => b.compareTo(a));
    for (final int i in removeIndexes) {
      if (i >= 0 && i < list.length) list.removeAt(i);
    }

    // ---- 阶段 2：insert（升序，to 落在第 to 项之前） ----
    final List<DiffOp> insertOps = <DiffOp>[];
    for (final DiffOp op in ops) {
      if (op.kind == DiffOpKind.insert) insertOps.add(op);
    }
    insertOps.sort((DiffOp a, DiffOp b) => a.to.compareTo(b.to));
    for (final DiffOp op in insertOps) {
      list.insert(_clampIndex(op.to, list.length), op.key);
    }

    // ---- 阶段 3：move（先整体抽出，再按 to 升序插回） ----
    final List<DiffOp> moveOps = <DiffOp>[];
    for (final DiffOp op in ops) {
      if (op.kind == DiffOpKind.move) moveOps.add(op);
    }
    moveOps.sort((DiffOp a, DiffOp b) => a.to.compareTo(b.to));
    final List<DiffOp> extracted = <DiffOp>[];
    for (final DiffOp op in moveOps) {
      final int at = list.indexOf(op.key); // 标准库没有 O(1) 反查，这里线性找 key
      if (at >= 0) {
        list.removeAt(at);
        extracted.add(op);
      }
    }
    for (final DiffOp op in extracted) {
      list.insert(_clampIndex(op.to, list.length), op.key);
    }
    return list;
  }

  /// 下标兜底：夹到 [0, length]（闭区间），保证外层调用不会因越界抛异常。
  static int _clampIndex(int index, int length) {
    if (index < 0) return 0;
    if (index > length) return length;
    return index;
  }
}

/// 便捷入口，等价于 [ListDiff.diff]。
DiffResult diff(List<String> before, List<String> after) =>
    ListDiff.diff(before, after);

/// 便捷入口，等价于 [ListDiff.apply]。
List<String> apply(List<String> before, List<DiffOp> ops) =>
    ListDiff.apply(before, ops);
