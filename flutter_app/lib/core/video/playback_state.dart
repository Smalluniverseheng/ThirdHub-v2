// file: lib/core/video/playback_state.dart

/// 播放阶段。UI 只需要关心这个枚举，不需要知道后端实例。
enum PlaybackPhase {
  idle,
  preparing,
  ready,
  playing,
  paused,
  buffering,
  completed,
  failed,
  disposing,
}

/// 不可变状态快照。所有字段 final，变更一律走 copyWith。
class PlaybackState {
  const PlaybackState({
    this.phase = PlaybackPhase.idle,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffered = Duration.zero,
    this.error,
    this.generation = 0,
  });

  final PlaybackPhase phase;
  final Duration position;
  final Duration duration;
  final Duration buffered;
  final Object? error;
  final int generation;

  static const int _positionQuantumMs = 200;

  int get _quantizedPosition =>
      (position.inMilliseconds ~/ _positionQuantumMs) * _positionQuantumMs;

  PlaybackState copyWith({
    PlaybackPhase? phase,
    Duration? position,
    Duration? duration,
    Duration? buffered,
    Object? error,
    int? generation,
    bool clearError = false,
  }) {
    return PlaybackState(
      phase: phase ?? this.phase,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      buffered: buffered ?? this.buffered,
      error: clearError ? null : (error ?? this.error),
      generation: generation ?? this.generation,
    );
  }

  /// 只比较会影响 UI 的字段；position 按 200ms 量化，避免每帧都判定为变更。
  /// generation 纳入比较：换源后即使 phase/position 相同也必须广播新快照。
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PlaybackState &&
        other.phase == phase &&
        other._quantizedPosition == _quantizedPosition &&
        other.duration == duration &&
        other.buffered == buffered &&
        other.error == error &&
        other.generation == generation;
  }

  @override
  int get hashCode => Object.hash(
        phase,
        _quantizedPosition,
        duration,
        buffered,
        error,
        generation,
      );

  @override
  String toString() =>
      'PlaybackState(phase: $phase, position: $position, duration: $duration, '
      'buffered: $buffered, error: $error, generation: $generation)';
}
