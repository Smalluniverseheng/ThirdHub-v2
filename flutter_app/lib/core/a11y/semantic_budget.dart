// file: lib/core/a11y/semantic_budget.dart
import 'dart:collection';

/// 一个候选条目值不值得挂语义节点。
enum SemanticTier {
  visible, // 完全在视口内
  adjacent, // 视口外但在预取范围内
  groupHead, // 分组标题 / 日期条：永远是读屏的第一落点
  skip, // 不挂
}

/// 一个候选条目；hasMeaning 为 false（纯装饰、无描述）时无论 tier 多高都不进预算。
class SemanticCandidate {
  final String key;
  final SemanticTier tier;
  final int index;
  final bool hasMeaning;

  const SemanticCandidate({
    required this.key,
    required this.tier,
    required this.index,
    this.hasMeaning = true,
  });
}

/// 每次 allocate 的可变统计。放在 Expando 里是为了保留题目要求的 const 构造函数：
/// Dart 规定 const 构造函数所在类的实例字段必须全部是 final，直接放可变字段会编译报错。
class _BudgetState {
  int allocated = 0;
  int dropped = 0;
  final SplayTreeMap<String, SemanticTier> plan =
      SplayTreeMap<String, SemanticTier>((a, b) => a.compareTo(b));
}

/// 节点预算分配器：先算这一屏值得挂语义节点的条目，再记下本次分配快照。
class SemanticBudget {
  final int maxNodes;
  final bool keepGroupHeads;

  const SemanticBudget({this.maxNodes = 24, this.keepGroupHeads = true});

  static final Expando<_BudgetState> _states = Expando<_BudgetState>();

  _BudgetState get _state => _states[this] ??= _BudgetState();

  /// 上一次 allocate 的分配数；未调用过 allocate 时为 0。
  int get allocatedCount => _state.allocated;

  /// 上一次 allocate 中「够资格但没拿到额度」的数量；未调用过时为 0。
  /// hasMeaning=false 与 skip 的条目从来不参与预算，因此不计入 dropped。
  int get droppedCount => _state.dropped;

  /// 上次分配的 tier 快照：返回新建的不可修改 Map，调用方不能改；
  /// 内部用 SplayTreeMap，遍历顺序就是 key 字典序，便于日志 diff。
  /// 只包含真正拿到额度的 key，skip / 无语义 / 被挤掉的 key 不在其中。
  Map<String, SemanticTier> get lastPlan =>
      Map<String, SemanticTier>.unmodifiable(
        SplayTreeMap<String, SemanticTier>.from(
          _state.plan,
          (a, b) => a.compareTo(b),
        ),
      );

  /// tier 优先级：groupHead(0) > visible(1) > adjacent(2)，skip 排最后且已被过滤。
  static int _rank(SemanticTier tier) {
    if (tier == SemanticTier.groupHead) return 0;
    if (tier == SemanticTier.visible) return 1;
    if (tier == SemanticTier.adjacent) return 2;
    return 3;
  }

  /// 计算这一屏值得挂语义节点的 key。
  /// 排序为三级 tie-break：tier 优先级 → index 升序 → key 字典序，保证同输入同输出。
  /// 返回结果：新建的不可变列表，调用方不能修改（clear/add 会抛 UnsupportedError）；
  /// 内部不持有该列表，因此调用方即便拿到副本也无法影响内部状态。
  List<String> allocate(List<SemanticCandidate> candidates) {
    final state = _state;
    state.allocated = 0;
    state.dropped = 0;
    state.plan.clear();

    final eligible = <SemanticCandidate>[];
    for (final candidate in candidates) {
      if (!candidate.hasMeaning || candidate.tier == SemanticTier.skip) {
        continue;
      }
      eligible.add(candidate);
    }

    eligible.sort((a, b) {
      final byRank = _rank(a.tier).compareTo(_rank(b.tier));
      if (byRank != 0) return byRank;
      final byIndex = a.index.compareTo(b.index);
      if (byIndex != 0) return byIndex;
      return a.key.compareTo(b.key);
    });

    final chosen = <SemanticCandidate>[];
    if (keepGroupHeads) {
      // 刻意设计：组头先占额度且永不被挤出。即使组头数量 > maxNodes 也全保留，
      // 此时 visible 一个都不给 —— 宁可少挂可见项，也不让读屏失去结构。
      for (final candidate in eligible) {
        if (candidate.tier == SemanticTier.groupHead) {
          chosen.add(candidate);
        }
      }
      var slots = maxNodes - chosen.length;
      if (slots < 0) slots = 0;
      for (final candidate in eligible) {
        if (slots == 0) break;
        if (candidate.tier == SemanticTier.groupHead) continue;
        chosen.add(candidate);
        slots -= 1;
      }
    } else {
      // 组头与 visible / adjacent 一起按排序结果统一截断到 maxNodes。
      var slots = maxNodes;
      if (slots < 0) slots = 0;
      for (final candidate in eligible) {
        if (slots == 0) break;
        chosen.add(candidate);
        slots -= 1;
      }
    }

    final result = <String>[];
    for (final candidate in chosen) {
      result.add(candidate.key);
      state.plan[candidate.key] = candidate.tier;
    }
    state.allocated = result.length;
    state.dropped = eligible.length - result.length;
    return List<String>.unmodifiable(result);
  }
}
