// file: lib/core/audio/playback_resumer.dart
import 'dart:async';

import 'audio_focus.dart';

/// resume() 的结果，调用方据此决定 UI（弹"继续播放？"还是不弹）。
enum ResumeOutcome {
  /// 真正续播了。
  resumed,

  /// 之前已经续播过，这次是幂等空转。
  alreadyResumed,

  /// 没有待恢复的打断。
  nothingToResume,

  /// 打断时本来就没在播，不自动续播。
  wasNotPlaying,

  /// 超出 resumeWindow，用户已经走开了。
  expired,

  /// 拿不到焦点（或 backend 播放失败），保持暂停。
  denied,
}

/// 一次打断的冻结快照，只读。
class InterruptionSnapshot {
  const InterruptionSnapshot({
    required this.ownerId,
    required this.interrupter,
    required this.position,
    required this.wasPlaying,
    required this.at,
  });

  /// 被打断的播放器。
  final String ownerId;

  /// 被谁打断（'call' / 'assistant' / 'other_player' ...）。
  final String interrupter;

  /// 打断瞬间的播放进度。
  final Duration position;

  /// 打断瞬间是否处于播放中——这是"能不能自动续播"的唯一开关。
  final bool wasPlaying;

  /// 打断发生的时间点（注入时钟）。
  final DateTime at;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is InterruptionSnapshot &&
          other.ownerId == ownerId &&
          other.interrupter == interrupter &&
          other.position == position &&
          other.wasPlaying == wasPlaying &&
          other.at == at;

  @override
  int get hashCode =>
      Object.hash(ownerId, interrupter, position, wasPlaying, at);

  @override
  String toString() => 'InterruptionSnapshot(owner: $ownerId, '
      'interrupter: $interrupter, position: $position, '
      'wasPlaying: $wasPlaying, at: $at)';
}

/// 续播前去要焦点的方式，用函数注入以避免和 AudioFocusManager 强耦合。
typedef FocusRequestCallback = Future<bool> Function(String ownerId);

/// 打断恢复器：记住"被谁打断、进度多少、当时是否在播"，再决定要不要回来。
class PlaybackResumer {
  PlaybackResumer({
    required AudioBackend backend,
    required FocusRequestCallback requestFocus,
    DateTime Function()? clock,
    this.resumeWindow = const Duration(seconds: 60),
    this.ownerId = 'primary',
    void Function(ResumeOutcome outcome)? onOutcome,
  })  : _backend = backend,
        _requestFocus = requestFocus,
        _clock = clock ?? DateTime.now,
        _onOutcome = onOutcome;

  /// 超过这个时长就不再自动续播。
  final Duration resumeWindow;

  /// 本 resumer 代表的播放器 id，用于重新要焦点。
  final String ownerId;

  final AudioBackend _backend;
  final FocusRequestCallback _requestFocus;
  final DateTime Function() _clock;
  final void Function(ResumeOutcome outcome)? _onOutcome;

  InterruptionSnapshot? _snapshot;
  Future<ResumeOutcome>? _inFlight;
  bool _resumed = false;
  bool _disposed = false;

  InterruptionSnapshot? get snapshot => _snapshot;

  bool get isInterrupted => _snapshot != null;

  bool get hasResumed => _resumed;

  bool get isDisposed => _disposed;

  /// 被打断时调用。连续打断只保留第一次的快照。
  void interrupted({
    required String interrupter,
    required Duration position,
    required bool wasPlaying,
  }) {
    if (_disposed) return;
    if (_snapshot != null) {
      // 第二次打断落地时播放器通常已经 pause 在 0，
      // 用它覆盖第一次的真实进度就是"回来进度变 0"那个 bug。
      return;
    }
    _snapshot = InterruptionSnapshot(
      ownerId: ownerId,
      interrupter: interrupter,
      position: position < Duration.zero ? Duration.zero : position,
      wasPlaying: wasPlaying,
      at: _clock(),
    );
    _resumed = false;
  }

  /// 尝试续播。幂等：并发或连续调用最多只真正 play() 一次。
  Future<ResumeOutcome> resume() {
    if (_disposed) {
      return Future<ResumeOutcome>.value(ResumeOutcome.nothingToResume);
    }
    final Future<ResumeOutcome>? inFlight = _inFlight;
    if (inFlight != null) {
      return inFlight;
    }
    if (_resumed) {
      return Future<ResumeOutcome>.value(ResumeOutcome.alreadyResumed);
    }
    final Future<ResumeOutcome> run = _run();
    _inFlight = run;
    return run.whenComplete(() {
      if (identical(_inFlight, run)) {
        _inFlight = null;
      }
    });
  }

  /// 放弃恢复（用户手动关掉了）。
  void cancel() {
    if (_disposed) return;
    _snapshot = null;
    _resumed = false;
  }

  /// 释放资源；之后所有调用 no-op。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _snapshot = null;
    _inFlight = null;
  }

  Future<ResumeOutcome> _run() async {
    final InterruptionSnapshot? snap = _snapshot;
    if (snap == null) {
      return _report(ResumeOutcome.nothingToResume);
    }
    if (!snap.wasPlaying) {
      _snapshot = null;
      return _report(ResumeOutcome.wasNotPlaying);
    }

    final Duration elapsed = _clock().difference(snap.at);
    if (elapsed > resumeWindow) {
      _snapshot = null;
      return _report(ResumeOutcome.expired);
    }

    bool granted = false;
    try {
      granted = await _requestFocus(ownerId);
    } catch (_) {
      granted = false;
    }
    if (_disposed) {
      return ResumeOutcome.nothingToResume;
    }
    if (!granted) {
      // 快照留着，等下一次（比如焦点回来时）再试。
      return _report(ResumeOutcome.denied);
    }

    try {
      await _backend.play();
    } catch (_) {
      return _report(ResumeOutcome.denied);
    }
    if (_disposed) {
      return ResumeOutcome.nothingToResume;
    }

    _snapshot = null;
    _resumed = true;
    return _report(ResumeOutcome.resumed);
  }

  ResumeOutcome _report(ResumeOutcome outcome) {
    final void Function(ResumeOutcome outcome)? callback = _onOutcome;
    if (callback != null) {
      try {
        callback(outcome);
      } catch (_) {}
    }
    return outcome;
  }
}
