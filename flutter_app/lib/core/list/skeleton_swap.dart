// file: lib/core/list/skeleton_swap.dart

/// 骨架屏 → 真内容的布局稳定规划器（纯逻辑，无 Flutter 依赖）。
///
/// 输入：占位规格 + 真内容到达 + 视口与锚点信息。
/// 输出：本帧要提交的调整、锚点补偿量、是否压帧、被延后的 key。
library;

enum PlaceholderKind { text, image, video, unknown }

/// 一条占位条目。
class PlaceholderSpec {
  const PlaceholderSpec({
    required this.key,
    required this.kind,
    required this.estimatedExtent, // 预估高度（px），<= 0 视为未预估
    required this.top, // 占位排在列表里的顶部偏移（只用于判断在视口哪一侧）
  });
  final String key;
  final PlaceholderKind kind;
  final double estimatedExtent;
  final double top;
}

/// 一条真内容到达。
class ContentArrival {
  const ContentArrival({
    required this.key,
    required this.actualExtent,
    required this.arrivedAtMs,
  });
  final String key;
  final double actualExtent;
  final int arrivedAtMs;
}

/// 单条调整。
class SwapAdjustment {
  const SwapAdjustment({
    required this.key,
    required this.delta, // 新高 - 预估（正 = 变高）
    required this.anchorDelta, // 要加到「视口锚点偏移」上的量（正 = 内容整体下移）
    required this.reason, // 'within-tolerance' | 'above-viewport' | 'below-viewport' | 'in-viewport'
  });
  final String key;
  final double delta;
  final double anchorDelta;
  final String reason;
}

/// 一次提交的计划。
class SwapPlan {
  const SwapPlan({
    required this.adjustments,
    required this.totalDelta,
    required this.anchorDelta,
    required this.commitThisFrame,
    required this.deferredKeys,
    required this.estimatedUnreliable,
  });
  final List<SwapAdjustment> adjustments;
  final double totalDelta; // 所有 delta 的算术和
  final double anchorDelta; // 要一次性加到锚点上的量（视口上方全额 + 相交区半额之和）
  final bool commitThisFrame; // false = 这一帧先压住，等下一条
  final List<String> deferredKeys;
  final bool estimatedUnreliable;
}

class SkeletonSwapPlanner {
  SkeletonSwapPlanner({
    this.tolerance = 2.0, // |delta| <= 它就算"没变"
    this.quietWindowMs = 16, // 同一窗口内到达的合并成一次提交
    this.unreliableRatio = 0.5, // 累计偏差超过预估的 50% → 预估不可信
    this.emaAlpha = 0.3, // 按 kind 修正预估中位数
  });

  final double tolerance;
  final int quietWindowMs;
  final double unreliableRatio;
  final double emaAlpha;

  /// 各 kind 的内置默认预估（无样本时的兜底）。
  static const Map<PlaceholderKind, double> _defaults =
      <PlaceholderKind, double>{
    PlaceholderKind.text: 88.0,
    PlaceholderKind.image: 160.0,
    PlaceholderKind.video: 220.0,
    PlaceholderKind.unknown: 120.0,
  };

  /// 按 kind 的当前预估（EMA 修正 / 不可信时直接被改成实测中位数）。
  final Map<PlaceholderKind, double> _estimates = <PlaceholderKind, double>{
    for (final PlaceholderKind k in PlaceholderKind.values) k: _defaults[k]!,
  };

  /// 按 kind 的实测样本（插入时即保持有序，便于取中位数，不调用 sort）。
  final Map<PlaceholderKind, List<double>> _samples =
      <PlaceholderKind, List<double>>{
    for (final PlaceholderKind k in PlaceholderKind.values) k: <double>[],
  };

  /// 按 kind 的累计 |delta|（只累计真正提交的）。
  final Map<PlaceholderKind, double> _cumulativeAbsDelta =
      <PlaceholderKind, double>{
    for (final PlaceholderKind k in PlaceholderKind.values) k: 0.0,
  };

  /// 已被判定"预估不可信"的 kind 集合。
  final Set<PlaceholderKind> _unreliableKinds = <PlaceholderKind>{};

  /// 已记账的 key（跨 plan 调用持久；缩略图→大图的第二次到达因此被忽略）。
  final Set<String> _seenKeys = <String>{};

  double _clampedAlpha() {
    if (emaAlpha <= 0) return 0.0;
    if (emaAlpha > 1) return 1.0;
    return emaAlpha;
  }

  /// 按 kind 给预估（已含 EMA 修正）；没有样本时给内置默认。
  double estimateFor(PlaceholderKind kind) =>
      _estimates[kind] ?? _defaults[kind]!;

  /// 某 kind 当前的实测中位数（样本数 0 时返回内置默认）。
  double observedFor(PlaceholderKind kind) {
    final List<double> s = _samples[kind]!;
    if (s.isEmpty) return _defaults[kind]!;
    final int mid = s.length ~/ 2;
    if (s.length.isOdd) return s[mid];
    return (s[mid - 1] + s[mid]) / 2;
  }

  /// 有序插入样本（二分查找插入点，保持列表有序，无需 sort）。
  void _insertSample(PlaceholderKind kind, double value) {
    final List<double> s = _samples[kind]!;
    int lo = 0;
    int hi = s.length;
    while (lo < hi) {
      final int mid = (lo + hi) ~/ 2;
      if (s[mid] < value) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    s.insert(lo, value);
  }

  static bool _isDirty(double actualExtent) =>
      !actualExtent.isFinite || actualExtent <= 0;

  /// 喂一批到达（同一帧/同一窗口内的多条），返回这一帧要不要提交、怎么提交。
  SwapPlan plan({
    required List<PlaceholderSpec> specs,
    required List<ContentArrival> arrivals,
    required double viewportTop,
    required double viewportBottom,
    required int nowMs,
  }) {
    final Map<String, PlaceholderSpec> specByKey = <String, PlaceholderSpec>{
      for (final PlaceholderSpec s in specs) s.key: s,
    };

    // 规则 2：同一 key 只算第一次 —— arrivedAtMs 早的为 canonical；
    // arrivedAtMs 相同则取输入顺序靠前的那条。其余同 key 出现直接忽略。
    final Map<String, int> canonicalIndex = <String, int>{};
    for (int i = 0; i < arrivals.length; i++) {
      final ContentArrival a = arrivals[i];
      final int? cur = canonicalIndex[a.key];
      if (cur == null || a.arrivedAtMs < arrivals[cur].arrivedAtMs) {
        canonicalIndex[a.key] = i;
      }
    }

    // 规则 5 前半：安静窗口判定。只考察"canonical + 未见过 + 有 spec + 非脏"
    // 的有效到达；脏入参与重复 key 不算"到达"。
    bool anyRecent = false;
    if (quietWindowMs > 0) {
      for (int i = 0; i < arrivals.length; i++) {
        final ContentArrival a = arrivals[i];
        if (canonicalIndex[a.key] != i) continue;
        if (_seenKeys.contains(a.key)) continue;
        if (!specByKey.containsKey(a.key)) continue;
        if (_isDirty(a.actualExtent)) continue;
        if (nowMs - a.arrivedAtMs < quietWindowMs) {
          anyRecent = true;
          break;
        }
      }
    }
    final bool commit = quietWindowMs <= 0 ? true : !anyRecent;

    final List<SwapAdjustment> adjustments = <SwapAdjustment>[];
    final List<String> deferredKeys = <String>[];
    double totalDelta = 0.0;
    double anchorDelta = 0.0;

    for (int i = 0; i < arrivals.length; i++) {
      final ContentArrival a = arrivals[i];
      // 重复 key（非 canonical）：直接忽略，不产生 adjustment 也不进 deferred。
      if (canonicalIndex[a.key] != i) continue;
      // 已记账的 key（含上一批已提交的）：忽略。
      if (_seenKeys.contains(a.key)) continue;

      final PlaceholderSpec? spec = specByKey[a.key];
      // 规则 1：脏入参 / 无 spec，先于一切拦截 —— 视为未到达，
      // 进 deferredKeys，不写样本、不记账、不记已见。
      if (spec == null || _isDirty(a.actualExtent)) {
        deferredKeys.add(a.key);
        continue;
      }

      // 规则 5 后半：被压帧的有效到达进 deferredKeys，不算调整、不写样本、不记已见。
      if (!commit) {
        deferredKeys.add(a.key);
        continue;
      }

      // 规则 3：差值。estimatedExtent <= 0 时用 estimateFor(kind)。
      final double est = spec.estimatedExtent > 0
          ? spec.estimatedExtent
          : estimateFor(spec.kind);
      final double delta = a.actualExtent - est;

      final double adjAnchor;
      final String reason;
      if (delta.abs() <= tolerance) {
        // |delta| <= tolerance 算"没变"，但仍要写样本（见下方记账段）。
        adjAnchor = 0.0;
        reason = 'within-tolerance';
      } else {
        // 规则 4：可见区归属用 spec.top 与预估高度（不是 actualExtent）。
        final double bottom = spec.top + est;
        if (bottom <= viewportTop) {
          adjAnchor = delta; // 完全在视口上方：全额补偿，视觉不动。
          reason = 'above-viewport';
        } else if (spec.top >= viewportBottom) {
          adjAnchor = 0.0; // 完全在视口下方：不管。
          reason = 'below-viewport';
        } else {
          adjAnchor = 0.5 * delta; // 与视口相交：只补一半，避免手指下那行弹起。
          reason = 'in-viewport';
        }
      }

      adjustments.add(SwapAdjustment(
        key: a.key,
        delta: delta,
        anchorDelta: adjAnchor,
        reason: reason,
      ));
      totalDelta += delta;
      anchorDelta += adjAnchor;
      _seenKeys.add(a.key);

      // 写样本 + 累计偏差（只累计真正提交的）。
      _insertSample(spec.kind, a.actualExtent);
      _cumulativeAbsDelta[spec.kind] =
          _cumulativeAbsDelta[spec.kind]! + delta.abs();

      // 规则 7：EMA 修正。alpha <= 0 不修正；> 1 直接取实测。
      final double alpha = _clampedAlpha();
      if (alpha > 0) {
        final double cur = estimateFor(spec.kind);
        _estimates[spec.kind] = cur + alpha * (a.actualExtent - cur);
      }

      // 规则 6：累计偏差超过预估的 unreliableRatio 倍 → 不可信，
      // 直接把该 kind 预估改成实测中位数（跳过 EMA）。
      if (!_unreliableKinds.contains(spec.kind)) {
        final double threshold = unreliableRatio * estimateFor(spec.kind);
        if (_cumulativeAbsDelta[spec.kind]! > threshold) {
          _unreliableKinds.add(spec.kind);
          _estimates[spec.kind] = observedFor(spec.kind);
        }
      }
    }

    return SwapPlan(
      adjustments: adjustments,
      totalDelta: totalDelta,
      anchorDelta: anchorDelta,
      commitThisFrame: commit,
      deferredKeys: deferredKeys,
      estimatedUnreliable: _unreliableKinds.isNotEmpty,
    );
  }
}
