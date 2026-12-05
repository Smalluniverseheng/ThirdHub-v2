// file: lib/core/media/warmup_bridge.dart

import 'dart:collection';

/// 一天的毫秒数。所有时间计算都不读系统时钟，只用注入的时间源。
const int kOneDayMs = 24 * 60 * 60 * 1000;

/// 优先级分层名称（对外常量，避免用例里写裸字符串）。
const String kTierInteractive = 'interactive';
const String kTierVisible = 'visible';
const String kTierWarmup = 'warmup';

/// 空 key 占位符：不返回 `''`，避免和"没有 key"在 Map 里混为一谈。
const String kEmptyKey = '#empty';

/// 时间注入：返回毫秒时间戳。测试里用固定值，生产里接 Stopwatch / 平台时钟。
typedef ClockFn = int Function();

/// 扫描产出的单项。不可变值对象。
class MediaItem {
  const MediaItem({
    required this.path,
    required this.width,
    required this.height,
    required this.bytes,
    required this.mtimeMs,
  });

  final String path;
  final int width;
  final int height;
  final int bytes;
  final int mtimeMs;

  MediaItem copyWith({
    String? path,
    int? width,
    int? height,
    int? bytes,
    int? mtimeMs,
  }) {
    return MediaItem(
      path: path ?? this.path,
      width: width ?? this.width,
      height: height ?? this.height,
      bytes: bytes ?? this.bytes,
      mtimeMs: mtimeMs ?? this.mtimeMs,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MediaItem &&
        other.path == path &&
        other.width == width &&
        other.height == height &&
        other.bytes == bytes &&
        other.mtimeMs == mtimeMs;
  }

  @override
  int get hashCode => Object.hash(path, width, height, bytes, mtimeMs);

  @override
  String toString() =>
      'MediaItem($path ${width}x$height ${bytes}B mtime=$mtimeMs)';
}

/// 解码队列接口。真实实现不 import，只依赖该抽象，便于纯 Dart 单测。
abstract class DecodeSink {
  /// 返回 token；队列满/被拒时返回 null（**不抛**）。
  Object? enqueue({required String key, required int priority});

  void cancel(Object token);

  void promote(Object token, {required int priority});
}

/// 一次成功派发。
class Dispatch {
  const Dispatch({
    required this.key,
    required this.index,
    required this.priority,
    required this.tier,
    required this.token,
  });

  final String key;
  final int index;
  final int priority;
  final String tier;
  final Object token;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is Dispatch &&
        other.key == key &&
        other.index == index &&
        other.priority == priority &&
        other.tier == tier &&
        other.token == token;
  }

  @override
  int get hashCode => Object.hash(key, index, priority, tier, token);

  @override
  String toString() => 'Dispatch($tier $priority #$index $key)';
}

/// `take` 的返回。dispatched 为空列表表示本次一张都没派出去。
class WarmupTakeResult {
  const WarmupTakeResult({
    required this.dispatched,
    required this.reason,
    required this.budgetLeftMs,
  });

  final List<Dispatch> dispatched;
  final String reason;
  final int budgetLeftMs;

  bool get isEmpty => dispatched.isEmpty;

  @override
  String toString() =>
      'WarmupTakeResult(${dispatched.length} dispatched, $reason, '
      'budgetLeft=$budgetLeftMs)';
}

/// 把"扫描流"桥到"解码队列"的调度器。
///
/// 关键取舍：
/// - 流式 offer，从不缓存整棵树，只压一个受 [warmupTierCap] 限制的待办堆。
/// - 让路优先：可见突发期间 warmup 层不再出队，但不取消已在管道里的任务
///   （重启解码的代价高于复用）。
/// - 预算为硬栅栏：跑满后 warmup 永久停发，直到 [resetBudget] 显式放行。
class WarmupBridge {
  WarmupBridge({
    required this.sink,
    int focusIndex = 0,
    this.budgetMs = 2000,
    this.resumeCooldownMs = 400,
    this.warmupTierCap = 200,
    ClockFn? clock,
  })  : _focusIndex = focusIndex < 0 ? 0 : focusIndex,
        _clock = clock;

  final DecodeSink sink;

  /// 预热时间预算（毫秒）。跑满后除了 interactive/visible 一律停发。
  final int budgetMs;

  /// 突发结束后的冷却（毫秒），防止每帧 begin/end 让预热抖动。
  final int resumeCooldownMs;

  /// 待办里 warmup 层的数量上限，超出淘汰优先级最低者。
  final int warmupTierCap;

  final ClockFn? _clock;

  /// 待办队列（按需排序，不维护有序结构：一次 take 的 max 很小）。
  final List<_Entry> _pending = <_Entry>[];

  /// key -> entry。含已派发（token != null）的条目，否则无法 promote。
  final LinkedHashMap<String, _Entry> _byKey = LinkedHashMap<String, _Entry>();

  int _focusIndex;
  int _maxIndexSeen = 0;
  int _warmupPending = 0;

  int? _startedAtMs;
  int _lastNowMs = 0;
  int _lastBurstEndMs = 0;
  bool _hasBurstEnd = false;
  bool _inBurst = false;
  bool _budgetExhausted = false;
  bool _disposed = false;

  int _offered = 0;
  int _deduped = 0;
  int _ignoredLower = 0;
  int _queued = 0;
  int _promoted = 0;
  int _preempted = 0;
  int _rejectedBySink = 0;
  int _badTier = 0;
  int _evicted = 0;
  int _taken = 0;
  int _dispatchedCount = 0;

  // ---------------------------------------------------------------- 对外读口

  int get focusIndex => _focusIndex;
  int get pendingCount => _disposed ? 0 : _pending.length;
  int get offered => _offered;
  int get deduped => _deduped;
  int get ignoredLower => _ignoredLower;
  int get queued => _queued;
  int get promoted => _promoted;
  int get preemptedCount => _preempted;
  int get rejectedBySink => _rejectedBySink;
  int get badTier => _badTier;
  int get evicted => _evicted;
  int get taken => _taken;

  /// 已成功交给 DecodeSink 的累计数量（`taken - rejectedBySink`）。
  int get dispatchedCount => _dispatchedCount;

  /// 当前仍在管道里（已派发未回收）的 warmup 条目数。
  int get inFlightWarmupCount {
    if (_disposed) return 0;
    var n = 0;
    for (final e in _byKey.values) {
      if (e.token != null && e.tier == kTierWarmup) n++;
    }
    return n;
  }

  bool get isInVisibleBurst => _inBurst;
  bool get isBudgetExhausted => _budgetExhausted;

  // ------------------------------------------------------------------- 入队

  /// 收一个扫描/可见性产出。永不抛；非法 tier 降级为 warmup 并计 [badTier]。
  void offer(MediaItem item, {required String tier, required int index}) {
    if (_disposed) return;
    _offered++;

    var safeTier = tier;
    if (safeTier != kTierInteractive &&
        safeTier != kTierVisible &&
        safeTier != kTierWarmup) {
      safeTier = kTierWarmup;
      _badTier++;
    }

    final safeIndex = index < 0 ? 0 : index;
    if (safeIndex > _maxIndexSeen) _maxIndexSeen = safeIndex;

    final key = normalizeKey(item.path);
    final priority = _priorityFor(
      tier: safeTier,
      index: safeIndex,
      mtimeMs: item.mtimeMs,
    );

    final existing = _byKey[key];
    if (existing == null) {
      _queued++;
      final entry = _Entry(
        key: key,
        item: item,
        tier: safeTier,
        index: safeIndex,
        priority: priority,
      );
      _byKey[key] = entry;
      _pending.add(entry);
      if (safeTier == kTierWarmup) {
        _warmupPending++;
        _enforceCap();
      }
      return;
    }

    if (priority > existing.priority) {
      _promoted++;
      final wasWarmup = existing.tier == kTierWarmup;
      final isWarmup = safeTier == kTierWarmup;
      existing
        ..item = item
        ..tier = safeTier
        ..index = safeIndex
        ..priority = priority;
      if (wasWarmup && !isWarmup) {
        _warmupPending--;
      } else if (!wasWarmup && isWarmup) {
        _warmupPending++;
        _enforceCap();
      }
      final token = existing.token;
      // 已在管道里：调 promote 而不是重新入队（避免同一 key 两份解码）。
      if (token != null) {
        try {
          sink.promote(token, priority: priority);
        } catch (_) {
          // 队列侧异常不外溢。
        }
      }
      return;
    }

    if (priority == existing.priority) {
      // 同优先级重复 offer：只刷新元数据，不产生新任务。
      existing.item = item;
      _deduped++;
      return;
    }

    _ignoredLower++;
  }

  // ------------------------------------------------------------------- 出队

  WarmupTakeResult take({required int nowMs, int max = 1}) {
    if (_disposed) {
      return const WarmupTakeResult(
        dispatched: <Dispatch>[],
        reason: 'disposed',
        budgetLeftMs: 0,
      );
    }

    _lastNowMs = nowMs;
    _startedAtMs ??= nowMs;
    var used = nowMs - _startedAtMs!;
    if (used < 0) used = 0;
    if (used >= budgetMs) _budgetExhausted = true;

    final limit = max <= 0 ? 1 : max;
    final warmupAllowed = !_inBurst && !_budgetExhausted && _cooldownElapsed(nowMs);

    // `priority` 是入队那一刻的快照，而 focus 越界时的上界 `_maxIndexSeen` 会随扫描
    // 不断变大（也许 offer 之后才 setFocusIndex）。不重算的话，"focus 越界夹到已见最大
    // index"只对最后进队的那几条生效，先入队的仍按旧焦点算的分数排队。
    for (final e in _pending) {
      e.priority = _priorityFor(
        tier: e.tier,
        index: e.index,
        mtimeMs: e.item.mtimeMs,
      );
    }

    final candidates = <_Entry>[];
    for (final e in _pending) {
      if (e.tier == kTierWarmup && !warmupAllowed) continue;
      candidates.add(e);
    }
    if (candidates.length > 1) candidates.sort(_compare);

    final out = <Dispatch>[];
    var attempts = 0;
    for (final e in candidates) {
      if (attempts >= limit) break;
      attempts++;
      _taken++;

      Object? token;
      try {
        token = sink.enqueue(key: e.key, priority: e.priority);
      } catch (_) {
        token = null;
      }

      if (token == null) {
        // 队列满：留在待办里，下一轮再试。丢掉就等于静默丢图。
        _rejectedBySink++;
        continue;
      }

      _dispatchedCount++;
      _pending.remove(e);
      if (e.tier == kTierWarmup) _warmupPending--;
      e.token = token;
      out.add(
        Dispatch(
          key: e.key,
          index: e.index,
          priority: e.priority,
          tier: e.tier,
          token: token,
        ),
      );
    }

    return WarmupTakeResult(
      dispatched: List<Dispatch>.unmodifiable(out),
      reason: _reasonFor(
        dispatched: out.length,
        warmupAllowed: warmupAllowed,
        hadCandidate: candidates.isNotEmpty,
      ),
      budgetLeftMs: _budgetLeft(used),
    );
  }

  // ------------------------------------------------------------- 让路/冷却

  void beginVisibleBurst({required int nowMs}) {
    if (_disposed) return;
    _lastNowMs = nowMs;
    _startedAtMs ??= nowMs;
    if (_inBurst) return;
    _inBurst = true;
    // 不取消已在管道里的预热任务，只记账，便于观测让路代价。
    _preempted += inFlightWarmupCount;
  }

  void endVisibleBurst({required int nowMs}) {
    if (_disposed) return;
    _lastNowMs = nowMs;
    _inBurst = false;
    _lastBurstEndMs = nowMs;
    _hasBurstEnd = true;
  }

  void setFocusIndex(int index) {
    if (_disposed) return;
    _focusIndex = index < 0 ? 0 : index;
  }

  void resetBudget({required int nowMs}) {
    if (_disposed) return;
    _lastNowMs = nowMs;
    _startedAtMs = nowMs;
    _budgetExhausted = false;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pending.clear();
    _byKey.clear();
    _warmupPending = 0;
  }

  // ----------------------------------------------------------------- 内部实现

  int _currentTimeMs() {
    final c = _clock;
    if (c == null) return _lastNowMs;
    try {
      return c();
    } catch (_) {
      return _lastNowMs;
    }
  }

  int get _effectiveFocus {
    var f = _focusIndex;
    if (f < 0) f = 0;
    if (f > _maxIndexSeen) f = _maxIndexSeen;
    return f;
  }

  int _basePriority(String tier) {
    switch (tier) {
      case kTierInteractive:
        return 900;
      case kTierVisible:
        return 700;
      default:
        return 300;
    }
  }

  int _priorityFor({
    required String tier,
    required int index,
    required int mtimeMs,
  }) {
    var p = _basePriority(tier);
    final distance = (_effectiveFocus - index).abs();
    if (distance < 10) {
      final bonus = 100 - 10 * distance;
      if (bonus > 0) p += bonus;
    }
    if (tier == kTierWarmup) {
      p += _freshnessBonus(mtimeMs, _currentTimeMs());
    }
    return p;
  }

  /// 分档而非线性：2019 年的老照片不会算出负 bonus 去压别的项。
  int _freshnessBonus(int mtimeMs, int nowMs) {
    var age = nowMs - mtimeMs;
    if (age < 0) age = 0; // 未来时间戳按"最新"处理，绝不产生负数。
    if (age <= kOneDayMs) return 30;
    if (age <= 7 * kOneDayMs) return 20;
    if (age <= 30 * kOneDayMs) return 10;
    return 0;
  }

  bool _cooldownElapsed(int nowMs) {
    if (!_hasBurstEnd) return true;
    if (nowMs < _lastBurstEndMs) {
      // 时钟回拨：把基准拉到当前，立即可用，不让预热被"未来"永久挡住。
      _lastBurstEndMs = nowMs;
      return true;
    }
    return nowMs - _lastBurstEndMs >= resumeCooldownMs;
  }

  int _budgetLeft(int usedMs) {
    if (_budgetExhausted) return 0;
    final left = budgetMs - usedMs;
    return left > 0 ? left : 0;
  }

  String _reasonFor({
    required int dispatched,
    required bool warmupAllowed,
    required bool hadCandidate,
  }) {
    if (dispatched > 0) return 'ok';
    if (_budgetExhausted) return 'budget-exhausted';
    if (_inBurst) return 'visible-burst';
    if (!warmupAllowed) return 'resume-cooldown';
    if (!hadCandidate) return 'empty';
    return 'sink-full';
  }

  /// 优先级降序 -> index 升序 -> key 字典序。三级键缺一，`List.sort` 的不稳定
  /// 就会让相邻两次 take 的顺序漂移。
  int _compare(_Entry a, _Entry b) {
    final byPriority = b.priority.compareTo(a.priority);
    if (byPriority != 0) return byPriority;
    final byIndex = a.index.compareTo(b.index);
    if (byIndex != 0) return byIndex;
    return a.key.compareTo(b.key);
  }

  void _enforceCap() {
    final cap = warmupTierCap < 0 ? 0 : warmupTierCap;
    while (_warmupPending > cap && _pending.isNotEmpty) {
      _Entry? worst;
      for (final e in _pending) {
        if (e.tier != kTierWarmup) continue;
        if (worst == null || _isWorse(e, worst)) worst = e;
      }
      if (worst == null) return;
      _pending.remove(worst);
      _byKey.remove(worst.key);
      _warmupPending--;
      _evicted++;
    }
  }

  /// 淘汰顺序：优先级低者先走；同优先级 index 大者先走；再同则 key 大者先走。
  bool _isWorse(_Entry a, _Entry b) {
    if (a.priority != b.priority) return a.priority < b.priority;
    if (a.index != b.index) return a.index > b.index;
    return a.key.compareTo(b.key) > 0;
  }
}

class _Entry {
  _Entry({
    required this.key,
    required this.item,
    required this.tier,
    required this.index,
    required this.priority,
  });

  final String key;
  MediaItem item;
  String tier;
  int index;
  int priority;

  /// 非 null 表示已交给 DecodeSink，此时不参与出队，只能 promote。
  Object? token;
}

/// path -> 缓存 key。规则按顺序执行，`..` 不解析（缓存 key 不需要且有歧义）。
String normalizeKey(String path) {
  if (path.trim().isEmpty) return kEmptyKey;

  var s = path.replaceAll('\\', '/');

  if (s.contains('//')) {
    final buf = StringBuffer();
    var lastSlash = false;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == '/') {
        if (lastSlash) continue;
        lastSlash = true;
      } else {
        lastSlash = false;
      }
      buf.write(ch);
    }
    s = buf.toString();
  }

  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }

  if (s.isEmpty) return kEmptyKey;
  // 大小写不折叠：大小写敏感文件系统上会误合并两张不同的图。
  return s;
}
