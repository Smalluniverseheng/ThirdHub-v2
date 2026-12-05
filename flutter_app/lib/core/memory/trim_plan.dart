// file: lib/core/memory/trim_plan.dart

import 'pressure_levels.dart';

enum TrimAction {
  dropDecodeQueue, // 取消未开始的解码任务（最便宜）
  dropPrefetch, // 停掉预加载/预热
  shrinkImageCache, // 缩图片内存缓存配额
  dropDiskIndexCache, // 放磁盘索引缓存
  dropSemanticTree, // 丢语义节点缓存
  pauseVideoBuffers, // 释放视频预读缓冲
  stopBackgroundWork, // 停后台扫描等
}

class SubsystemBudget {
  const SubsystemBudget({
    required this.name,
    required this.currentBytes,
    required this.minBytes,
    required this.maxBytes,
  });

  final String name;
  final int currentBytes;
  final int minBytes;
  final int maxBytes;

  /// 本次最多能放掉多少：不为负数，且不会低于 [minBytes]。
  int get releasableBytes {
    final int floor = minBytes < 0 ? 0 : minBytes;
    return currentBytes > floor ? currentBytes - floor : 0;
  }

  /// 本次最多能长回多少：不为负数，且不会高于 [maxBytes]。
  int get growableBytes => maxBytes > currentBytes ? maxBytes - currentBytes : 0;

  @override
  String toString() => 'SubsystemBudget($name: $currentBytes '
      '[$minBytes..$maxBytes])';
}

class TrimPlanItem {
  const TrimPlanItem({
    required this.name,
    required this.action,
    required this.targetBytes,
    required this.releaseBytes,
    required this.skipped,
  });

  final String name;
  final TrimAction action;
  final int targetBytes;
  final int releaseBytes;
  final bool skipped;

  @override
  String toString() => 'TrimPlanItem($name, $action, target: $targetBytes, '
      'release: $releaseBytes, skipped: $skipped)';
}

class TrimPlan {
  const TrimPlan({
    required this.items,
    required this.totalReleaseBytes,
    required this.shortfallBytes,
  });

  final List<TrimPlanItem> items;
  final int totalReleaseBytes;
  final int shortfallBytes;

  @override
  String toString() => 'TrimPlan(total: $totalReleaseBytes, '
      'shortfall: $shortfallBytes, items: $items)';
}

enum WrapMode { proportional, priorityFirst }

/// 名字 → 动作的缺省推断规则（可用构造参数覆盖，业务命名不进纯逻辑层）。
class TrimActionRule {
  const TrimActionRule(this.keywords, this.action);

  final List<String> keywords;
  final TrimAction action;
}

class TrimPlanner {
  TrimPlanner({required this.arbiter, Map<String, TrimAction>? actionOf})
      : actionOf = actionOf ?? const <String, TrimAction>{};

  final PressureArbiter arbiter;

  /// 优先从这张表精确匹配；没命中再走关键词表，最后兜底到最便宜的动作。
  final Map<String, TrimAction> actionOf;

  static const List<TrimActionRule> _rules = <TrimActionRule>[
    TrimActionRule(
        <String>['decode', 'decoder', '解码'], TrimAction.dropDecodeQueue),
    TrimActionRule(<String>['prefetch', 'preload', '预加载', '预热'],
        TrimAction.dropPrefetch),
    TrimActionRule(<String>['image', 'photo', 'thumbnail', '图片', '缩略图'],
        TrimAction.shrinkImageCache),
    TrimActionRule(
        <String>['disk', 'index', '磁盘', '索引'], TrimAction.dropDiskIndexCache),
    TrimActionRule(<String>['semantic', '语义'], TrimAction.dropSemanticTree),
    TrimActionRule(<String>['video', '视频'], TrimAction.pauseVideoBuffers),
    TrimActionRule(<String>['background', 'scan', '后台', '扫描'],
        TrimAction.stopBackgroundWork),
  ];

  TrimAction actionFor(String name) {
    final TrimAction? exact = actionOf[name];
    if (exact != null) {
      return exact;
    }
    final String lower = name.toLowerCase();
    for (final TrimActionRule rule in _rules) {
      for (final String keyword in rule.keywords) {
        if (lower.contains(keyword)) {
          return rule.action;
        }
      }
    }
    // 未登记：按最便宜的动作处理，宁可少放也不误伤贵资源。
    return TrimAction.dropDecodeQueue;
  }

  /// 按等级生成计划；总释放量不足 bytesToRelease 时记 shortfall，不许超预算删。
  TrimPlan plan({
    required TrimLevel level,
    required int bytesToRelease,
    required List<SubsystemBudget> budgets,
    WrapMode wrap = WrapMode.proportional,
  }) {
    final int n = budgets.length;
    final List<int> capacity = List<int>.filled(n, 0);
    final List<int> release = List<int>.filled(n, 0);
    final List<TrimAction> actions =
        List<TrimAction>.filled(n, TrimAction.dropDecodeQueue);
    final List<int> allowedIdx = <int>[];
    int totalCapacity = 0;

    for (int i = 0; i < n; i++) {
      final SubsystemBudget budget = budgets[i];
      actions[i] = actionFor(budget.name);
      capacity[i] = budget.releasableBytes;
      // 等级不许的动作直接出局：gentle 不该动图片缓存。
      if (capacity[i] > 0 && arbiter.allows(level, actions[i])) {
        allowedIdx.add(i);
        totalCapacity += capacity[i];
      }
    }

    final int need = bytesToRelease > 0 ? bytesToRelease : 0;
    final int target = need > totalCapacity ? totalCapacity : need;

    if (target > 0) {
      if (wrap == WrapMode.priorityFirst) {
        final List<int> order = List<int>.of(allowedIdx);
        order.sort((int a, int b) {
          final int byAction = actions[a].index.compareTo(actions[b].index);
          return byAction != 0 ? byAction : a.compareTo(b);
        });
        int left = target;
        for (final int i in order) {
          if (left <= 0) {
            break;
          }
          final int take = capacity[i] < left ? capacity[i] : left;
          release[i] = take;
          left -= take;
        }
      } else if (target == totalCapacity) {
        for (final int i in allowedIdx) {
          release[i] = capacity[i];
        }
      } else {
        int assigned = 0;
        for (final int i in allowedIdx) {
          final int share = _mulDiv(target, capacity[i], totalCapacity);
          release[i] = share;
          assigned += share;
        }
        // 整除丢掉的零头按输入顺序补，保证总和恰好等于 target。
        int leftover = target - assigned;
        for (int pass = 0; pass < allowedIdx.length && leftover > 0; pass++) {
          for (final int i in allowedIdx) {
            if (leftover <= 0) {
              break;
            }
            if (release[i] < capacity[i]) {
              release[i] = release[i] + 1;
              leftover -= 1;
            }
          }
        }
      }
    }

    final List<TrimPlanItem> items = <TrimPlanItem>[];
    int totalRelease = 0;
    for (int i = 0; i < n; i++) {
      final int r = release[i];
      totalRelease += r;
      items.add(TrimPlanItem(
        name: budgets[i].name,
        action: actions[i],
        targetBytes: budgets[i].currentBytes - r,
        releaseBytes: r,
        skipped: r == 0,
      ));
    }

    return TrimPlan(
      items: items,
      totalReleaseBytes: totalRelease,
      shortfallBytes: need > totalRelease ? need - totalRelease : 0,
    );
  }

  /// 恢复：放回多少（规则 10）。非 none 等级一律不放，且总量封顶可长量。
  Map<String, int> restorePlan({
    required TrimLevel level,
    required List<SubsystemBudget> budgets,
    required int freedFreshBytes,
  }) {
    if (level != TrimLevel.none || freedFreshBytes <= 0) {
      return <String, int>{};
    }
    final int n = budgets.length;
    final List<int> growable = List<int>.filled(n, 0);
    final List<TrimAction> actions =
        List<TrimAction>.filled(n, TrimAction.dropDecodeQueue);
    int totalGrowable = 0;
    for (int i = 0; i < n; i++) {
      actions[i] = actionFor(budgets[i].name);
      growable[i] = budgets[i].growableBytes;
      totalGrowable += growable[i];
    }
    int left = freedFreshBytes > totalGrowable ? totalGrowable : freedFreshBytes;

    // 与 priorityFirst 相反：最后被动到的先还（贵的先长回来）。
    final List<int> order = List<int>.generate(n, (int i) => i);
    order.sort((int a, int b) {
      final int byAction = actions[b].index.compareTo(actions[a].index);
      return byAction != 0 ? byAction : b.compareTo(a);
    });

    final Map<String, int> out = <String, int>{};
    for (final int i in order) {
      if (left <= 0) {
        break;
      }
      final int take = growable[i] < left ? growable[i] : left;
      if (take <= 0) {
        continue;
      }
      final String key = budgets[i].name;
      out[key] = (out[key] ?? 0) + take;
      left -= take;
    }
    return out;
  }
}

/// `a * b / c` 的整数版：BigInt 中转，避免大字节数相乘溢出 64 位。
int _mulDiv(int a, int b, int c) {
  if (c <= 0) {
    return 0;
  }
  return (BigInt.from(a) * BigInt.from(b) ~/ BigInt.from(c)).toInt();
}
