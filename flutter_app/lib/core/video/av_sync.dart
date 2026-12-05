// file: lib/core/video/av_sync.dart
import 'dart:math' as math;

/// 一帧视频的时间信息。
class VideoFrame {
  const VideoFrame({required this.ptsMs, required this.durationMs});

  /// 媒体时间轴上的显示时刻（ms）。
  final int ptsMs;

  /// 该帧应持续多久（1/fps，ms）。
  final int durationMs;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is VideoFrame &&
        other.ptsMs == ptsMs &&
        other.durationMs == durationMs;
  }

  @override
  int get hashCode => Object.hash(ptsMs, durationMs);

  @override
  String toString() => 'VideoFrame(ptsMs: $ptsMs, durationMs: $durationMs)';
}

/// 音频时钟：同步的唯一基准。
class AudioClock {
  const AudioClock({
    required this.positionMs,
    required this.discontinuitySeq,
  });

  final int positionMs;

  /// 每次 seek / 缓冲重连 / 音频设备重建都要 +1；跨这个序号的时间差不可比。
  final int discontinuitySeq;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is AudioClock &&
        other.positionMs == positionMs &&
        other.discontinuitySeq == discontinuitySeq;
  }

  @override
  int get hashCode => Object.hash(positionMs, discontinuitySeq);

  @override
  String toString() =>
      'AudioClock(positionMs: $positionMs, seq: $discontinuitySeq)';
}

enum SyncAction {
  /// 立刻显示（落后在容差内，或已超过"等不起"的上限）。
  show,

  /// 丢弃这一帧（落后太多，追不回来）。
  drop,

  /// 先不出画，等音频追上（超前了）。
  hold,

  /// 时钟不连续 / 差异离谱，要求调用方整体重置基准。
  resync,
}

/// 决策原因。两个语义映射（枚举成员不够用，按下面的约定读）：
/// * 容差与丢帧阈值之间的"正常抖动带"（以及 seek 后首帧、小超前）→ [inTolerance]；
/// * 落后到 resync 阈值以上 → [discontinuity]：丢帧已经追不回来，等于"基准失效"。
enum SyncReason {
  inTolerance,
  lateDropped,
  lateShowAnyway,
  earlyHold,
  earlyTooFar,
  discontinuity,
  noClockYet,
}

class SyncDecision {
  const SyncDecision({
    required this.action,
    required this.driftMs,
    required this.waitMs,
    required this.reason,
  });

  final SyncAction action;

  /// 正 = 视频超前音频；负 = 视频落后。
  final int driftMs;

  /// hold 时要等多久（其他动作恒 0，hold 时恒 > 0）。
  final int waitMs;

  final SyncReason reason;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is SyncDecision &&
        other.action == action &&
        other.driftMs == driftMs &&
        other.waitMs == waitMs &&
        other.reason == reason;
  }

  @override
  int get hashCode => Object.hash(action, driftMs, waitMs, reason);

  @override
  String toString() =>
      'SyncDecision(${action.name}, drift: $driftMs, wait: $waitMs, '
      'reason: ${reason.name})';
}

/// 纯逻辑的音画同步决策器：不 import flutter、不碰播放器、不读墙钟。
///
/// 约定（调用方必须遵守才能得到正确结果）：
/// * [AudioClock.positionMs] < 0 表示"音频时钟还没起步"，此时只出画、不丢帧
///   （reason = [SyncReason.noClockYet]）。
/// * 落后到 [resyncThresholdMs] 以上时 reason 用 [SyncReason.discontinuity]：
///   枚举里没有 lateTooFar，而语义上它就是"基准已失效"。
/// * 每次 [decide] 恰好落入 shown / dropped / hold / resync 之一，
///   因此 `shownCount + droppedCount + holdCount + resyncCount == decideCount`。
class AvSync {
  AvSync({
    this.toleranceMs = 40,
    this.dropThresholdMs = 120,
    this.maxConsecutiveDrops = 3,
    this.holdThresholdMs = 60,
    this.resyncThresholdMs = 2000,
    this.maxHoldMs = 80,
  });

  /// ±该值内视为同步（闭区间）。人耳对 > 45ms 的唇音错位敏感。
  final int toleranceMs;

  /// 落后超过它才考虑丢帧（开区间：正好等于不丢）。
  final int dropThresholdMs;

  /// 连续丢帧上限，达到后必须硬显示，防止"丢到黑屏"。
  final int maxConsecutiveDrops;

  /// 超前超过它才 hold。
  final int holdThresholdMs;

  /// 差异超过它 → resync（不是丢帧能救的）。
  final int resyncThresholdMs;

  /// 单次 hold 的等待上限。
  final int maxHoldMs;

  int _shownCount = 0;
  int _droppedCount = 0;
  int _holdCount = 0;
  int _resyncCount = 0;
  int _consecutiveDrops = 0;
  int _invalidRateCount = 0;
  int _decideCount = 0;

  int? _lastPtsMs;
  int? _lastDiscontinuitySeq;
  bool _seekPending = false;

  int get droppedCount => _droppedCount;

  int get consecutiveDrops => _consecutiveDrops;

  int get resyncCount => _resyncCount;

  int get holdCount => _holdCount;

  int get shownCount => _shownCount;

  /// 非法倍速（<= 0。参数是 int，NaN 不可能传进来）被当成 1.0x 的次数。
  int get invalidRateCount => _invalidRateCount;

  /// [decide] 被调用的次数，用于自检恒等式。
  int get decideCount => _decideCount;

  /// seek 之后调用：清空历史，下一次 decide 只要时钟连续就返回 show/inTolerance。
  void onSeek() {
    _consecutiveDrops = 0;
    _lastPtsMs = null;
    _seekPending = true;
    // 故意保留 _lastDiscontinuitySeq：seek 往往伴随 discontinuitySeq +1，
    // 那种情况下应该 resync 而不是硬出画。
  }

  /// 每帧调一次。
  SyncDecision decide({
    required VideoFrame frame,
    required AudioClock clock,
    required int playbackRateMilli,
  }) {
    _decideCount++;

    int rate = playbackRateMilli;
    if (rate <= 0) {
      _invalidRateCount++;
      rate = 1000;
    }

    // 墙钟阈值 → 媒体轴阈值：倍速越大，媒体轴上能容忍的 ms 越少。
    final double scale = 1000.0 / rate;
    final double toleranceScaled = toleranceMs * scale;
    final double dropScaled = dropThresholdMs * scale;
    final double holdScaled = holdThresholdMs * scale;
    final double resyncScaled = resyncThresholdMs * scale;
    final double maxHoldScaled = maxHoldMs * scale;

    final int driftMs = frame.ptsMs - clock.positionMs;
    final double drift = driftMs.toDouble();

    // 1) 帧本身不合法：没有可用时长，时间轴不可信。
    if (frame.durationMs <= 0) {
      return _resyncDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.discontinuity,
      );
    }

    // 2) 音频时钟还没起步：不丢、不等，先出画。
    if (clock.positionMs < 0) {
      return _showDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.noClockYet,
      );
    }

    // 3) 时钟不连续：基准变了，drift 无意义。必须先于 drift 判断。
    final int? lastSeq = _lastDiscontinuitySeq;
    if (lastSeq != null && lastSeq != clock.discontinuitySeq) {
      return _resyncDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.discontinuity,
      );
    }

    // 4) seek 后的第一帧：时钟连续就无条件出画（永远不该丢）。
    if (_seekPending) {
      _seekPending = false;
      return _showDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.inTolerance,
      );
    }

    // 5) pts 倒退：同一段时钟里 pts 不该往回走。
    final int? lastPts = _lastPtsMs;
    if (lastPts != null && frame.ptsMs < lastPts) {
      return _resyncDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.discontinuity,
      );
    }

    // 6) 同步（闭区间：== tolerance 也算同步）。
    if (drift.abs() <= toleranceScaled) {
      return _showDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.inTolerance,
      );
    }

    if (drift > 0) {
      // 超前：等到也是白等 → resync。
      if (drift > resyncScaled || drift > maxHoldScaled * 4) {
        return _resyncDecision(
          frame: frame,
          clock: clock,
          driftMs: driftMs,
          reason: SyncReason.earlyTooFar,
        );
      }
      if (drift > holdScaled) {
        double wait = drift - toleranceScaled;
        if (wait > maxHoldScaled) {
          wait = maxHoldScaled;
        }
        final int waitMs = wait.round();
        if (waitMs > 0) {
          return _holdDecision(
            frame: frame,
            clock: clock,
            driftMs: driftMs,
            waitMs: waitMs,
          );
        }
        // 算出来不足 1ms：等同于不等待，直接出画，避免出现 waitMs == 0 的假 hold。
        return _showDecision(
          frame: frame,
          clock: clock,
          driftMs: driftMs,
          reason: SyncReason.inTolerance,
        );
      }
      // 小超前：人眼看不出来，直接显示，反而少一次节流。
      return _showDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.inTolerance,
      );
    }

    // 落后。
    final double late = -drift;
    if (late > resyncScaled) {
      return _resyncDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.discontinuity,
      );
    }
    if (late > dropScaled) {
      if (_consecutiveDrops < maxConsecutiveDrops) {
        _droppedCount++;
        _consecutiveDrops++;
        _remember(frame, clock);
        return SyncDecision(
          action: SyncAction.drop,
          driftMs: driftMs,
          waitMs: 0,
          reason: SyncReason.lateDropped,
        );
      }
      // 已连续丢到上限：硬显示，并把连续计数清零。
      // 不清零的话下一帧仍是"到上限"，上限等于永久失效（会一直硬显示）。
      _consecutiveDrops = 0;
      return _showDecision(
        frame: frame,
        clock: clock,
        driftMs: driftMs,
        reason: SyncReason.lateShowAnyway,
      );
    }
    // 落后但在丢帧阈值内：正常抖动，不要动它。
    return _showDecision(
      frame: frame,
      clock: clock,
      driftMs: driftMs,
      reason: SyncReason.inTolerance,
    );
  }

  void _remember(VideoFrame frame, AudioClock clock) {
    _lastPtsMs = frame.ptsMs;
    _lastDiscontinuitySeq = clock.discontinuitySeq;
  }

  SyncDecision _showDecision({
    required VideoFrame frame,
    required AudioClock clock,
    required int driftMs,
    required SyncReason reason,
  }) {
    _shownCount++;
    _consecutiveDrops = 0;
    _remember(frame, clock);
    return SyncDecision(
      action: SyncAction.show,
      driftMs: driftMs,
      waitMs: 0,
      reason: reason,
    );
  }

  SyncDecision _holdDecision({
    required VideoFrame frame,
    required AudioClock clock,
    required int driftMs,
    required int waitMs,
  }) {
    _holdCount++;
    _consecutiveDrops = 0;
    _remember(frame, clock);
    return SyncDecision(
      action: SyncAction.hold,
      driftMs: driftMs,
      waitMs: waitMs,
      reason: SyncReason.earlyHold,
    );
  }

  SyncDecision _resyncDecision({
    required VideoFrame frame,
    required AudioClock clock,
    required int driftMs,
    required SyncReason reason,
  }) {
    _resyncCount++;
    _consecutiveDrops = 0;
    // resync 之后基准要靠调用方重建；下一次 decide 按普通流程评估即可。
    _seekPending = false;
    _remember(frame, clock);
    return SyncDecision(
      action: SyncAction.resync,
      driftMs: driftMs,
      waitMs: 0,
      reason: reason,
    );
  }
}

/// 便于调用方在 hold 时按倍速换算成墙钟等待时间（不做节流，只做换算）。
int holdWaitToWallClock(int waitMs, int playbackRateMilli) {
  final int rate = playbackRateMilli <= 0 ? 1000 : playbackRateMilli;
  return math.max(0, (waitMs * 1000 / rate).round());
}
