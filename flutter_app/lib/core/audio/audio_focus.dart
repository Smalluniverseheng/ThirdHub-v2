// file: lib/core/audio/audio_focus.dart
import 'dart:async';

/// 平台侧音频焦点事件，取值与 Android AudioFocus 语义一一对应，
/// 平台通道回调可以直接映射成这个枚举。
enum FocusEvent { gain, loss, lossTransient, lossTransientCanDuck, gainTransient }

/// duck 时允许保留的音量（绝对值，不是相对倍数）。
enum DuckLevel {
  none(1.0),
  duckTo20(0.2),
  duckTo40(0.4);

  const DuckLevel(this.volume);

  /// 该级别对应的绝对音量。
  final double volume;
}

/// 与平台交互的唯一出口。
///
/// 上层只依赖这个抽象，单测注入 Fake；运行时的实现类才去碰
/// audio_session / just_audio 之类的插件。
abstract class AudioBackend {
  Future<void> requestFocus();

  Future<void> abandonFocus();

  Future<void> setVolume(double volume);

  Future<void> pause();

  Future<void> play();
}

/// 一次焦点申请的意图描述。
class AudioFocusRequest {
  const AudioFocusRequest({this.permanent = true, this.duckable = false});

  /// true：要独占，旧持有者必须让位；false：只借用一小段时间。
  final bool permanent;

  /// true：被抢占时允许被降级成 duck（不暂停）；false：直接被暂停。
  final bool duckable;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AudioFocusRequest &&
          other.permanent == permanent &&
          other.duckable == duckable;

  @override
  int get hashCode => Object.hash(permanent, duckable);

  @override
  String toString() =>
      'AudioFocusRequest(permanent: $permanent, duckable: $duckable)';
}

/// 状态快照。
///
/// 四个字段就是这一层对外承诺的全部事实，`==`/`hashCode` 存在的唯一目的
/// 是让"没有变化"可以被判定，从而不重复发事件。
class FocusState {
  const FocusState({
    this.owner,
    this.event,
    this.ducking = false,
    this.volume = 1.0,
  });

  /// 当前唯一持有者；null 表示无人持有。
  final String? owner;

  /// 触发这次快照的事件；null 表示主动放弃等非平台事件引起的状态变化。
  final FocusEvent? event;

  /// 是否有人正被 duck（处于可闻但被压低的状态）。
  final bool ducking;

  /// 当前实际下发给 backend 的音量。
  final double volume;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FocusState &&
          other.owner == owner &&
          other.event == event &&
          other.ducking == ducking &&
          other.volume == volume;

  @override
  int get hashCode => Object.hash(owner, event, ducking, volume);

  @override
  String toString() =>
      'FocusState(owner: $owner, event: $event, ducking: $ducking, volume: $volume)';
}

/// 可注入的定时器工厂：测试里可以拿到句柄手动触发或断言已取消。
typedef TimerFactory = Timer Function(Duration duration, void Function() callback);

/// 持有者事件回调。
typedef FocusListener = void Function(FocusEvent event);

/// 焦点仲裁器：保证同一时刻只有一个"有权发声"的持有者。
class AudioFocusManager {
  AudioFocusManager({
    required AudioBackend backend,
    DateTime Function()? clock,
    TimerFactory? timerFactory,
    Duration recoveryGrace = const Duration(seconds: 5),
    DuckLevel defaultTransientDuck = DuckLevel.duckTo20,
    double baseVolume = 1.0,
  })  : _backend = backend,
        _clock = clock ?? DateTime.now,
        _timerFactory = timerFactory ?? _defaultTimerFactory,
        _recoveryGrace = recoveryGrace,
        _defaultTransientDuck = defaultTransientDuck,
        _baseVolume = baseVolume,
        _volume = baseVolume;

  static Timer _defaultTimerFactory(
    Duration duration,
    void Function() callback,
  ) =>
      Timer(duration, callback);

  final AudioBackend _backend;
  final DateTime Function() _clock;
  final TimerFactory _timerFactory;
  final Duration _recoveryGrace;
  final DuckLevel _defaultTransientDuck;
  final double _baseVolume;
  final StreamController<FocusState> _states =
      StreamController<FocusState>.broadcast();
  final Map<String, FocusListener> _listeners = <String, FocusListener>{};
  final Map<String, DuckLevel> _ducked = <String, DuckLevel>{};

  String? _owner;
  AudioFocusRequest _ownerRequest = const AudioFocusRequest();
  double _volume;
  bool _recoverable = false;
  DateTime? _interruptedAt;
  Timer? _recoveryTimer;
  FocusState _last = const FocusState();
  bool _disposed = false;

  /// 状态流：去重后的快照序列。
  Stream<FocusState> get states => _states.stream;

  String? get owner => _owner;

  bool get isDucking => _ducked.isNotEmpty;

  double get volume => _volume;

  /// 是否处于"被打断但可恢复"的窗口内。
  bool get canResumePlayback => _recoverable;

  DateTime? get interruptedAt => _interruptedAt;

  bool get isDisposed => _disposed;

  FocusState get snapshot => FocusState(
        owner: _owner,
        event: _last.event,
        ducking: _ducked.isNotEmpty,
        volume: _volume,
      );

  /// 申请焦点。返回 true 表示自己是当前唯一持有者。
  Future<bool> requestFocus(
    String ownerId, {
    AudioFocusRequest request = const AudioFocusRequest(),
    FocusListener? onEvent,
  }) async {
    if (_disposed || ownerId.isEmpty) {
      return false;
    }
    if (onEvent != null) {
      _listeners[ownerId] = onEvent;
    }

    final String? current = _owner;
    if (current == ownerId) {
      // 重复申请：只更新意图，不再产生一次新的"状态变化"。
      _ownerRequest = request;
      _ducked.remove(ownerId);
      _recoverable = false;
      _interruptedAt = null;
      _cancelRecoveryTimer();
      await _syncVolume();
      if (_disposed) {
        return false;
      }
      _emit(FocusEvent.gain);
      return true;
    }

    if (current != null) {
      await _evict(current, incoming: request);
      if (_disposed) {
        return false;
      }
    }

    _owner = ownerId;
    _ownerRequest = request;
    _ducked.remove(ownerId);
    _recoverable = false;
    _interruptedAt = null;
    _cancelRecoveryTimer();

    await _callBackend(_backend.requestFocus);
    if (_disposed) {
      return false;
    }
    await _syncVolume();
    if (_disposed) {
      return false;
    }
    _emit(FocusEvent.gain);
    _notify(ownerId, FocusEvent.gain);
    return true;
  }

  /// 主动放弃焦点。非持有者调用是 no-op。
  Future<void> abandonFocus(String ownerId) async {
    if (_disposed) return;

    final String? current = _owner;
    if (current == ownerId) {
      _owner = null;
      _ownerRequest = const AudioFocusRequest();
      _ducked.remove(ownerId);
      _recoverable = false;
      _interruptedAt = null;
      _cancelRecoveryTimer();
      // 我走了，被我压着的下属要解除 duck，但绝不替它 play。
      final List<String> duckedOwners = _ducked.keys.toList(growable: false);
      _ducked.clear();
      for (final String id in duckedOwners) {
        _notify(id, FocusEvent.gainTransient);
      }
      await _syncVolume();
      if (_disposed) return;
      await _callBackend(_backend.abandonFocus);
      if (_disposed) return;
      _listeners.remove(ownerId);
      _emit(null);
      return;
    }

    if (_ducked.remove(ownerId) != null) {
      await _syncVolume();
      if (_disposed) return;
      _listeners.remove(ownerId);
      _emit(null);
    }
  }

  /// 平台事件入口（来电 / 拔耳机 / 语音助手等）。
  Future<void> handleEvent(
    FocusEvent event, {
    DuckLevel duckLevel = DuckLevel.duckTo20,
  }) async {
    if (_disposed) return;

    final String? current = _owner;

    if (event == FocusEvent.gain) {
      if (current == null) return;
      _recoverable = false;
      _interruptedAt = null;
      _cancelRecoveryTimer();
      _ducked.remove(current);
      await _syncVolume();
      if (_disposed) return;
      _emit(FocusEvent.gain);
      _notify(current, FocusEvent.gain);
      return;
    }

    if (event == FocusEvent.loss) {
      if (current == null) return;
      _owner = null;
      _ownerRequest = const AudioFocusRequest();
      _ducked.remove(current);
      _recoverable = false;
      _interruptedAt = null;
      _cancelRecoveryTimer();
      _notify(current, FocusEvent.loss);
      await _callBackend(_backend.pause);
      if (_disposed) return;
      await _callBackend(_backend.abandonFocus);
      if (_disposed) return;
      await _syncVolume();
      if (_disposed) return;
      _emit(FocusEvent.loss);
      return;
    }

    if (event == FocusEvent.lossTransient) {
      if (current == null) return;
      _markRecoverable(current, FocusEvent.lossTransient);
      await _callBackend(_backend.pause);
      if (_disposed) return;
      _emit(FocusEvent.lossTransient);
      return;
    }

    if (event == FocusEvent.lossTransientCanDuck) {
      _markRecoverable(current, FocusEvent.lossTransientCanDuck);
      if (current != null) {
        _ducked[current] = duckLevel;
      }
      await _syncVolume();
      if (_disposed) return;
      _emit(FocusEvent.lossTransientCanDuck);
      return;
    }

    // gainTransient：撤销 duck、恢复原音量，但不自动 play。
    // 「是否续播」不归这一层管，交给 PlaybackResumer 用快照决定。
    _recoverable = false;
    _interruptedAt = null;
    _cancelRecoveryTimer();
    final List<String> duckedOwners = _ducked.keys.toList(growable: false);
    _ducked.clear();
    for (final String id in duckedOwners) {
      _notify(id, FocusEvent.gainTransient);
    }
    await _syncVolume();
    if (_disposed) return;
    _emit(FocusEvent.gainTransient);
  }

  /// 释放资源；之后所有操作静默 no-op。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelRecoveryTimer();
    _listeners.clear();
    _ducked.clear();
    _owner = null;
    _recoverable = false;
    _interruptedAt = null;
    _last = const FocusState();
    await _states.close();
  }

  Future<void> _evict(
    String currentOwner, {
    required AudioFocusRequest incoming,
  }) async {
    // 只有旧持有者本来就允许被 duck，且新请求是永久独占时，才降级而不是掐断。
    final bool canDuck = _ownerRequest.duckable && incoming.permanent;
    _owner = null;

    if (canDuck) {
      _ducked[currentOwner] = _defaultTransientDuck;
      await _syncVolume();
      if (_disposed) return;
      _emit(FocusEvent.lossTransientCanDuck);
      _notify(currentOwner, FocusEvent.lossTransientCanDuck);
      return;
    }

    _ducked.remove(currentOwner);
    _notify(currentOwner, FocusEvent.loss);
    await _callBackend(_backend.pause);
    if (_disposed) return;
    await _callBackend(_backend.abandonFocus);
    if (_disposed) return;
    _emit(FocusEvent.loss);
  }

  void _markRecoverable(String? ownerId, FocusEvent event) {
    _recoverable = true;
    _interruptedAt = _clock();
    _startRecoveryTimer();
    if (ownerId != null) {
      _notify(ownerId, event);
    }
  }

  void _startRecoveryTimer() {
    _cancelRecoveryTimer();
    _recoveryTimer = _timerFactory(_recoveryGrace, () {
      _recoveryTimer = null;
      // dispose 已经 cancel 过；这里再防一次"取消失败/已入队"的回调。
      if (_disposed || !_recoverable) return;
      _recoverable = false;
      _interruptedAt = null;
      _emit(null);
    });
  }

  void _cancelRecoveryTimer() {
    final Timer? timer = _recoveryTimer;
    _recoveryTimer = null;
    timer?.cancel();
  }

  double get _targetVolume {
    double lowest = _baseVolume;
    for (final DuckLevel level in _ducked.values) {
      if (level.volume < lowest) {
        lowest = level.volume;
      }
    }
    return lowest;
  }

  Future<void> _syncVolume() async {
    final double target = _targetVolume;
    if ((_volume - target).abs() < 0.0001) {
      return;
    }
    _volume = target;
    final double value = target;
    await _callBackend(() => _backend.setVolume(value));
  }

  /// backend 抛异常只影响这一次调用，不能把本地状态机带崩。
  Future<void> _callBackend(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {}
  }

  void _notify(String ownerId, FocusEvent event) {
    final FocusListener? listener = _listeners[ownerId];
    if (listener == null) return;
    try {
      listener(event);
    } catch (_) {}
  }

  void _emit(FocusEvent? event) {
    if (_disposed) return;
    final FocusState next = FocusState(
      owner: _owner,
      event: event,
      ducking: _ducked.isNotEmpty,
      volume: _volume,
    );
    if (next == _last) {
      return;
    }
    _last = next;
    if (!_states.isClosed) {
      _states.add(next);
    }
  }
}
