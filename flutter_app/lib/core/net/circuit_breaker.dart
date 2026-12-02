// file: lib/core/net/circuit_breaker.dart
//
// 三态熔断器。时间由 clock 注入，测试里用可变变量推进，不真实等待。
// 只有 Future 来自 dart:core，无需额外 import。

/// 熔断器状态。
enum CircuitState {
  /// 正常放行，统计连续失败。
  closed,

  /// 全量快速失败，等待 cooldown 到期。
  open,

  /// 放行 1 个探针验证下游是否恢复，其余请求仍快速失败。
  halfOpen,
}

/// 熔断打开（或半开探针占位）时抛出。调用方据此走“快速失败/用缓存”分支。
class CircuitOpenException implements Exception {
  CircuitOpenException({
    required this.state,
    this.openedAt,
    this.retryAfter = Duration.zero,
    this.reason,
  });

  /// 抛出瞬间的熔断器状态。
  final CircuitState state;

  /// 最近一次跳闸时刻，供 UI 显示“已熔断 X 秒”。
  final DateTime? openedAt;

  /// 距离下次允许试探还剩多久（[CircuitState.halfOpen] 且探针在飞时为 0）。
  final Duration retryAfter;

  /// 便于日志定位：是 open 拒绝，还是半开并发拒绝。
  final String? reason;

  @override
  String toString() =>
      'CircuitOpenException(state: $state, retryAfter: ${retryAfter.inMilliseconds}ms'
      '${reason == null ? '' : ', reason: $reason'})';
}

class CircuitBreaker {
  CircuitBreaker({
    this.failureThreshold = 5,
    this.cooldown = const Duration(seconds: 30),
    DateTime Function()? clock,
  })  : assert(failureThreshold > 0, 'failureThreshold 必须 > 0'),
        _clock = clock ?? DateTime.now;

  /// 连续失败多少次后跳闸。
  final int failureThreshold;

  /// open 状态至少停留多久才允许进入 halfOpen。
  final Duration cooldown;

  final DateTime Function() _clock;

  CircuitState _state = CircuitState.closed;
  int _consecutiveFailures = 0;
  int _totalFailures = 0;
  int _totalSuccesses = 0;
  DateTime? _openedAt;
  bool _probeInFlight = false;

  // ---------------------------------------------------------------- 统计

  /// 当前状态（读取时顺带做 cooldown 到期的惰性推进）。
  CircuitState get state {
    _refresh();
    return _state;
  }

  bool get isOpen => state == CircuitState.open;

  bool get isHalfOpen => state == CircuitState.halfOpen;

  /// 累计失败次数（含半开探针失败）。
  int get failures => _totalFailures;

  /// 累计成功次数。
  int get successes => _totalSuccesses;

  /// 连续失败次数，回到 closed 时归零。
  int get consecutiveFailures => _consecutiveFailures;

  /// 最近一次跳闸时刻。
  DateTime? get lastOpenedAt => _openedAt;

  /// open 状态下剩余冷却时长。
  Duration get remainingCooldown {
    if (_state != CircuitState.open || _openedAt == null) {
      return Duration.zero;
    }
    final Duration left = cooldown - _clock().difference(_openedAt!);
    return left.isNegative ? Duration.zero : left;
  }

  // ---------------------------------------------------------------- 执行

  /// 受熔断保护地执行 [action]。
  ///
  /// 被拒绝时返回 error Future（而不是同步 throw），调用方 `await` 与
  /// `catchError` 都能接住；[ensureAvailable] 提供同步版的“能不能过闸”探测。
  Future<T> run<T>(Future<T> Function() action) {
    _refresh();
    final _Ticket? ticket = _tryAcquire();
    if (ticket == null) {
      return Future<T>.error(_rejection(), StackTrace.current);
    }
    // 显式收窄成非空局部量，避免依赖类型提升在闭包内的可见性。
    final _Ticket granted = ticket;

    // Future.sync 会同步执行 action 并把同步 throw 转成 error Future；
    // 用 Future(...) 则会把 action 推后到事件循环，导致闸门占用与调用不同步。
    return Future<T>.sync(action).then<T>(
      (T value) {
        _release(granted, success: true);
        return value;
      },
      onError: (Object error, StackTrace stackTrace) {
        _release(granted, success: false);
        return Future<T>.error(error, stackTrace);
      },
    );
  }

  /// 仅检查闸门，不占用探针名额；open 时同步抛出。
  void ensureAvailable() {
    _refresh();
    if (_state == CircuitState.open) {
      throw _rejection();
    }
  }

  /// 手动复位（用户点“重试”或配置变更时）。
  void reset() {
    _state = CircuitState.closed;
    _consecutiveFailures = 0;
    _totalFailures = 0;
    _totalSuccesses = 0;
    _openedAt = null;
    _probeInFlight = false;
  }

  // ---------------------------------------------------------------- 内部

  void _refresh() {
    if (_state != CircuitState.open) {
      return;
    }
    final DateTime? openedAt = _openedAt;
    if (openedAt == null) {
      _enterHalfOpen();
      return;
    }
    if (_clock().difference(openedAt) >= cooldown) {
      _enterHalfOpen();
    }
  }

  void _enterHalfOpen() {
    _state = CircuitState.halfOpen;
    _probeInFlight = false;
  }

  /// 返回 null 表示本次请求被拒绝。
  _Ticket? _tryAcquire() {
    if (_state == CircuitState.closed) {
      return const _Ticket(isProbe: false);
    }
    if (_state == CircuitState.halfOpen) {
      // 半开只放一个探针：其余并发请求立刻失败，不排队、不共享探针结果。
      if (_probeInFlight) {
        return null;
      }
      _probeInFlight = true;
      return const _Ticket(isProbe: true);
    }
    return null;
  }

  CircuitOpenException _rejection() {
    final bool halfOpenBusy = _state == CircuitState.halfOpen;
    return CircuitOpenException(
      state: _state,
      openedAt: _openedAt,
      retryAfter: halfOpenBusy ? Duration.zero : remainingCooldown,
      reason: halfOpenBusy ? 'halfOpen 探针已在执行' : 'circuit is open',
    );
  }

  void _release(_Ticket ticket, {required bool success}) {
    if (success) {
      _totalSuccesses++;
      if (ticket.isProbe) {
        _probeInFlight = false;
        _state = CircuitState.closed;
        _consecutiveFailures = 0;
        _openedAt = null;
      } else if (_state == CircuitState.closed) {
        _consecutiveFailures = 0;
      }
      return;
    }

    _totalFailures++;
    if (ticket.isProbe) {
      _probeInFlight = false;
      _trip();
      return;
    }
    // 已经跳闸期间返回的失败不再累加，避免“开闸后计数继续涨”的假象。
    if (_state == CircuitState.open) {
      return;
    }
    _consecutiveFailures++;
    if (_consecutiveFailures >= failureThreshold) {
      _trip();
    }
  }

  void _trip() {
    _state = CircuitState.open;
    _openedAt = _clock();
    _probeInFlight = false;
  }
}

class _Ticket {
  const _Ticket({required this.isProbe});

  final bool isProbe;
}
