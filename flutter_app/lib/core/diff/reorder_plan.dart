// file: lib/core/diff/reorder_plan.dart
import 'dart:collection';

/// 一条移动或插入指令。
///
/// [key] 与 [afterKey] 都是「按出现次序消歧后的 tag」（见 [keysOf]），
/// 因此同名 key 的多条记录也能被动画层唯一识别。
/// [afterKey] 为 null 表示插到当前列表最前面；非 null 时保证指向保持项。
class MoveItem {
  final String key;
  final String? afterKey;
  final bool isInsert;
  final int newIndex;

  const MoveItem({
    required this.key,
    required this.afterKey,
    required this.isInsert,
    required this.newIndex,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MoveItem &&
          other.key == key &&
          other.afterKey == afterKey &&
          other.isInsert == isInsert &&
          other.newIndex == newIndex);

  @override
  int get hashCode => Object.hash(key, afterKey, isInsert, newIndex);

  @override
  String toString() =>
      'MoveItem(key: $key, afterKey: $afterKey, isInsert: $isInsert, newIndex: $newIndex)';
}

/// 重排计划。所有 key 均为消歧后的 tag。
class ReorderPlan {
  final List<String> kept;
  final List<String> removed;
  final List<MoveItem> moves;
  final List<String> notes;

  const ReorderPlan({
    required this.kept,
    required this.removed,
    required this.moves,
    required this.notes,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ReorderPlan &&
          _listEquals<String>(other.kept, kept) &&
          _listEquals<String>(other.removed, removed) &&
          _listEquals<MoveItem>(other.moves, moves) &&
          _listEquals<String>(other.notes, notes));

  @override
  int get hashCode => Object.hash(
        Object.hashAll(kept),
        Object.hashAll(removed),
        Object.hashAll(moves),
        Object.hashAll(notes),
      );

  @override
  String toString() =>
      'ReorderPlan(kept: $kept, removed: $removed, moves: $moves, notes: $notes)';
}

/// 计划统计。[minMoves] 恒等于 [moves.length]。
class ReorderStats {
  final int keptCount;
  final int movedCount;
  final int insertedCount;
  final int removedCount;
  final int minMoves;

  const ReorderStats({
    required this.keptCount,
    required this.movedCount,
    required this.insertedCount,
    required this.removedCount,
    required this.minMoves,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ReorderStats &&
          other.keptCount == keptCount &&
          other.movedCount == movedCount &&
          other.insertedCount == insertedCount &&
          other.removedCount == removedCount &&
          other.minMoves == minMoves);

  @override
  int get hashCode => Object.hash(
        keptCount,
        movedCount,
        insertedCount,
        removedCount,
        minMoves,
      );

  @override
  String toString() =>
      'ReorderStats(kept: $keptCount, moved: $movedCount, '
      'inserted: $insertedCount, removed: $removedCount, minMoves: $minMoves)';
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 规则 1：把重复 key 展开为唯一 tag。
///
/// 第 0 次出现不加后缀，第 n 次（n >= 1）出现加 `#n`。
/// null 元素按空字符串处理；空字符串是合法 key。二者都写入 [notes]。
/// 返回值中不含重复项，因此后续配对可按 tag 直接一对一匹配。
List<String> keysOf(List<String?> raw, [List<String>? notes]) {
  final counts = LinkedHashMap<String, int>();
  final result = <String>[];
  for (int i = 0; i < raw.length; i++) {
    final value = raw[i];
    if (value == null) {
      notes?.add('null element at index $i treated as empty string');
    } else if (value.isEmpty) {
      notes?.add('empty string key at index $i is legal');
    }
    final key = value ?? '';
    final seen = counts[key] ?? 0;
    counts[key] = seen + 1;
    result.add(seen == 0 ? key : '$key#$seen');
  }
  return result;
}

/// 把 tag 还原成原始 key。仅剥离末尾的 `#数字`。
List<String> untag(List<String> tags) {
  final result = <String>[];
  for (final tag in tags) {
    final hash = tag.lastIndexOf('#');
    if (hash >= 0 && _allDigits(tag.substring(hash + 1))) {
      result.add(tag.substring(0, hash));
    } else {
      result.add(tag);
    }
  }
  return result;
}

bool _allDigits(String s) {
  if (s.isEmpty) return false;
  for (int i = 0; i < s.length; i++) {
    final code = s.codeUnitAt(i);
    if (code < 48 || code > 57) return false;
  }
  return true;
}

/// 规则 2：同 key 按出现次序一对一配对，返回 newTag -> oldTag。
///
/// tag 本身已经编码了「第几次出现」，所以相同 tag 即同一配对。
/// 使用 LinkedHashMap + LinkedHashSet，遍历顺序确定。
Map<String, String> match(List<String> oldTags, List<String> newTags) {
  final oldSet = LinkedHashSet<String>.from(oldTags);
  final result = LinkedHashMap<String, String>();
  for (final tag in newTags) {
    if (oldSet.contains(tag)) result[tag] = tag;
  }
  return result;
}

/// 规则 4：严格递增子序列的位置序列（O(n log n)）。
///
/// 返回的是 [oldIndexes] 的「下标位置」，不是值；相等的值不算递增。
///
/// 同长度 tie-break：取位置序列字典序最大的解（即从右往左看优先保留后面的项）。
/// 实现方式是 lower_bound（第一个 >= x 的槽位）+ 相等时也替换 tailsPos。
/// 这样每个长度的尾部都记录「能达成该尾部值的最靠后位置」，
/// 回溯 parent 得到的就是位置字典序最大的那条 LIS。
/// 例：[2,1] 返回 [1]；[0,2,1] 返回 [0,2]；[1,1,2] 返回 [1,2]。
List<int> longestIncreasingSubsequence(List<int> oldIndexes) {
  final n = oldIndexes.length;
  if (n == 0) return <int>[];

  final tails = <int>[];
  final tailsPos = <int>[];
  final parent = List<int>.filled(n, -1);

  for (int i = 0; i < n; i++) {
    final value = oldIndexes[i];
    int lo = 0;
    int hi = tails.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (tails[mid] < value) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final pos = lo;
    if (pos > 0) parent[i] = tailsPos[pos - 1];
    if (pos == tails.length) {
      tails.add(value);
      tailsPos.add(i);
    } else {
      tails[pos] = value;
      tailsPos[pos] = i;
    }
  }

  final result = <int>[];
  int cursor = tailsPos.last;
  while (cursor >= 0) {
    result.add(cursor);
    cursor = parent[cursor];
  }
  return result.reversed.toList();
}

/// 规则 1~9：求解完整重排计划。
///
/// 输出中的 kept / removed / moves.key / moves.afterKey 都是 tag。
/// 保持项同时保持新旧序列中的相对顺序（LIS 的性质）。
ReorderPlan createPlan(List<String?> oldRaw, List<String?> newRaw) {
  final notes = <String>[];
  final oldTags = keysOf(oldRaw, notes);
  final newTags = keysOf(newRaw, notes);

  if (oldTags.isEmpty && newTags.isEmpty) {
    notes.add('both sequences empty');
  } else if (oldTags.isEmpty) {
    notes.add('old sequence empty: every item is an insert');
  } else if (newTags.isEmpty) {
    notes.add('new sequence empty: every item is removed');
  }

  final pairs = match(oldTags, newTags);

  final oldIndexByTag = LinkedHashMap<String, int>();
  for (int i = 0; i < oldTags.length; i++) {
    oldIndexByTag[oldTags[i]] = i;
  }

  // 规则 3：只含已配对项，按新序列顺序取旧下标。
  final pairedNewTags = <String>[];
  final oldIndexes = <int>[];
  for (final tag in newTags) {
    final oldTag = pairs[tag];
    if (oldTag != null) {
      pairedNewTags.add(tag);
      oldIndexes.add(oldIndexByTag[oldTag]!);
    }
  }

  // 规则 1/4/5：LIS 为保持项，其余已配对项为移动项。
  final lisPositions = longestIncreasingSubsequence(oldIndexes);
  final keptTags = LinkedHashSet<String>();
  for (final position in lisPositions) {
    keptTags.add(pairedNewTags[position]);
  }

  final kept = <String>[];
  for (final tag in newTags) {
    if (keptTags.contains(tag)) kept.add(tag);
  }

  // 规则 5（坑四）：删除不进 moves。
  final removed = <String>[];
  for (final tag in oldTags) {
    if (!pairs.containsKey(tag)) removed.add(tag);
  }

  // 规则 6/7/8：非保持项按新序列顺序生成移动/插入指令，锚点向前找保持项。
  final moves = <MoveItem>[];
  for (int i = 0; i < newTags.length; i++) {
    final tag = newTags[i];
    if (keptTags.contains(tag)) continue;
    String? afterKey;
    for (int j = i - 1; j >= 0; j--) {
      if (keptTags.contains(newTags[j])) {
        afterKey = newTags[j];
        break;
      }
    }
    moves.add(MoveItem(
      key: tag,
      afterKey: afterKey,
      isInsert: !pairs.containsKey(tag),
      newIndex: i,
    ));
  }

  return ReorderPlan(kept: kept, removed: removed, moves: moves, notes: notes);
}

/// 规则 10：回放校验。
///
/// 先按 kept 过滤旧序列，再插入移动项。moves 按新序列头到尾存储，
/// 但插入必须「从尾到头」施加：因为锚点只允许指向保持项，
/// 同一锚点下的多个移动项若正向插入会互相颠倒（例如 [A] + B,C 同锚点）。
/// 反向施加后，每次 afterKey == null 的项确实插到当前头部。
/// 返回 untag 后的原始 key 序列，与调用方的新序列逐项可比。
List<String> apply(ReorderPlan plan, List<String?> oldRaw) {
  final oldTags = keysOf(oldRaw);
  final keptSet = LinkedHashSet<String>.from(plan.kept);

  final result = <String>[];
  for (final tag in oldTags) {
    if (keptSet.contains(tag)) result.add(tag);
  }

  for (int i = plan.moves.length - 1; i >= 0; i--) {
    final move = plan.moves[i];
    if (move.afterKey == null) {
      result.insert(0, move.key);
      continue;
    }
    final at = result.indexOf(move.afterKey!);
    if (at >= 0) {
      result.insert(at + 1, move.key);
    } else {
      result.insert(0, move.key);
    }
  }

  return untag(result);
}

/// 回放第一个不匹配位置；全部一致时返回 null。
String? firstReplayMismatch(
  ReorderPlan plan,
  List<String?> oldRaw,
  List<String?> newRaw,
) {
  final actual = apply(plan, oldRaw);
  final expected = <String>[for (final value in newRaw) value ?? ''];
  final common = actual.length < expected.length ? actual.length : expected.length;
  for (int i = 0; i < common; i++) {
    if (actual[i] != expected[i]) {
      return 'index $i: actual=${actual[i]}, expected=${expected[i]}';
    }
  }
  if (actual.length != expected.length) {
    return 'length: actual=${actual.length}, expected=${expected.length}';
  }
  return null;
}

bool replaysExactly(
  ReorderPlan plan,
  List<String?> oldRaw,
  List<String?> newRaw,
) =>
    firstReplayMismatch(plan, oldRaw, newRaw) == null;

/// 规则 11：统计与计数恒等式。
ReorderStats stats(ReorderPlan plan, int newLength) {
  int moved = 0;
  int inserted = 0;
  for (final move in plan.moves) {
    if (move.isInsert) {
      inserted++;
    } else {
      moved++;
    }
  }
  final result = ReorderStats(
    keptCount: plan.kept.length,
    movedCount: moved,
    insertedCount: inserted,
    removedCount: plan.removed.length,
    minMoves: plan.moves.length,
  );
  assert(result.keptCount + result.movedCount + result.insertedCount == newLength);
  return result;
}
