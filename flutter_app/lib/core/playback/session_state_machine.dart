// file: lib/core/playback/session_state_machine.dart
import 'session_snapshot.dart';

enum SessionState {
  idle,
  preparing,
  playing,
  paused,
  interrupted,
  buffering,
  ended,
  error,
}

enum SessionEvent {
  play,
  pause,
  toggle,
  prepared,
  firstFrame,
  appBackground,
  appForeground,
  focusLossDuck,
  focusLossExclusive,
  focusGain,
  stallStart,
  stallEnd,
  positionEnded,
  errorRetryable,
  errorFatal,
  kill,
}

class SessionConfig {
  const SessionConfig({
    this.resumeWindowMs = 60000,
    this.autoResumeOnForeground = true,
    this.duckVolumeFactor = 0.25,
    this.maxRetries = 3,
    this.retryBaseMs = 500,
    this.historyCapacity = 32,
  });

  final int resumeWindowMs;
  final bool autoResumeOnForeground;
  final double duckVolumeFactor;
  final int maxRetries;
  final int retryBaseMs;
  final int historyCapacity;
}

class SessionTransition {
  const SessionTransition({
    required this.from,
    required this.to,
    required this.event,
    required this.applied,
    required this.atMs,
    this.note,
  });

  final SessionState from;
  final SessionState to;
  final SessionEvent event;
  final bool applied;
  final String? note;
  final int atMs;
}

class PlaybackSession {
  PlaybackSession({
    required this.kind,
    required this.config,
    required int nowMs,
    this.mediaId = '',
  }) : _nowMs = nowMs;

  final MediaKind kind;
  final SessionConfig config;
  final String mediaId;

  static const Map<(SessionState, SessionEvent), SessionState> _table =
      <(SessionState, SessionEvent), SessionState>{
        (SessionState.idle, SessionEvent.play): SessionState.preparing,
        (SessionState.preparing, SessionEvent.prepared): SessionState.paused,
        (SessionState.preparing, SessionEvent.firstFrame): SessionState.playing,
        (SessionState.preparing, SessionEvent.play): SessionState.playing,
        (SessionState.paused, SessionEvent.play): SessionState.playing,
        (SessionState.playing, SessionEvent.pause): SessionState.paused,
        (SessionState.playing, SessionEvent.appBackground): SessionState.playing,
        (SessionState.paused, SessionEvent.appBackground): SessionState.paused,
        (SessionState.playing, SessionEvent.appForeground): SessionState.playing,
        (SessionState.buffering, SessionEvent.appForeground): SessionState.buffering,
        (SessionState.paused, SessionEvent.appForeground): SessionState.playing,
        (SessionState.playing, SessionEvent.focusLossExclusive): SessionState.interrupted,
        (SessionState.buffering, SessionEvent.focusLossExclusive): SessionState.interrupted,
        (SessionState.playing, SessionEvent.focusGain): SessionState.playing,
        (SessionState.buffering, SessionEvent.focusGain): SessionState.buffering,
        (SessionState.paused, SessionEvent.focusGain): SessionState.paused,
        (SessionState.interrupted, SessionEvent.focusGain): SessionState.playing,
        (SessionState.playing, SessionEvent.stallStart): SessionState.buffering,
        (SessionState.buffering, SessionEvent.stallEnd): SessionState.playing,
        (SessionState.playing, SessionEvent.positionEnded): SessionState.ended,
        (SessionState.ended, SessionEvent.play): SessionState.preparing,
        (SessionState.error, SessionEvent.play): SessionState.preparing,
      };

  SessionState _state = SessionState.idle;
  bool _inBackground = false;
  int _positionMs = 0;
  int _durationMs = 0;
  double _baseVolume = 1.0;
  bool _ducked = false;
  int _retryCount = 0;
  String? _interruptedBy;
  int _interruptedAtMs = 0;
  bool _resumeIntent = false;
  bool _fatal = false;
  int _nowMs;
  final List<SessionTransition> _history = <SessionTransition>[];
  String? _lastReject;

  SessionState get state => _state;
  bool get isInBackground => _inBackground;
  int get positionMs => _positionMs;
  int get durationMs => _durationMs;
  double get volume => _ducked ? _clampVolume(_baseVolume * config.duckVolumeFactor) : _baseVolume;
  int get retryCount => _retryCount;
  String? get interruptedBy => _interruptedBy;
  List<SessionTransition> get history => List<SessionTransition>.unmodifiable(_history);
  String? get lastReject => _lastReject;

  /// [source] 仅用于区分打断来源：'call' / 其它，未传时为 'focus'。
  SessionTransition handle(
    SessionEvent event, {
    int? nowMs,
    int? positionMs,
    int? durationMs,
    String? source,
  }) {
    final int at = nowMs ?? _nowMs;
    _nowMs = at;
    if (durationMs != null) {
      final int d = durationMs < 0 ? 0 : durationMs;
      _durationMs = d;
      if (d > 0 && _positionMs > d) _positionMs = d;
    }
    if (positionMs != null) _positionMs = _clampPosition(positionMs);
    final SessionState from = _state;

    if (event == SessionEvent.kill) {
      return _commit(from, from, event, null, at);
    }

    if (event == SessionEvent.play && _fatal) {
      return _reject(from, event, 'fatal', at);
    }

    if (event == SessionEvent.focusLossDuck) {
      if (from == SessionState.interrupted) {
        return _reject(from, event, 'ignored', at);
      }
      _ducked = true;
      return _commit(from, from, event, null, at);
    }

    if (event == SessionEvent.focusGain) {
      _ducked = false;
      if (from == SessionState.interrupted) {
        if (at - _interruptedAtMs <= config.resumeWindowMs) {
          _state = SessionState.playing;
          _interruptedBy = null;
          return _commit(from, SessionState.playing, event, null, at);
        }
        return _reject(from, event, 'resume-window-expired', at);
      }
    }

    if (event == SessionEvent.errorFatal) {
      _fatal = true;
      _ducked = false;
      _interruptedBy = null;
      _state = SessionState.error;
      return _commit(from, SessionState.error, event, null, at);
    }

    if (event == SessionEvent.errorRetryable) {
      if (_retryCount + 1 > config.maxRetries) {
        return _reject(from, event, 'retry-exhausted', at);
      }
      _retryCount += 1;
      _ducked = false;
      _interruptedBy = null;
      _state = SessionState.error;
      return _commit(from, SessionState.error, event, null, at);
    }

    final SessionState? target = _table[(from, event)];
    if (target == null) return _reject(from, event, 'illegal', at);

    SessionState to = target;
    String? note;

    if (event == SessionEvent.play) {
      _resumeIntent = true;
      if (from == SessionState.ended) _positionMs = 0;
    } else if (event == SessionEvent.pause) {
      _resumeIntent = false;
    } else if (event == SessionEvent.appBackground) {
      _inBackground = true;
      if (kind == MediaKind.video && from == SessionState.playing) {
        to = SessionState.paused;
        note = 'video-paused-on-background';
      }
    } else if (event == SessionEvent.appForeground) {
      _inBackground = false;
      if (from == SessionState.paused) {
        final bool mayResume =
            (kind == MediaKind.audio || config.autoResumeOnForeground) &&
            _resumeIntent;
        if (!mayResume) {
          to = SessionState.paused;
          note = 'no-resume-intent';
        }
      }
    } else if (event == SessionEvent.focusLossExclusive) {
      _interruptedBy = (source == null || source.isEmpty) ? 'focus' : source;
      _interruptedAtMs = at;
    } else if (event == SessionEvent.focusGain) {
      _interruptedBy = null;
      _ducked = false;
    }

    _state = to;
    return _commit(from, to, event, note, at);
  }

  /// 位置只前进；duration 未知（<=0）时不夹上界。
  void tick({required int nowMs, required int positionMs}) {
    _nowMs = nowMs;
    final int candidate = _clampPosition(positionMs);
    if (candidate > _positionMs) _positionMs = candidate;
  }

  void seek(int positionMs) {
    _positionMs = _clampPosition(positionMs);
  }

  SessionSnapshot snapshot({required int nowMs}) {
    return SessionSnapshot(
      kind: kind,
      mediaId: mediaId,
      positionMs: _positionMs,
      durationMs: _durationMs,
      wasPlaying: _state == SessionState.playing || _state == SessionState.buffering,
      savedAtMs: nowMs,
      volume: _baseVolume,
    );
  }

  /// 冷启动恢复：仅返回"是否应该继续播"的意图，不直接进 playing。
  bool restore(SessionSnapshot s, {required int nowMs}) {
    if (s.kind != kind) return false;
    _nowMs = nowMs;
    final int duration = s.durationMs < 0 ? 0 : s.durationMs;
    int position = s.positionMs < 0 ? 0 : s.positionMs;
    if (position > duration) position = duration;
    _durationMs = duration;
    _positionMs = position;
    _baseVolume = _clampVolume(s.volume);
    _ducked = false;
    _inBackground = false;
    _retryCount = 0;
    _interruptedBy = null;
    _fatal = false;

    if (duration > 0 && position >= duration - 3000) {
      _positionMs = duration;
      _state = SessionState.ended;
      _resumeIntent = false;
      return false;
    }

    _state = SessionState.paused;
    _resumeIntent = s.wasPlaying;
    return s.wasPlaying;
  }

  /// 退避：base * 2^(count-1)，上限 30000；count<=0 时为 0。
  int retryDelayMs() {
    if (_retryCount <= 0) return 0;
    int base = config.retryBaseMs < 0 ? 0 : config.retryBaseMs;
    if (base > 30000) return 30000;
    for (int i = 1; i < _retryCount; i++) {
      base = base * 2;
      if (base > 30000) return 30000;
    }
    return base;
  }

  int _clampPosition(int value) {
    int p = value < 0 ? 0 : value;
    if (_durationMs > 0 && p > _durationMs) p = _durationMs;
    return p;
  }

  double _clampVolume(double value) {
    if (value.isNaN) return 1.0;
    if (value <= 0) return 0.0;
    if (value >= 1) return 1.0;
    return value;
  }

  SessionTransition _commit(
    SessionState from,
    SessionState to,
    SessionEvent event,
    String? note,
    int at,
  ) {
    if (to != from) {
      final int capacity = config.historyCapacity < 1 ? 1 : config.historyCapacity;
      _history.add(SessionTransition(
        from: from,
        to: to,
        event: event,
        applied: true,
        note: note,
        atMs: at,
      ));
      while (_history.length > capacity) {
        _history.removeAt(0);
      }
    }
    _lastReject = null;
    return SessionTransition(
      from: from,
      to: to,
      event: event,
      applied: true,
      note: note,
      atMs: at,
    );
  }

  SessionTransition _reject(
    SessionState from,
    SessionEvent event,
    String note,
    int at,
  ) {
    _lastReject = note;
    return SessionTransition(
      from: from,
      to: from,
      event: event,
      applied: false,
      note: note,
      atMs: at,
    );
  }
}
