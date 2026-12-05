// file: lib/core/net/rate_limit.dart

/// 纯逻辑限速组件：单源令牌桶 + 多源公平准入闸门。
///
/// 约束：不 import Flutter、不碰 dart:io、不读系统时间（nowMs 全部外部注入）。
library;

/// 把速率归一化到有限正数（NaN / 无穷 / 非正 → 1.0）。
double _normalizeRate(double value) {
  if (!value.isFinite || value <= 0) {
    return 1.0;
  }
  return value;
}

/// 容量兜底：`capacity <= 0`（含 NaN / 无穷）时退回速率，速率也不可用则 1.0。
double _normalizeCapacity(double capacity, double refillPerSecond) {
  if (capacity.isFinite && capacity > 0) {
    return capacity;
  }
  if (refillPerSecond.isFinite && refillPerSecond > 0) {
    return refillPerSecond;
  }
  return 1.0;
}

/// 一个源的令牌桶。容量与速率都不可变（换配置就换实例）。
class TokenBucket {
  TokenBucket({
    required double capacity,
    required double refillPerSecond,
    int startMs = 0,
  })  : _capacity = _normalizeCapacity(capacity, refillPerSecond),
        _refillPerSecond = _normalizeRate(refillPerSecond),
        _lastRefillMs = startMs {
    _tokens = _capacity;
  }

  final double _capacity;
  final double _refillPerSecond;

  double _tokens = 0.0;
  int _lastRefillMs;
  int _clockSkewCount = 0;

  /// 兜底后的容量（构造期一次算完）。
  double get capacity => _capacity;

  /// 兜底后的速率（构造期一次算完）。
  double get refillPerSecond => _refillPerSecond;

  /// 当前令牌数。
  double get tokens => _tokens;

  /// 补充锚点。只在真的补过（dt > 0）或时钟回拨时才移动。
  int get lastRefillMs => _lastRefillMs;

  /// 时钟回拨被纠正的次数。
  int get clockSkewCount => _clockSkewCount;

  /// 按 nowMs 补充到此刻，**只在 dt > 0 时推进锚点**。
  void refillTo(int nowMs) {
    final int dt = nowMs - _lastRefillMs;
    if (dt > 0) {
      // 逐次累加而不是重算，避免"每次调用都覆盖"导致的额度漂移。
      final double grown = _tokens + (dt / 1000.0) * _refillPerSecond;
      _tokens = grown >= _capacity ? _capacity : grown;
      _lastRefillMs = nowMs;
    } else if (dt < 0) {
      // 时钟回拨：只搬锚点，令牌原样保留（不补负、不清零）。
      _lastRefillMs = nowMs;
      _clockSkewCount++;
    }
    // dt == 0：锚点不动。
  }

  /// 够就扣掉并返回 true；不够返回 false（一个令牌都不扣）。
  bool tryTake({int n = 1, required int nowMs}) {
    final int need = n <= 0 ? 1 : n;
    refillTo(nowMs);
    if (_tokens + 1e-9 < need) {
      return false;
    }
    _tokens -= need;
    if (_tokens < 0) {
      // 只可能落在 (-1e-9, 0) 的容差区，归零避免出现负令牌。
      _tokens = 0.0;
    }
    return true;
  }

  /// 还差多少毫秒才够 n 个令牌；0 表示现在就够。
  int retryAfterMs({int n = 1, required int nowMs}) {
    final int need = n <= 0 ? 1 : n;
    refillTo(nowMs);
    final double deficit = need - _tokens;
    if (deficit <= 1e-9) {
      return 0;
    }
    final double ms = (deficit / _refillPerSecond) * 1000.0;
    final int rounded = ms.ceil();
    return rounded < 0 ? 0 : rounded;
  }

  /// 清空到 0（用于"被源方 429 惩罚"这类外部事件）。
  void drain() {
    _tokens = 0.0;
  }
}

/// 准入结果。
enum Admit { granted, queued, rejected }

/// 排队中的一条请求。
class _Waiter {
  _Waiter(this.id, this.source, this.cost);

  final String id;
  final String source;
  final int cost;
}

/// 准入器：多源令牌桶 + 全局并发槽 + 按源轮转公平。
class SourceGate {
  SourceGate({
    required int maxConcurrent,
    required double limitPerSecond,
    double? burstCapacity,
    int startMs = 0,
  })  : _maxConcurrent = maxConcurrent <= 0 ? 1 : maxConcurrent,
        _limitPerSecond = _normalizeRate(limitPerSecond),
        _startMs = startMs {
    // burst 为空时取 limitPerSecond，但至少 1，否则 cost=1 的请求永远发不出去。
    if (burstCapacity == null) {
      final double rate = _normalizeRate(limitPerSecond);
      _burstCapacity = rate < 1.0 ? 1.0 : rate;
    } else {
      _burstCapacity = _normalizeCapacity(burstCapacity, limitPerSecond);
    }
  }

  final int _maxConcurrent;
  final double _limitPerSecond;
  final int _startMs;

  late final double _burstCapacity;

  final Map<String, TokenBucket> _buckets = <String, TokenBucket>{};
  final Map<String, List<_Waiter>> _queues = <String, List<_Waiter>>{};

  /// 按「首次入队顺序」排的 source 环。
  final List<String> _ring = <String>[];

  /// id → 所在 source，用于 O(1) 查重与取消。
  final Map<String, String> _queuedIndex = <String, String>{};
  final Set<String> _inFlightIds = <String>{};

  /// 上一次被服务的 source（不是下标：环会缩短，名字更稳）。
  String? _lastServed;

  int _inFlightCount = 0;
  int _grantedCount = 0;
  int _rejectedCount = 0;
  int _cancelledCount = 0;
  int _releasedCount = 0;
  int _impossibleCount = 0;
  int _requestCount = 0;

  int get maxConcurrent => _maxConcurrent;
  double get limitPerSecond => _limitPerSecond;

  /// 兜底后的突发容量。
  double get burstCapacity => _burstCapacity;

  /// 正在飞的请求数。
  int get inFlight => _inFlightCount;

  /// 正在排队的请求数。
  int get waiting => _queuedIndex.length;

  int get grantedCount => _grantedCount;
  int get rejectedCount => _rejectedCount;
  int get cancelledCount => _cancelledCount;
  int get releasedCount => _releasedCount;

  /// 因「源从头到尾都满足不了」而拒绝的数量（含在 rejectedCount 里）。
  int get impossibleCount => _impossibleCount;

  /// `request()` 被调用的总次数（含脏 id 与重复 id）。
  int get requestCount => _requestCount;

  /// 登记一个请求。id 必须全局唯一。
  Admit request(String id, String source, {int nowMs = 0, int cost = 1}) {
    _requestCount++;

    // 1) 脏 id
    if (id.trim().isEmpty) {
      _rejectedCount++;
      return Admit.rejected;
    }
    // 2) 重复 id（在飞或在队）
    if (_inFlightIds.contains(id) || _queuedIndex.containsKey(id)) {
      _rejectedCount++;
      return Admit.rejected;
    }
    // 3) 归一化 cost 后的不可满足请求
    final int need = cost <= 0 ? 1 : cost;
    if (need > _burstCapacity) {
      _rejectedCount++;
      _impossibleCount++;
      return Admit.rejected;
    }

    final TokenBucket bucket = _bucketFor(source, nowMs);
    bucket.refillTo(nowMs);
    if (_inFlightCount < _maxConcurrent && bucket.tokens + 1e-9 >= need) {
      bucket.tryTake(n: need, nowMs: nowMs);
      _inFlightIds.add(id);
      _inFlightCount++;
      _grantedCount++;
      return Admit.granted;
    }

    // 4) "有槽但没令牌" 与 "没槽" 都只是排队。
    final List<_Waiter> queue = _queues.putIfAbsent(source, () => <_Waiter>[]);
    queue.add(_Waiter(id, source, need));
    _queuedIndex[id] = source;
    if (!_ring.contains(source)) {
      _ring.add(source);
    }
    return Admit.queued;
  }

  /// 每次 tick 调一次：把当前能放行的都放行，返回本次放行的 id（按放行顺序）。
  List<String> takeReady({int nowMs = 0}) {
    final List<String> grantedIds = <String>[];
    bool progressed = true;

    // 循环到"没有任何进展"为止：只剩一个源时才能连续放行，而不是绕一圈。
    while (progressed) {
      progressed = false;
      if (_inFlightCount >= _maxConcurrent) {
        break;
      }
      final List<String> sources = _ring
          .where((String s) => (_queues[s]?.isNotEmpty ?? false))
          .toList(growable: false);
      if (sources.isEmpty) {
        break;
      }
      final String? cursor = _lastServed;
      final int nextIndex = cursor == null ? 0 : sources.indexOf(cursor) + 1;
      final int start = nextIndex < 0 ? 0 : nextIndex % sources.length;

      for (int step = 0; step < sources.length; step++) {
        if (_inFlightCount >= _maxConcurrent) {
          break;
        }
        final String source = sources[(start + step) % sources.length];
        final List<_Waiter>? queue = _queues[source];
        if (queue == null || queue.isEmpty) {
          continue;
        }
        final _Waiter head = queue.first;
        final TokenBucket bucket = _bucketFor(source, nowMs);
        bucket.refillTo(nowMs);
        if (bucket.tokens + 1e-9 < head.cost) {
          // 队首拿不到 → 整个源本轮跳过，队首不动（同源必须 FIFO）。
          continue;
        }
        bucket.tryTake(n: head.cost, nowMs: nowMs);
        queue.removeAt(0);
        _queuedIndex.remove(head.id);
        _inFlightIds.add(head.id);
        _inFlightCount++;
        _grantedCount++;
        grantedIds.add(head.id);
        _lastServed = source;
        progressed = true;
        if (queue.isEmpty) {
          _queues.remove(source);
          _ring.remove(source);
        }
      }
    }
    return grantedIds;
  }

  /// 归还并发槽。**幂等**：未知 id / 已归还 → 返回 false。
  bool release(String id) {
    if (!_inFlightIds.remove(id)) {
      return false;
    }
    _inFlightCount--;
    if (_inFlightCount < 0) {
      _inFlightCount = 0;
    }
    _releasedCount++;
    return true;
  }

  /// 取消一个**还在排队**的请求。已放行的走 release，不归这里管。
  bool cancel(String id) {
    final String? source = _queuedIndex.remove(id);
    if (source == null) {
      return false;
    }
    final List<_Waiter>? queue = _queues[source];
    if (queue == null) {
      return false;
    }
    final int before = queue.length;
    queue.removeWhere((_Waiter w) => w.id == id);
    if (queue.length == before) {
      return false;
    }
    _cancelledCount++;
    if (queue.isEmpty) {
      _queues.remove(source);
      _ring.remove(source);
    }
    return true;
  }

  /// 某个源现在排队中的 id（按入队顺序），不可变。
  List<String> queuedIdsOf(String source) {
    final List<_Waiter>? queue = _queues[source];
    if (queue == null) {
      return List<String>.unmodifiable(const <String>[]);
    }
    return List<String>.unmodifiable(queue.map((_Waiter w) => w.id));
  }

  TokenBucket _bucketFor(String source, int nowMs) {
    return _buckets.putIfAbsent(source, () {
      // 新源的第一锚点取 max(nowMs, startMs)，避免开局就触发回拨计数。
      final int origin = nowMs > _startMs ? nowMs : _startMs;
      return TokenBucket(
        capacity: _burstCapacity,
        refillPerSecond: _limitPerSecond,
        startMs: origin,
      );
    });
  }
}
