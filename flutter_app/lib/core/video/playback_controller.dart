// file: lib/core/video/playback_controller.dart
import 'dart:async';

import 'playback_state.dart';

/// 后端只上报事实，不携带任何 controller 状态。
abstract class PlaybackEvent {
  const PlaybackEvent();
}

class PlaybackPlayed extends PlaybackEvent {
  const PlaybackPlayed();
}

class PlaybackPaused extends PlaybackEvent {
  const PlaybackPaused();
}

class PlaybackBuffering extends PlaybackEvent {
  const PlaybackBuffering();
}

class PlaybackCompleted extends PlaybackEvent {
  const PlaybackCompleted();
}

class PlaybackFailed extends PlaybackEvent {
  const PlaybackFailed(this.error, this.stackTrace);

  final Object error;
  final StackTrace? stackTrace;
}

class PlaybackPositionChanged extends PlaybackEvent {
  const PlaybackPositionChanged(this.position, {this.duration, this.buffered});

  final Duration position;
  final Duration? duration;
  final Duration? buffered;
}

/// 播放器抽象：不依赖任何具体插件类型。
abstract class PlaybackBackend {
  Future<void> open(Uri uri);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> dispose();
  Stream<PlaybackEvent> get events;
}

/// 只提供 now()：后台超时用时间差判断，测试里可直接推进假时钟。
abstract class PlaybackClock {
  DateTime now();
}

class SystemPlaybackClock implements PlaybackClock {
  const SystemPlaybackClock();

  @override
  DateTime now() => DateTime.now();
}

typedef PlaybackBackendFactory = PlaybackBackend Function();

enum CommandStatus { ok, cancelled, rejected, noOp, failed }

/// 永不携带异常；错误通过 status 与事件流传达。
class CommandResult {
  const CommandResult(this.status, this.generation);

  final CommandStatus status;
  final int generation;

  bool get isOk => status == CommandStatus.ok;
  bool get isCancelled => status == CommandStatus.cancelled;
  bool get isRejected => status == CommandStatus.rejected;
  bool get isNoOp => status == CommandStatus.noOp;
  bool get isFailed => status == CommandStatus.failed;
}

class _OpenTicket {
  _OpenTicket(this.uri, this.generation);

  final Uri uri;
  final int generation;
  bool cancelled = false;
  bool disposed = false;
  bool ready = false;
  PlaybackBackend? backend;
  StreamSubscription<PlaybackEvent>? subscription;
}

class PlaybackController {
  PlaybackController({
    required PlaybackBackendFactory backendFactory,
    PlaybackClock? clock,
    this.backgroundReopenThreshold = const Duration(seconds: 30),
  })  : _backendFactory = backendFactory,
        _clock = clock ?? const SystemPlaybackClock();

  final PlaybackBackendFactory _backendFactory;
  final PlaybackClock _clock;
  final Duration backgroundReopenThreshold;

  final StreamController<PlaybackState> _stateController =
      StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackEvent> _eventController =
      StreamController<PlaybackEvent>.broadcast();

  Stream<PlaybackState> get state => _stateController.stream;
  Stream<PlaybackEvent> get events => _eventController.stream;
  PlaybackState get value => _state;

  static const int _maxGeneration = 0x1fffffffffffff; // 2^53-1，JS 安全整数上限

  PlaybackState _state = const PlaybackState();
  Future<void> _tail = Future<void>.value();
  final List<_OpenTicket> _tickets = <_OpenTicket>[];
  _OpenTicket? _active;
  _OpenTicket? _lastOpen;
  int _generation = 0;
  Uri? _lastUri;

  bool _disposing = false;
  bool _disposed = false;
  Future<void>? _disposeFuture;

  bool _inBackground = false;
  DateTime? _backgroundAt;
  bool _resumeIntent = false;

  /// 吞掉内部 fire-and-forget Future 的所有异常，防止 unhandled async error。
  Future<void> _swallow(Future<void> future) async {
    try {
      await future;
    } catch (_) {
      // 已知错误都在各自分支转成 failed / CommandResult。
    }
  }

  /// 所有命令共用一条链；Promise 结果通过 completer 还给调用方。
  Future<CommandResult> _enqueue(Future<CommandResult> Function() body) {
    if (_disposing || _disposed) {
      return Future<CommandResult>.value(
        CommandResult(CommandStatus.rejected, _generation),
      );
    }
    final completer = Completer<CommandResult>();
    final previous = _tail;
    _tail = _swallow(previous).then((_) async {
      if (_disposing || _disposed) {
        if (!completer.isCompleted) {
          completer.complete(CommandResult(CommandStatus.rejected, _generation));
        }
        return;
      }
      try {
        final result = await body();
        if (!completer.isCompleted) completer.complete(result);
      } catch (error, stack) {
        _fail(error, stack, null);
        if (!completer.isCompleted) {
          completer.complete(CommandResult(CommandStatus.failed, _generation));
        }
      }
    });
    unawaited(_tail);
    return completer.future;
  }

  void _abortTicket(_OpenTicket ticket) {
    if (ticket.cancelled) return;
    ticket.cancelled = true;
    final subscription = ticket.subscription;
    if (subscription != null) {
      ticket.subscription = null;
      unawaited(_swallow(subscription.cancel()));
    }
    final backend = ticket.backend;
    if (backend != null && !ticket.disposed) {
      ticket.disposed = true;
      unawaited(_swallow(backend.dispose()));
    }
  }

  Future<void> _closeTicket(_OpenTicket ticket) async {
    final subscription = ticket.subscription;
    if (subscription != null) {
      ticket.subscription = null;
      await _swallow(subscription.cancel());
    }
    final backend = ticket.backend;
    if (backend != null && !ticket.disposed) {
      ticket.disposed = true;
      await _swallow(backend.dispose());
    }
    if (identical(_active, ticket)) _active = null;
  }

  void _publish(PlaybackState next) {
    if (next == _state) return;
    _state = next;
    if (!_stateController.isClosed) _stateController.add(next);
  }

  void _emitEvent(PlaybackEvent event) {
    if (!_eventController.isClosed) _eventController.add(event);
  }

  void _fail(Object error, StackTrace stack, _OpenTicket? ticket) {
    if (_disposing || _disposed) return;
    if (ticket != null &&
        (ticket.cancelled ||
            ticket.disposed ||
            ticket.generation != _generation)) {
      return;
    }
    _publish(_state.copyWith(phase: PlaybackPhase.failed, error: error));
    _emitEvent(PlaybackFailed(error, stack));
  }

  void _handleEvent(_OpenTicket ticket, PlaybackEvent event) {
    if (_disposing || _disposed) return;
    if (ticket.cancelled ||
        ticket.disposed ||
        ticket.generation != _generation) {
      return;
    }
    if (!identical(_active, ticket)) return;
    if (event is PlaybackFailed) {
      _fail(event.error, event.stackTrace ?? StackTrace.current, ticket);
      return;
    }
    if (event is PlaybackPlayed) {
      _publish(_state.copyWith(
        phase: PlaybackPhase.playing,
        clearError: true,
      ));
    } else if (event is PlaybackPaused) {
      _publish(_state.copyWith(phase: PlaybackPhase.paused));
    } else if (event is PlaybackBuffering) {
      _publish(_state.copyWith(phase: PlaybackPhase.buffering));
    } else if (event is PlaybackCompleted) {
      _publish(_state.copyWith(phase: PlaybackPhase.completed));
    } else if (event is PlaybackPositionChanged) {
      _publish(_state.copyWith(
        position: event.position,
        duration: event.duration,
        buffered: event.buffered,
      ));
    }
    _emitEvent(event);
  }

  Future<CommandResult> _runOpen(_OpenTicket ticket) async {
    if (_disposing || ticket.cancelled) {
      return CommandResult(CommandStatus.cancelled, ticket.generation);
    }
    final previousActive = _active;
    if (previousActive != null && !identical(previousActive, ticket)) {
      await _closeTicket(previousActive);
    }
    _publish(PlaybackState(
      phase: PlaybackPhase.preparing,
      generation: ticket.generation,
    ));

    PlaybackBackend backend;
    try {
      backend = _backendFactory();
    } catch (error, stack) {
      _fail(error, stack, ticket);
      return CommandResult(CommandStatus.failed, ticket.generation);
    }
    ticket.backend = backend;
    ticket.subscription = backend.events.listen(
      (event) => _handleEvent(ticket, event),
      onError: (Object error, StackTrace stack) => _fail(error, stack, ticket),
    );

    try {
      await backend.open(ticket.uri);
    } catch (error, stack) {
      _fail(error, stack, ticket);
      await _closeTicket(ticket);
      return CommandResult(CommandStatus.failed, ticket.generation);
    }
    if (ticket.cancelled || _disposing) {
      await _closeTicket(ticket);
      return CommandResult(CommandStatus.cancelled, ticket.generation);
    }
    ticket.ready = true;
    _active = ticket;
    _publish(_state.copyWith(
      phase: PlaybackPhase.ready,
      generation: ticket.generation,
      clearError: true,
      position: Duration.zero,
      duration: Duration.zero,
      buffered: Duration.zero,
    ));
    return CommandResult(CommandStatus.ok, ticket.generation);
  }

  Future<CommandResult> _runPlay() async {
    final phase = _state.phase;
    if (phase == PlaybackPhase.playing || phase == PlaybackPhase.buffering) {
      return CommandResult(CommandStatus.noOp, _generation);
    }
    final ticket = _active;
    if (ticket == null || !ticket.ready || ticket.cancelled || ticket.disposed) {
      return CommandResult(CommandStatus.rejected, _generation);
    }
    try {
      await ticket.backend!.play();
    } catch (error, stack) {
      _fail(error, stack, ticket);
      return CommandResult(CommandStatus.failed, ticket.generation);
    }
    if (ticket.cancelled || ticket.disposed || ticket.generation != _generation) {
      return CommandResult(CommandStatus.cancelled, ticket.generation);
    }
    final current = _state.phase;
    if (current == PlaybackPhase.ready || current == PlaybackPhase.paused) {
      _publish(_state.copyWith(phase: PlaybackPhase.playing));
    }
    return CommandResult(CommandStatus.ok, ticket.generation);
  }

  Future<CommandResult> _runPause() async {
    final phase = _state.phase;
    if (phase == PlaybackPhase.idle ||
        phase == PlaybackPhase.paused ||
        phase == PlaybackPhase.completed ||
        phase == PlaybackPhase.failed ||
        phase == PlaybackPhase.disposing) {
      return CommandResult(CommandStatus.noOp, _generation);
    }
    final ticket = _active;
    if (ticket == null || !ticket.ready || ticket.cancelled || ticket.disposed) {
      return CommandResult(CommandStatus.noOp, _generation);
    }
    try {
      await ticket.backend!.pause();
    } catch (error, stack) {
      _fail(error, stack, ticket);
      return CommandResult(CommandStatus.failed, ticket.generation);
    }
    if (ticket.cancelled || ticket.disposed || ticket.generation != _generation) {
      return CommandResult(CommandStatus.cancelled, ticket.generation);
    }
    final current = _state.phase;
    if (current == PlaybackPhase.playing ||
        current == PlaybackPhase.buffering ||
        current == PlaybackPhase.ready) {
      _publish(_state.copyWith(phase: PlaybackPhase.paused));
    }
    return CommandResult(CommandStatus.ok, ticket.generation);
  }

  Future<CommandResult> _runSeek(Duration position) async {
    final ticket = _active;
    if (ticket == null || !ticket.ready || ticket.cancelled || ticket.disposed) {
      return CommandResult(CommandStatus.rejected, _generation);
    }
    _publish(_state.copyWith(position: position));
    try {
      await ticket.backend!.seek(position);
    } catch (error, stack) {
      _fail(error, stack, ticket);
      return CommandResult(CommandStatus.failed, ticket.generation);
    }
    if (ticket.cancelled || ticket.disposed || ticket.generation != _generation) {
      return CommandResult(CommandStatus.cancelled, ticket.generation);
    }
    _publish(_state.copyWith(position: position));
    return CommandResult(CommandStatus.ok, ticket.generation);
  }

  /// 换源：旧 ticket 立即作废并释放实例，新实例必须等旧步骤出链后才创建。
  Future<CommandResult> open(Uri uri) {
    if (_disposing || _disposed || _generation >= _maxGeneration) {
      return Future<CommandResult>.value(
        CommandResult(CommandStatus.rejected, _generation),
      );
    }
    final previous = _lastOpen;
    if (previous != null && !previous.cancelled && !previous.disposed) {
      _abortTicket(previous);
    }
    final ticket = _OpenTicket(uri, ++_generation);
    _lastOpen = ticket;
    _tickets.add(ticket);
    _lastUri = uri;
    return _enqueue(() => _runOpen(ticket));
  }

  Future<CommandResult> play() => _enqueue(_runPlay);

  Future<CommandResult> pause() => _enqueue(_runPause);

  Future<CommandResult> seek(Duration position) =>
      _enqueue(() => _runSeek(position));

  void onAppPaused() {
    if (_disposing || _disposed || _inBackground) return;
    _inBackground = true;
    _backgroundAt = _clock.now();
    final phase = _state.phase;
    _resumeIntent = phase == PlaybackPhase.playing ||
        phase == PlaybackPhase.buffering;
    if (_resumeIntent && _active != null) {
      unawaited(pause());
    }
  }

  void onAppResumed() {
    if (_disposing || _disposed || !_inBackground) return;
    _inBackground = false;
    final started = _backgroundAt;
    _backgroundAt = null;
    final elapsed = started == null
        ? Duration.zero
        : _clock.now().difference(started);
    final shouldResume = _resumeIntent;
    _resumeIntent = false;

    if (elapsed >= backgroundReopenThreshold) {
      final uri = _lastUri;
      if (uri != null) {
        unawaited(open(uri).then((result) {
          if (result.isOk && shouldResume) unawaited(play());
        }));
      }
      return;
    }
    if (!shouldResume) return;
    final phase = _state.phase;
    if (phase == PlaybackPhase.completed || phase == PlaybackPhase.failed) {
      return;
    }
    unawaited(play());
  }

  /// 先置 disposing 拒绝新命令，再等链排空、退订、dispose backend、关流。
  Future<void> dispose() {
    final existing = _disposeFuture;
    if (existing != null) return existing;

    _disposing = true;
    _publish(_state.copyWith(phase: PlaybackPhase.disposing));
    for (final ticket in _tickets) {
      _abortTicket(ticket);
    }

    final completer = Completer<void>();
    _disposeFuture = completer.future;
    final previous = _tail;
    _tail = _swallow(previous).then((_) async {
      final pending = List<_OpenTicket>.from(_tickets);
      for (final ticket in pending) {
        await _closeTicket(ticket);
      }
      _tickets.clear();
      _active = null;
      _lastOpen = null;
      if (!_stateController.isClosed) await _stateController.close();
      if (!_eventController.isClosed) await _eventController.close();
      _disposed = true;
      if (!completer.isCompleted) completer.complete();
    });
    unawaited(_tail);
    return completer.future;
  }
}
