// file: lib/core/a11y/semantic_diff.dart
import 'dart:collection';

/// 一个语义节点的完整描述。全 final，用于 `==` 与 `identical` 两种复用判断。
class SemanticSpec {
  final String key;
  final String label;
  final String hint;
  final Map<String, String> flags; // 例如 {'button': 'true', 'selected': 'false'}
  final List<String> childKeys; // 子节点顺序即读屏顺序

  const SemanticSpec({
    required this.key,
    required this.label,
    required this.hint,
    required this.flags,
    required this.childKeys,
  });

  /// flags 与 childKeys 都按内容比较：flags 与键的插入顺序无关，childKeys 顺序敏感。
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! SemanticSpec) return false;
    if (key != other.key || label != other.label || hint != other.hint) {
      return false;
    }
    if (flags.length != other.flags.length) return false;
    for (final entry in flags.entries) {
      if (!other.flags.containsKey(entry.key) ||
          other.flags[entry.key] != entry.value) {
        return false;
      }
    }
    if (childKeys.length != other.childKeys.length) return false;
    for (var i = 0; i < childKeys.length; i++) {
      if (childKeys[i] != other.childKeys[i]) return false;
    }
    return true;
  }

  /// flags 用逐项 hash 的异或，保证与 Map 插入顺序无关；childKeys 用折叠 hash，顺序敏感。
  @override
  int get hashCode {
    var flagsHash = 0;
    for (final entry in flags.entries) {
      flagsHash ^= Object.hash(entry.key, entry.value);
    }
    var childrenHash = 0;
    for (final child in childKeys) {
      childrenHash = Object.hash(childrenHash, child);
    }
    return Object.hash(key, label, hint, flagsHash, childrenHash);
  }
}

/// 只有同一个对象或内容完全相同才可复用；childKeys 顺序不同即不可复用。
bool canReuse(SemanticSpec old, SemanticSpec next) =>
    identical(old, next) || old == next;

/// 四个集合都由 diffSpecs 按 key 字典序产出，且都是不可变列表，调用方不能改。
class SemanticDiff {
  final List<String> added;
  final List<String> removed;
  final List<String> updated;
  final List<String> moved;

  const SemanticDiff({
    required this.added,
    required this.removed,
    required this.updated,
    required this.moved,
  });

  /// 一行摘要，形如 `+3 -1 ~2 >0`，不含换行。
  String statsLine() =>
      '+${added.length} -${removed.length} ~${updated.length} >${moved.length}';

  bool get isNoop =>
      added.isEmpty && removed.isEmpty && updated.isEmpty && moved.isEmpty;
}

/// 基于 key 集做稳定差分，不依赖输入顺序，也不依赖 Map 的遍历顺序表达语义顺序。
/// 返回结果：SemanticDiff 的四个列表都是新建的不可变列表（按 key 字典序），
/// 调用方不能修改；diff 本身不持有任何可变状态，调用方无法影响内部状态。
SemanticDiff diffSpecs(List<SemanticSpec> before, List<SemanticSpec> after) {
  final beforeByKey =
      SplayTreeMap<String, SemanticSpec>((a, b) => a.compareTo(b));
  final afterByKey =
      SplayTreeMap<String, SemanticSpec>((a, b) => a.compareTo(b));
  final beforeIndex = SplayTreeMap<String, int>((a, b) => a.compareTo(b));
  final afterIndex = SplayTreeMap<String, int>((a, b) => a.compareTo(b));

  // key 视为唯一标识；若同 key 重复出现，取第一次出现的描述与下标（putIfAbsent）。
  for (var i = 0; i < before.length; i++) {
    final item = before[i];
    beforeByKey.putIfAbsent(item.key, () => item);
    beforeIndex.putIfAbsent(item.key, () => i);
  }
  for (var i = 0; i < after.length; i++) {
    final item = after[i];
    afterByKey.putIfAbsent(item.key, () => item);
    afterIndex.putIfAbsent(item.key, () => i);
  }

  final added = <String>[];
  final removed = <String>[];
  final updated = <String>[];
  final moved = <String>[];

  // added / removed 都基于 key 集，不用下标差集：有增删时下标差集会错位。
  for (final key in afterByKey.keys) {
    if (!beforeByKey.containsKey(key)) added.add(key);
  }
  for (final key in beforeByKey.keys) {
    if (!afterByKey.containsKey(key)) removed.add(key);
  }
  for (final key in beforeByKey.keys) {
    final next = afterByKey[key];
    if (next == null) continue;
    final previous = beforeByKey[key]!;
    if (previous == next) {
      // 内容全等但下标不同才是 moved；childKeys 顺序不同会让 == 为 false，落入 updated。
      if (beforeIndex[key] != afterIndex[key]) moved.add(key);
    } else {
      updated.add(key);
    }
  }

  // 显式按 key 字典序排序，跨帧可直接逐行比对。
  added.sort((a, b) => a.compareTo(b));
  removed.sort((a, b) => a.compareTo(b));
  updated.sort((a, b) => a.compareTo(b));
  moved.sort((a, b) => a.compareTo(b));

  return SemanticDiff(
    added: List<String>.unmodifiable(added),
    removed: List<String>.unmodifiable(removed),
    updated: List<String>.unmodifiable(updated),
    moved: List<String>.unmodifiable(moved),
  );
}
