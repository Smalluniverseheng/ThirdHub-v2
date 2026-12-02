// file: lib/core/layout/layout_invalidator.dart

/// 六种变更来源。位映射只认这六种，不要扩展。
enum ChangeKind { textScale, viewportWidth, content, theme, mediaFrame, visibility }

/// 工作量编码：0=不做，1=只重绘，2=只重排，3=重排+重绘。
/// 与位值一一对应（1=paint，2=layout），所以"两个都要"天然是 3。
enum WorkKind { skipped, paintOnly, layoutOnly, layoutAndPaint }

/// 绘制位。
const int kPaintBit = 1;

/// 布局位。
const int kLayoutBit = 2;

/// 变更 → 位的**唯一**映射（全文件只此一处，别在别的地方再抄一遍）。
int bitsOfChange(ChangeKind kind) {
  switch (kind) {
    case ChangeKind.textScale:
      return kLayoutBit | kPaintBit; // 3
    case ChangeKind.viewportWidth:
      return kLayoutBit | kPaintBit; // 3
    case ChangeKind.content:
      return kLayoutBit | kPaintBit; // 3
    case ChangeKind.theme:
      return kPaintBit; // 1
    case ChangeKind.mediaFrame:
      return kPaintBit; // 1
    case ChangeKind.visibility:
      return kLayoutBit; // 2
  }
}

/// 位 → [WorkKind] 的唯一转换。不依赖枚举 index，避免枚举顺序变动时静默错位。
WorkKind workKindOfBits(int bits) {
  final int b = bits & (kPaintBit | kLayoutBit);
  if (b == 0) {
    return WorkKind.skipped;
  }
  if (b == kPaintBit) {
    return WorkKind.paintOnly;
  }
  if (b == kLayoutBit) {
    return WorkKind.layoutOnly;
  }
  return WorkKind.layoutAndPaint;
}

/// 是否含布局位。
bool hasLayoutBit(WorkKind work) {
  return work == WorkKind.layoutOnly || work == WorkKind.layoutAndPaint;
}

/// 是否含绘制位。
bool hasPaintBit(WorkKind work) {
  return work == WorkKind.paintOnly || work == WorkKind.layoutAndPaint;
}

/// 布局树的一个节点。纯数据，不持有任何渲染对象。
class LayoutNode {
  const LayoutNode({
    required this.key,
    this.parent,
    this.listensTo = const <ChangeKind>{},
    this.fixedExtent = false,
    this.cost = 1.0,
  });

  /// 节点唯一标识；重复 key 首次出现生效。
  final String key;

  /// 父节点 key；null 表示根。
  final String? parent;

  /// 该节点**直接**受哪些变更影响。
  final Set<ChangeKind> listensTo;

  /// true 表示尺寸被钉死：挡住自下而上的布局传染（先给自己加位，再停）。
  final bool fixedExtent;

  /// 相对成本，用于排序与预算裁剪。
  final double cost;
}

/// 规划结果里的一个节点。
class PlannedNode {
  const PlannedNode({
    required this.key,
    required this.work,
    required this.cost,
  });

  final String key;
  final WorkKind work;
  final double cost;
}

/// 一次规划的完整产出。
class LayoutPlan {
  const LayoutPlan({
    required this.nodes,
    required this.deferred,
    required this.skipped,
    required this.paintOnly,
    required this.layoutOnly,
    required this.layoutAndPaint,
    required this.totalCost,
    required this.overflowed,
    required this.duplicateKeys,
    required this.orphans,
    required this.cycles,
    Map<String, WorkKind> work = const <String, WorkKind>{},
  }) : _work = work;

  /// 只含"真正要做的"，已按 workKind 降序 → cost 降序 → key 升序。
  final List<PlannedNode> nodes;

  /// 被预算裁掉、下一帧再说的 key（按被丢顺序，即 cost 从小到大）。
  final List<String> deferred;

  /// 以下四项是**全量**统计（含被预算裁掉的节点）。
  final int skipped;
  final int paintOnly;
  final int layoutOnly;
  final int layoutAndPaint;

  /// 只累加进 [nodes] 的 cost。
  final double totalCost;

  /// 布局类节点本身就超出预算。
  final bool overflowed;

  final int duplicateKeys;
  final int orphans;
  final int cycles;

  final Map<String, WorkKind> _work;

  /// 任意 key 的最终工作量（含传染结果）；不存在的 key 返回 [WorkKind.skipped]。
  WorkKind workOf(String key) {
    final WorkKind? work = _work[key];
    if (work == null) {
      return WorkKind.skipped;
    }
    return work;
  }
}

/// 纯逻辑布局失效规划器：吃节点表 + 变更集合，吐每个节点该做什么、按什么顺序做。
/// 不 import flutter、不碰 RenderObject、不占时钟、不执行任何东西。
class LayoutInvalidator {
  LayoutInvalidator({required List<LayoutNode> nodes, this.maxNodes = 0})
      : _source = List<LayoutNode>.unmodifiable(nodes);

  /// <=0 表示不限预算。
  final int maxNodes;

  final List<LayoutNode> _source;

  /// 规划入口。纯函数式：不修改 [_source]，同一实例可重复调用。
  LayoutPlan plan(Set<ChangeKind> changes) {
    // 规则 5：去重，首次出现生效。
    final Map<String, LayoutNode> byKey = <String, LayoutNode>{};
    int duplicateKeys = 0;
    for (final LayoutNode node in _source) {
      if (byKey.containsKey(node.key)) {
        duplicateKeys += 1;
      } else {
        byKey[node.key] = node;
      }
    }
    final List<String> keys = byKey.keys.toList(growable: false);

    // 规则 6：parent 指不到 → 当作根，orphans + 1。
    final Map<String, String> parentOf = <String, String>{};
    int orphans = 0;
    for (final String key in keys) {
      final String? parent = byKey[key]!.parent;
      if (parent == null) {
        continue;
      }
      if (byKey.containsKey(parent)) {
        parentOf[key] = parent;
      } else {
        orphans += 1;
      }
    }

    // 规则 2：直接命中。changes 为空时全部为 0。
    final Map<String, int> bits = <String, int>{};
    for (final String key in keys) {
      final LayoutNode node = byKey[key]!;
      int acc = 0;
      for (final ChangeKind change in changes) {
        if (node.listensTo.contains(change)) {
          acc |= bitsOfChange(change);
        }
      }
      bits[key] = acc;
    }

    // 规则 3：向上传染，只上不下。起点是"传染前"就带布局位的节点快照——
    // 不能边算边取，否则一个 fixedExtent 祖先被标脏后会被当成新起点继续往上推。
    final List<String> starters = <String>[
      for (final String key in keys)
        if ((bits[key]! & kLayoutBit) != 0) key,
    ];

    int cycles = 0;
    final Set<String> cycleSignatures = <String>{};
    for (final String start in starters) {
      // 规则 4：用 visited 判环，不用步数上限。
      final Set<String> visited = <String>{start};
      String current = start;
      while (true) {
        final String? parent = parentOf[current];
        if (parent == null) {
          break; // 父链为空 → 停
        }
        if (visited.contains(parent)) {
          // 第二次遇到同一节点 → 停，每环每次 plan 只记 1。
          final String signature = _cycleSignature(parentOf, parent);
          if (cycleSignatures.add(signature)) {
            cycles += 1;
          }
          break;
        }
        visited.add(parent);
        bits[parent] = bits[parent]! | kLayoutBit; // 先加位
        if (byKey[parent]!.fixedExtent) {
          break; // 再断点：它的尺寸不变，它的父不用重排
        }
        current = parent;
      }
    }

    // 规则 8：排序（workKind 降序 → cost 降序 → key 升序）。
    final List<PlannedNode> affected = <PlannedNode>[];
    int skipped = 0;
    int paintOnly = 0;
    int layoutOnly = 0;
    int layoutAndPaint = 0;
    for (final String key in keys) {
      final WorkKind work = workKindOfBits(bits[key]!);
      switch (work) {
        case WorkKind.skipped:
          skipped += 1;
          break;
        case WorkKind.paintOnly:
          paintOnly += 1;
          break;
        case WorkKind.layoutOnly:
          layoutOnly += 1;
          break;
        case WorkKind.layoutAndPaint:
          layoutAndPaint += 1;
          break;
      }
      if (work != WorkKind.skipped) {
        affected.add(PlannedNode(
          key: key,
          work: work,
          cost: _sanitizeCost(byKey[key]!.cost), // 规则 7
        ));
      }
    }
    affected.sort(_comparePlanned);

    // 规则 9：预算裁剪。
    final List<PlannedNode> kept = <PlannedNode>[];
    final List<String> deferred = <String>[];
    bool overflowed = false;
    final int layoutCount = layoutOnly + layoutAndPaint;
    if (maxNodes > 0 && affected.length > maxNodes) {
      if (layoutCount > maxNodes) {
        // 布局类节点本身就超预算：全部保留，只置标记，不裁任何东西。
        overflowed = true;
        kept.addAll(affected);
      } else {
        final int excess = affected.length - maxNodes;
        // 只丢 paintOnly，从 cost 最小的开始丢；tie-break 用 key 升序保证确定性。
        final List<PlannedNode> paints = <PlannedNode>[
          for (final PlannedNode node in affected)
            if (node.work == WorkKind.paintOnly) node,
        ];
        paints.sort(_compareDroppable);
        final Set<String> dropped = <String>{};
        for (int i = 0; i < excess && i < paints.length; i += 1) {
          dropped.add(paints[i].key);
          deferred.add(paints[i].key); // 按被丢顺序记录
        }
        for (final PlannedNode node in affected) {
          if (!dropped.contains(node.key)) {
            kept.add(node);
          }
        }
      }
    } else {
      kept.addAll(affected);
    }

    double totalCost = 0.0;
    for (final PlannedNode node in kept) {
      totalCost += node.cost;
    }

    final Map<String, WorkKind> workByKey = <String, WorkKind>{};
    for (final String key in keys) {
      workByKey[key] = workKindOfBits(bits[key]!);
    }

    return LayoutPlan(
      nodes: List<PlannedNode>.unmodifiable(kept),
      deferred: List<String>.unmodifiable(deferred),
      skipped: skipped,
      paintOnly: paintOnly,
      layoutOnly: layoutOnly,
      layoutAndPaint: layoutAndPaint,
      totalCost: totalCost,
      overflowed: overflowed,
      duplicateKeys: duplicateKeys,
      orphans: orphans,
      cycles: cycles,
      work: workByKey,
    );
  }

  /// 环的规范签名：从重复节点沿父链走回自己，成员排序后拼接。
  /// 环上每个节点各触发一次检测，签名一致 → 每环只记 1。
  String _cycleSignature(Map<String, String> parentOf, String repeated) {
    final List<String> members = <String>[repeated];
    String? walker = parentOf[repeated];
    while (walker != null && walker != repeated) {
      members.add(walker);
      walker = parentOf[walker];
    }
    members.sort();
    return members.join('\u0000');
  }

  static int _workRank(WorkKind work) {
    switch (work) {
      case WorkKind.skipped:
        return 0;
      case WorkKind.paintOnly:
        return 1;
      case WorkKind.layoutOnly:
        return 2;
      case WorkKind.layoutAndPaint:
        return 3;
    }
  }

  /// workKind 降序 → cost 降序 → key 字典序升序。
  static int _comparePlanned(PlannedNode a, PlannedNode b) {
    final int byWork = _workRank(b.work) - _workRank(a.work);
    if (byWork != 0) {
      return byWork;
    }
    final int byCost = b.cost.compareTo(a.cost);
    if (byCost != 0) {
      return byCost;
    }
    return a.key.compareTo(b.key);
  }

  /// 可裁剪节点的丢弃顺序：cost 升序 → key 升序。
  static int _compareDroppable(PlannedNode a, PlannedNode b) {
    final int byCost = a.cost.compareTo(b.cost);
    if (byCost != 0) {
      return byCost;
    }
    return a.key.compareTo(b.key);
  }

  /// 规则 7：手写判，0 / 负数 / NaN / Inf 一律按 1.0。
  static double _sanitizeCost(double raw) {
    if (!(raw > 0) || !raw.isFinite) {
      return 1.0;
    }
    return raw;
  }
}
