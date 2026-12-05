// file: lib/core/reorder/drag_reorder.dart

/// 拖拽排序的纯逻辑求解器。
///
/// 三个域必须分开，混在一起就是历史 bug 的来源：
/// 1. 几何域：指针落在哪一组、落在哪一项的哪半边（[ReorderItem] 的 top/height）；
/// 2. 列表语义域：插入索引（0..组长度-1），且**已剔除被拖项**；
/// 3. 调用方域：`removeAt/insert` 的下标位移（本文件不承担，见 [DragReorderSolver.resolveTarget]）。
///
/// 不依赖 flutter / dart:io / 任何三方包。

/// 一个可拖拽项（几何 + 归属组）。
class ReorderItem {
  const ReorderItem({
    required this.key, // 稳定唯一键（不是下标）
    required this.groupId, // 所属组；单列表传 ''
    required this.top, // 组内坐标：相对该组内容顶部的偏移（已含滚动）
    required this.height,
  });

  final String key;
  final String groupId;
  final double top;
  final double height;

  double get bottom => top + height;
  double get centerY => top + height / 2;

  @override
  String toString() =>
      'ReorderItem(key: $key, group: $groupId, top: $top, h: $height)';
}

/// 落点解析结果。
class DropTarget {
  const DropTarget({
    required this.groupId,
    required this.index, // 目标组内的插入索引（已剔除被拖项）
    required this.didMove, // 与拖拽开始时相比是否真的换了位置
  });

  final String groupId;
  final int index;
  final bool didMove;

  @override
  bool operator ==(Object other) =>
      other is DropTarget &&
      other.groupId == groupId &&
      other.index == index &&
      other.didMove == didMove;

  @override
  int get hashCode => Object.hash(groupId, index, didMove);

  @override
  String toString() =>
      'DropTarget(group: $groupId, index: $index, didMove: $didMove)';
}

/// 通用矩形（不依赖 dart:ui）。
class RectF {
  const RectF(this.left, this.top, this.width, this.height);

  final double left;
  final double top;
  final double width;
  final double height;

  double get right => left + width;
  double get bottom => top + height;

  @override
  String toString() => 'RectF($left, $top, $width, $height)';
}

/// 几何 + 列表语义求解器。无状态、可重复调用、永不抛异常。
class DragReorderSolver {
  const DragReorderSolver();

  /// 几何落点 → 目标插入位置。
  ///
  /// [items] 为**拖拽开始那一刻**的完整快照（含被拖项本身）；
  /// [groups] 为组 id 的展示顺序（决定"跨组越界"时归到哪一端）；
  /// [pointerY] 为指针在**被拖组坐标**下的 y；[pointerX] 用于判定落在哪一组。
  ///
  /// [groupOrder] 支持两种形态，语义一致、取其一：
  /// * `Map<String, List<String>>`：权威顺序（组 id → 组内 key 顺序）。**推荐**，能表达"空组"。
  /// * `List<String>`：扁平兼容形态（题面声明的签名），成员集合以 [items] 的 groupId 为准。
  ///
  /// 返回的 [DropTarget.index] 是**"剔除被拖项之后的目标组"**里的插入位置，
  /// 可直接 `list.removeAt(from); list.insert(index, element);`。
  /// 只有当调用方**另在含被拖项的原列表上**算过一次下标时，才需要
  /// "同组且原下标 < 目标下标则 -1"——那个位移不属于本函数职责，返回值不含位移。
  DropTarget resolveTarget({
    required List<ReorderItem> items,
    required List<String> groups,
    required String draggingKey,
    required double pointerY,
    required double pointerX,
    required Map<String, RectF> groupRects,
    required Object groupOrder,
  }) {
    const fallback = DropTarget(groupId: '', index: 0, didMove: false);
    if (items.isEmpty) return fallback;

    ReorderItem? dragging;
    for (final item in items) {
      if (item.key == draggingKey) {
        dragging = item;
        break;
      }
    }
    if (dragging == null) return fallback; // 规则 9：未知 key

    final dragRect = groupRects[dragging.groupId];
    if (dragRect == null) return fallback; // 规则 9：groupRects 缺被拖组

    final seq = _groupSequence(groups, groupRects);
    if (seq.isEmpty) return fallback;

    final targetGroup = _pickGroup(seq, groupRects, pointerX);
    if (targetGroup == null) return fallback;

    final targetRect = groupRects[targetGroup];
    if (targetRect == null) return fallback;

    final members = _membersOf(
      items: items,
      groupOrder: groupOrder,
      targetGroup: targetGroup,
    );
    if (members == null) return fallback; // 规则 9：Map 形态缺该组

    // 显式 (top, key) 二级比较：Dart 的 sort 不稳定，不能依赖输入顺序。
    members.sort((a, b) {
      final byTop = a.top.compareTo(b.top);
      return byTop != 0 ? byTop : a.key.compareTo(b.key);
    });

    var originalSlot = -1;
    for (var i = 0; i < members.length; i++) {
      if (members[i].key == draggingKey) {
        originalSlot = i;
        break;
      }
    }

    // 规则 2：被拖项必须先剔除，否则"往下拖永远差一位"。
    final candidates = <ReorderItem>[];
    for (final item in members) {
      if (item.key != draggingKey) candidates.add(item);
    }

    // 规则 4：先换坐标基准到目标组，再判半高。
    final localY = pointerY - targetRect.top + dragRect.top;

    var index = 0;
    for (var i = 0; i < candidates.length; i++) {
      if (localY < candidates[i].centerY) {
        index = i;
        break;
      }
      index = i + 1;
    }

    final bool didMove;
    if (targetGroup != dragging.groupId) {
      didMove = true;
    } else {
      // 规则 5：比"剔除自己后的槽位"，不能比原下标。
      didMove = originalSlot < 0 || index != originalSlot;
    }

    return DropTarget(groupId: targetGroup, index: index, didMove: didMove);
  }

  /// 自动滚动：返回本帧应滚动的像素（正 = 向下滚），0 表示不动。
  ///
  /// [edgeZone] 为触发滚动的边缘带宽，[maxStep] 为单帧上限。
  /// 用二次曲线 `maxStep * t²`（`t = 1 - d/edgeZone`）：带宽边界处从 0 连续起步，
  /// 越贴边越快，拖出视口后封顶在 ±maxStep（不跳变）。
  double autoScrollDelta({
    required double pointerY,
    required double viewportTop,
    required double viewportBottom,
    required double edgeZone,
    required double maxStep,
  }) {
    if (edgeZone <= 0) return 0;
    if (maxStep <= 0) return 0;
    if (viewportBottom <= viewportTop) return 0;

    var raw = 0.0;
    if (pointerY < viewportTop) {
      raw = -maxStep; // 已拖出视口：满速向上
    } else if (pointerY > viewportBottom) {
      raw = maxStep; // 已拖出视口：满速向下
    } else {
      final dTop = pointerY - viewportTop;
      final dBottom = viewportBottom - pointerY;

      var tTop = 0.0;
      if (dTop < edgeZone) {
        tTop = 1 - dTop / edgeZone;
        if (tTop < 0) tTop = 0;
      }
      var tBottom = 0.0;
      if (dBottom < edgeZone) {
        tBottom = 1 - dBottom / edgeZone;
        if (tBottom < 0) tBottom = 0;
      }

      // 边缘带宽过半屏时两侧会重叠：取更贴边（t 更大）的一侧，平手不动。
      if (tTop > 0 && tTop >= tBottom) {
        raw = -maxStep * tTop * tTop;
      } else if (tBottom > 0) {
        raw = maxStep * tBottom * tBottom;
      }
    }

    // 规则 7：亚像素抖动一律归零。
    if (raw.abs() < 0.5) return 0;
    return raw;
  }

  /// 回滚（扁平兼容形态）：[groupOrder] 为已摊平的 key 顺序。
  ///
  /// 有 [groups] 但无可按组查找的结构时，只能按入参顺序去重返回；
  /// 需要"按组摊平"请用 [rollbackFromGroups]。
  List<String> rollbackOrder(List<String> groupOrder, List<String> groups) {
    final out = <String>[];
    final seen = <String>{};
    for (final key in groupOrder) {
      if (seen.add(key)) out.add(key);
    }
    return out;
  }

  /// 回滚（权威形态）：[groupOrder] 为「组 → 组内 key 顺序」。
  ///
  /// 规则 8：按 [groups] 顺序摊平；[groupOrder] 里没有的组跳过；
  /// 同一 key 在多个组出现只保留**第一次**出现的位置。
  List<String> rollbackFromGroups(
    Map<String, List<String>> groupOrder,
    List<String> groups,
  ) {
    final out = <String>[];
    final seen = <String>{};
    for (final group in groups) {
      final keys = groupOrder[group];
      if (keys == null) continue; // 没有这个组 → 跳过
      for (final key in keys) {
        if (seen.add(key)) out.add(key);
      }
    }
    return out;
  }

  /// 目标组的成员集合（未排序）。
  ///
  /// Map 形态：以权威顺序为准，缺该组返回 null（规则 9 的"无解"）。
  /// List 形态：成员集合以 items 的 groupId 为准（扁平入参无法表达空组）。
  List<ReorderItem>? _membersOf({
    required List<ReorderItem> items,
    required Object groupOrder,
    required String targetGroup,
  }) {
    if (groupOrder is Map) {
      final raw = groupOrder[targetGroup];
      if (raw is! List) return null;
      final byKey = <String, ReorderItem>{};
      for (final item in items) {
        byKey.putIfAbsent(item.key, () => item);
      }
      final members = <ReorderItem>[];
      final seen = <String>{};
      for (final entry in raw) {
        if (entry is! String) continue;
        if (!seen.add(entry)) continue; // 权威列表自身去重
        final item = byKey[entry];
        if (item == null) continue; // 快照里没有的 key 跳过
        if (item.groupId != targetGroup) continue; // 几何归属优先
        members.add(item);
      }
      return members;
    }

    if (groupOrder is List) {
      final members = <ReorderItem>[];
      final seen = <String>{};
      for (final item in items) {
        if (item.groupId != targetGroup) continue;
        if (!seen.add(item.key)) continue;
        members.add(item);
      }
      return members;
    }

    return null;
  }

  /// 组的遍历顺序：优先 [groups] 展示顺序；只出现在 rects 里的组按 left 追加。
  List<String> _groupSequence(List<String> groups, Map<String, RectF> rects) {
    final seq = <String>[];
    for (final group in groups) {
      if (rects.containsKey(group) && !seq.contains(group)) seq.add(group);
    }

    final extras = <String>[];
    for (final group in rects.keys) {
      if (!seq.contains(group)) extras.add(group);
    }
    extras.sort((a, b) {
      final byLeft = rects[a]!.left.compareTo(rects[b]!.left);
      return byLeft != 0 ? byLeft : a.compareTo(b);
    });
    seq.addAll(extras);
    return seq;
  }

  /// 规则 1：先命中 `[left, right)`；都不命中取水平最近的一组，平手取靠前的。
  String? _pickGroup(List<String> seq, Map<String, RectF> rects, double x) {
    for (final group in seq) {
      final rect = rects[group]!;
      if (x >= rect.left && x < rect.right) return group;
    }

    String? best;
    var bestDistance = double.infinity;
    for (final group in seq) {
      final rect = rects[group]!;
      final distance = x < rect.left
          ? rect.left - x
          : (x >= rect.right ? x - rect.right : 0.0);
      if (distance < bestDistance) {
        bestDistance = distance;
        best = group;
      }
    }
    return best;
  }
}
