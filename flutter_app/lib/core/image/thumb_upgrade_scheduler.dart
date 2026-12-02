// file: lib/core/image/thumb_upgrade_scheduler.dart
//
// 依赖约束：只依赖 `dart:core` 与同目录的 thumb_tier.dart。
// 时间全部由外部注入（nowMs），本文件不出现 DateTime.now() / Timer / Future.delayed。

import 'thumb_tier.dart';

/// 一次升级请求的结论。
class UpgradeDecision {
  const UpgradeDecision({
    required this.adopt,
    required this.tier,
    required this.reason,
  });

  /// 是否采纳这张结果（false = 直接丢弃，不刷新 UI）。
  final bool adopt;

  /// 采纳后应显示的层级（adopt=false 时是当前层级）。
  final ThumbTier tier;

  /// 'stale' | 'same-tier' | 'cooldown' | 'ok' | 'downgrade'
  final String reason;

  @override
  String toString() =>
      'UpgradeDecision(adopt: $adopt, tier: ${tier.name}, reason: $reason)';
}

/// 一个格子的追踪状态。
class _CellState {
  _CellState({
    required this.tier,
    required this.generation,
    required this.trackedAtMs,
  });

  /// 当前应显示的层级。
  ThumbTier tier;

  /// 生成号。每次 `track` 同一 key 都会 +1，用来作废旧的在途结果。
  int generation;

  /// 本次 track 的时刻，单位：ms。用于 dwell（防闪）计时。
  int trackedAtMs;

  /// 是否已经采纳过至少一次升级。dwell 只对首次升级生效。
  bool hasAdopted = false;

  /// 最近一次 `requestUpgrade` 请求的目标层级（只作观测用，不参与判定）。
  ThumbTier? lastRequested;
}

/// 纯编排器：不持有 Widget、不做网络、不解码，只决定
/// 「当前该显示哪一级、什么时候允许升级、迟到的结果要不要采纳」。
///
/// 计数设计：所有 `onLoaded` 都走 `_reject` / `_accept` 两个出口，
/// 因此每条分支都恰好记一次账，[totalDecisions] 恒等于回调次数。
class ThumbUpgradeScheduler {
  ThumbUpgradeScheduler({
    this.minDwellMs = 300,
    this.cooldownMs = 120,
    this.sizeChangedEpsilon = 0.5,
  });

  /// 当前层级至少显示这么久才允许升级（防闪），单位：ms。
  /// 只对**首次**升级生效；`nowMs - trackedAtMs >= minDwellMs` 才放行（闭区间）。
  final int minDwellMs;

  /// 两次**采纳**之间的最小间隔（防抖），单位：ms。全局生效（跨格子共享）。
  /// `nowMs - lastAdoptMs >= cooldownMs` 才放行（闭区间）。
  final int cooldownMs;

  /// 内容尺寸变化超过这个值才算"会抖"，单位：px。
  final double sizeChangedEpsilon;

  final Map<Object, _CellState> _cells = <Object, _CellState>{};

  /// 上一次**采纳**的时刻，单位：ms。全局唯一，初始为 null（第一次不受 cooldown 限制）。
  int? _lastAdoptMs;

  final Map<String, int> _ledger = <String, int>{};

  int _adoptedCount = 0;
  int _nondistinctCount = 0;
  int _droppedStaleCount = 0;
  int _droppedCooldownCount = 0;
  int _sameTierDroppedCount = 0;
  int _downgradeDroppedCount = 0;

  /// `requestUpgrade` 因 dwell/cooldown/层级非法而在请求阶段就被判定"现在升级没意义"的次数。
  /// 注意：这是**请求阶段**的统计，不产生 [UpgradeDecision]，不计入 [totalDecisions]。
  int _cooldownSkipCount = 0;

  /// `requestUpgrade` 打到未 track 的 key 上而忽略的次数。
  int _ignoredRequestCount = 0;

  /// 开始追踪一个格子。同一 key 重复调用视为"格子被复用"，必须重置状态。
  ///
  /// 重置内容：`generation += 1`（废掉所有在途旧结果）、`trackedAtMs = nowMs`
  /// （dwell 重新计时）、`hasAdopted = false`、`tier = initial`。
  void track({
    required Object key,
    required ThumbTier initial,
    required int nowMs,
  }) {
    final _CellState? prev = _cells[key];
    _cells[key] = _CellState(
      tier: initial,
      generation: prev == null ? 1 : prev.generation + 1,
      trackedAtMs: nowMs,
    );
  }

  /// 有人请求升级（拿到了更高层级的图）。
  ///
  /// 本方法**不做决定**，只做两件事：记录请求意图（观测用）+ 统计"现在请求也升不上去"的次数。
  /// 真正的采纳/丢弃一律在 [onLoaded] 里定夺，避免"请求阶段放行、回调阶段再拒"的口径分裂。
  void requestUpgrade({
    required Object key,
    required ThumbTier to,
    required int nowMs,
  }) {
    final _CellState? cell = _cells[key];
    if (cell == null) {
      _ignoredRequestCount++;
      return;
    }
    cell.lastRequested = to;
    if (!ThumbTiers.canUpgrade(cell.tier, to)) {
      _cooldownSkipCount++;
      return;
    }
    if (!cell.hasAdopted && _elapsed(nowMs, cell.trackedAtMs) < minDwellMs) {
      _cooldownSkipCount++;
      return;
    }
    final int? last = _lastAdoptMs;
    if (last != null && _elapsed(nowMs, last) < cooldownMs) {
      _cooldownSkipCount++;
      return;
    }
  }

  /// 高清图完成任务回调（可能迟到）。[generation] 不匹配即丢弃。
  UpgradeDecision onLoaded({
    required Object key,
    required ThumbTier tier,
    required int generation,
    required int nowMs,
  }) {
    final _CellState? cell = _cells[key];

    // 1) 未 track：不建状态、不抛，直接当迟到结果丢掉。
    if (cell == null) {
      return _reject(ThumbTier.placeholder, 'stale');
    }

    // 2) 生成号不匹配：格子已被复用（或已 forget），迟到结果绝不落到新格子上。
    if (generation != cell.generation) {
      return _reject(cell.tier, 'stale');
    }

    // 3) 同级：不刷新 lastAdoptMs，否则会把后续合法升级一起挡掉。
    if (tier == cell.tier) {
      return _reject(cell.tier, 'same-tier');
    }

    // 4) 降级：绝不回退。
    if (!ThumbTiers.canUpgrade(cell.tier, tier)) {
      return _reject(cell.tier, 'downgrade');
    }

    // 5) dwell（防闪）：只对首次升级生效。
    if (!cell.hasAdopted &&
        _elapsed(nowMs, cell.trackedAtMs) < minDwellMs) {
      return _reject(cell.tier, 'cooldown');
    }

    // 6) cooldown（防抖）：距上一次采纳不足 cooldownMs 就丢。
    final int? lastAdoptMs = _lastAdoptMs;
    if (lastAdoptMs != null && _elapsed(nowMs, lastAdoptMs) < cooldownMs) {
      return _reject(cell.tier, 'cooldown');
    }

    // 7) 采纳。
    return _accept(cell, tier, nowMs);
  }

  /// 随便什么时候都可以问"现在该显示什么"。未 track 的 key 返回 placeholder。
  ThumbTier currentTier(Object key) =>
      _cells[key]?.tier ?? ThumbTier.placeholder;

  /// 取某个格子当前的生成号；调用方在发起请求时必须把它一起带上，回调时原样回传。
  /// 未 track 返回 0（这样的 generation 永远匹配不上，回调会被判 stale）。
  int generationOf(Object key) => _cells[key]?.generation ?? 0;

  /// 最近一次请求的层级（观测用）；没有则返回 null。
  ThumbTier? lastRequestedTier(Object key) => _cells[key]?.lastRequested;

  /// 停止追踪。之后携带旧 generation 的回调仍然被丢弃；再次 track 视为全新。
  void forget(Object key) {
    _cells.remove(key);
  }

  /// 内容尺寸变化是否会导致"抖一下"：差值 `> sizeChangedEpsilon` 才算。
  bool willResize(int oldEdge, int newEdge) =>
      willResizeScaled(oldEdge.toDouble(), newEdge.toDouble());

  /// [willResize] 的 double 版本，便于验证 epsilon 的边界。
  bool willResizeScaled(double oldEdge, double newEdge) =>
      (newEdge - oldEdge).abs() > sizeChangedEpsilon;

  /// 采纳次数（只统计"真的改尺寸"的采纳）。
  int get adoptedCount => _adoptedCount;

  /// 采纳了但尺寸几乎没变（层不同、尺寸不抖）的次数。不累加 [adoptedCount]。
  int get nondistinctCount => _nondistinctCount;

  int get droppedStaleCount => _droppedStaleCount;

  int get droppedCooldownCount => _droppedCooldownCount;

  /// 同级被丢弃的次数。计数守恒时它必须和上面几个一起对齐。
  int get sameTierDroppedCount => _sameTierDroppedCount;

  /// 降级被丢弃的次数。
  int get downgradeDroppedCount => _downgradeDroppedCount;

  int get cooldownSkipCount => _cooldownSkipCount;

  int get ignoredRequestCount => _ignoredRequestCount;

  /// 回调总决策数 = 六个出口之和，恒等于 `onLoaded` 被调用的次数。
  int get totalDecisions =>
      _adoptedCount +
      _nondistinctCount +
      _droppedStaleCount +
      _droppedCooldownCount +
      _sameTierDroppedCount +
      _downgradeDroppedCount;

  /// 按 reason 记账的账本（只读快照），用于对账时逐项 print/断言。
  Map<String, int> get reasonLedger => Map<String, int>.unmodifiable(_ledger);

  // ---------------------------------------------------------------------------
  // 内部：两个唯一出口，保证每条分支都记账。
  // ---------------------------------------------------------------------------

  UpgradeDecision _reject(ThumbTier tier, String reason) {
    if (reason == 'stale') {
      _droppedStaleCount++;
    } else if (reason == 'cooldown') {
      _droppedCooldownCount++;
    } else if (reason == 'same-tier') {
      _sameTierDroppedCount++;
    } else if (reason == 'downgrade') {
      _downgradeDroppedCount++;
    }
    _ledger[reason] = (_ledger[reason] ?? 0) + 1;
    return UpgradeDecision(adopt: false, tier: tier, reason: reason);
  }

  UpgradeDecision _accept(_CellState cell, ThumbTier tier, int nowMs) {
    final int oldEdge = ThumbTiers.of(cell.tier).edge;
    final int newEdge = ThumbTiers.of(tier).edge;

    cell.tier = tier;
    cell.hasAdopted = true;
    _lastAdoptMs = nowMs;

    if (willResize(oldEdge, newEdge)) {
      _adoptedCount++;
    } else {
      // 层不同但尺寸几乎不变：允许采纳（更清晰没有副作用），但不算一次"有效替换"。
      _nondistinctCount++;
    }
    _ledger['ok'] = (_ledger['ok'] ?? 0) + 1;
    return UpgradeDecision(adopt: true, tier: tier, reason: 'ok');
  }

  /// 单调时钟差值，负数（时钟回拨）按 0 处理 —— 视为"刚发生"，不会误判为可以升级。
  int _elapsed(int nowMs, int sinceMs) {
    final int diff = nowMs - sinceMs;
    return diff < 0 ? 0 : diff;
  }
}
