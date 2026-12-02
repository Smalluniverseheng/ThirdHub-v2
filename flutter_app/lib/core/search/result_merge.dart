// file: lib/core/search/result_merge.dart

// 分页结果合并：按显式 keyOf 去重，不依赖对象 == / hashCode。

/// 合并分页结果。
///
/// - 按 [keyOf] 去重，保留先出现的顺序。
/// - [prepend] 为 true 时新页在前、旧页接尾（上拉加载历史）。
/// - 单页内部重复也去重（同一页里出现两次的 key 只留第一条）。
/// - 不做深比较（对象可能带图片/时间，比较代价高），只按 key。
List<T> mergePages<T>({
  required List<T> old,
  required List<T> incoming,
  required Object Function(T) keyOf,
  bool prepend = false,
}) {
  final seen = <Object>{};
  final result = <T>[];

  void addAll(Iterable<T> items) {
    for (final item in items) {
      if (seen.add(keyOf(item))) {
        result.add(item);
      }
    }
  }

  if (prepend) {
    addAll(incoming);
    addAll(old);
  } else {
    addAll(old);
    addAll(incoming);
  }
  return result;
}

/// 算出两版列表相同前缀长度，供上层判断能否只插入尾部（帮助列表复用）。
/// 任一侧含重复 key 时返回 0（不做猜测）。
int stablePrefixLength<T>(
  List<T> a,
  List<T> b,
  Object Function(T) keyOf,
) {
  final seenA = <Object>{};
  for (final item in a) {
    if (!seenA.add(keyOf(item))) return 0;
  }
  final seenB = <Object>{};
  for (final item in b) {
    if (!seenB.add(keyOf(item))) return 0;
  }
  final n = a.length < b.length ? a.length : b.length;
  var i = 0;
  while (i < n && keyOf(a[i]) == keyOf(b[i])) {
    i++;
  }
  return i;
}
