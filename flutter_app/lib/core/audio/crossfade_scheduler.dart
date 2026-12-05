// file: lib/core/audio/crossfade_scheduler.dart
//
// 纯 Dart 音频交叉淡入淡出调度器。
// 不依赖 Flutter、不持有 Timer、不读系统时钟：所有时刻由调用方通过 nowMs 注入，
// 因此「同一串 nowMs 序列 -> 逐字段相同的结果」是构造性成立的，而不是靠测试兜底。
import 'dart:math' as math;

/// 把任意 double 收进 [0, 1]，并让 NaN 变成 0（NaN 会静默毒化整条混音链）。
double _clamp01(double v) {
  if (v.isNaN) {
    return 0.0;
  }
  if (v <= 0.0) {
    return 0.0;
  }
  if (v >= 1.0) {
    return 1.0;
  }
  return v;
}

/// 等功率（equal-power）淡变曲线。
///
/// 两条轨分别取 cos / sin，平方和恒为 1，交叠处听感响度不掉 3dB。
/// 端点做了短路：`cos(pi/2)` 在 double 下是 6.1e-17，不短路就会「淡完了还有一丝声音」。
abstract final class CrossfadeCurve {
  /// 半 π，避免每次调用重复算。
  static const double halfPi = math.pi / 2;

  /// 淡出曲线：`t=0 -> 1.0`，`t=1 -> 0.0`。
  static double fadeOut(double t) {
    final double c = _clamp01(t);
    if (c <= 0.0) {
      return 1.0;
    }
    if (c >= 1.0) {
      return 0.0;
    }
    return math.cos(c * halfPi);
  }

  /// 淡入曲线：`t=0 -> 0.0`，`t=1 -> 1.0`。
  static double fadeIn(double t) {
    final double c = _clamp01(t);
    if (c <= 0.0) {
      return 0.0;
    }
    if (c >= 1.0) {
      return 1.0;
    }
    return math.sin(c * halfPi);
  }

  /// `fadeOut(t)^2 + fadeIn(t)^2`，恒为 1，供自检与回归断言直接使用。
  static double powerSum(double t) {
    final double o = fadeOut(t);
    final double i = fadeIn(t);
    return o * o + i * i;
  }
}

/// 一条轨在当前帧的角色。
enum TrackRole {
  /// 未参与淡变（音量 = 基础音量）。
  idle,

  /// 正在淡出。全局至多一条。
  fadingOut,

  /// 正在淡入。全局至多一条。
  fadingIn,
}

/// 不可变：某条轨在某一帧的音量快照。
final class TrackLevel {
  const TrackLevel({
    required this.trackId,
    required this.baseVolume,
    required this.curve,
    required this.volume,
    required this.role,
  });

  /// 轨 id。
  final String trackId;

  /// 归一化后的基础音量（已夹到 [0, 1]）。
  final double baseVolume;

  /// 当前曲线值（含淡出起点增益，正常淡出为 1.0，被打断后可能小于 1）。
  final double curve;

  /// 对外音量 = baseVolume * curve，已夹到 [0, 1]。
  final double volume;

  /// 当前角色。
  final TrackRole role;

  bool get isIdle => role == TrackRole.idle;
  bool get isFadingOut => role == TrackRole.fadingOut;
  bool get isFadingIn => role == TrackRole.fadingIn;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is TrackLevel &&
        other.trackId == trackId &&
        other.baseVolume == baseVolume &&
        other.curve == curve &&
        other.volume == volume &&
        other.role == role;
  }

  @override
  int get hashCode =>
      Object.hash(trackId, baseVolume, curve, volume, role);

  @override
  String toString() =>
      'TrackLevel($trackId, vol=${volume.toStringAsFixed(6)}, '
      'curve=${curve.toStringAsFixed(6)}, role=${role.name})';
}

/// 不可变：某一帧的完整混音快照。
///
/// 计数类 getter 直接由 [tracks] 的角色统计得出，
/// 因此 `activeCount == idleCount + fadingOutCount + fadingInCount` 是结构恒等式。
final class CrossfadeSnapshot {
  CrossfadeSnapshot({
    required this.nowMs,
    required List<TrackLevel> tracks,
    this.clockWentBack = false,
  }) : tracks = List<TrackLevel>.unmodifiable(tracks);

  /// 本帧对应的调度时刻（时间回拨时回落为上一次的有效时刻）。
  final int nowMs;

  /// 活跃轨，按 id 升序，保证输出稳定可比。
  final List<TrackLevel> tracks;

  /// 本帧是否检测到时间回拨（该帧只报不推进）。
  final bool clockWentBack;

  int get activeCount => tracks.length;

  int get fadingOutCount =>
      tracks.where((TrackLevel t) => t.role == TrackRole.fadingOut).length;

  int get fadingInCount =>
      tracks.where((TrackLevel t) => t.role == TrackRole.fadingIn).length;

  int get idleCount =>
      tracks.where((TrackLevel t) => t.role == TrackRole.idle).length;

  TrackLevel? levelOf(String trackId) {
    for (final TrackLevel t in tracks) {
      if (t.trackId == trackId) {
        return t;
      }
    }
    return null;
  }

  /// 不存在（含已收口释放）的轨一律返回 0.0，调用方无需判空。
  double volumeOf(String trackId) => levelOf(trackId)?.volume ?? 0.0;

  bool contains(String trackId) => levelOf(trackId) != null;

  List<String> get trackIds =>
      tracks.map((TrackLevel t) => t.trackId).toList(growable: false);

  /// 当前淡出轨（至多一条）便于断言。
  TrackLevel? get fadingOutLevel {
    for (final TrackLevel t in tracks) {
      if (t.role == TrackRole.fadingOut) {
        return t;
      }
    }
    return null;
  }

  /// 当前淡入轨（至多一条）便于断言。
  TrackLevel? get fadingInLevel {
    for (final TrackLevel t in tracks) {
      if (t.role == TrackRole.fadingIn) {
        return t;
      }
    }
    return null;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! CrossfadeSnapshot) {
      return false;
    }
    if (other.nowMs != nowMs ||
        other.clockWentBack != clockWentBack ||
        other.tracks.length != tracks.length) {
      return false;
    }
    for (int i = 0; i < tracks.length; i++) {
      if (tracks[i] != other.tracks[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(nowMs, clockWentBack, Object.hashAll(tracks));

  @override
  String toString() => 'CrossfadeSnapshot(now=$nowMs, back=$clockWentBack, '
      'tracks=$tracks)';
}

/// 不可变：调度器累计计数（不参与快照比较，避免破坏幂等）。
final class CrossfadeStats {
  const CrossfadeStats({
    required this.superseded,
    required this.shortened,
    required this.completed,
    required this.clockWentBack,
    required this.degradedInputs,
    required this.clampedVolume,
  });

  static const CrossfadeStats zero = CrossfadeStats(
    superseded: 0,
    shortened: 0,
    completed: 0,
    clockWentBack: 0,
    degradedInputs: 0,
    clampedVolume: 0,
  );

  /// 旧淡变被新淡变顶掉的次数（旧淡出轨直接归 0）。
  final int superseded;

  /// fadeMs 超出出轨剩余时长被收缩的次数。
  final int shortened;

  /// 正常走到 endMs 收口的淡变次数。
  final int completed;

  /// 检测到时间回拨的次数。
  final int clockWentBack;

  /// 非法输入（空 id / 未知 id / NaN / 静音轨参与淡变等）降级次数。
  final int degradedInputs;

  /// 基础音量越界被夹到 [0, 1] 的次数。
  final int clampedVolume;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is CrossfadeStats &&
        other.superseded == superseded &&
        other.shortened == shortened &&
        other.completed == completed &&
        other.clockWentBack == clockWentBack &&
        other.degradedInputs == degradedInputs &&
        other.clampedVolume == clampedVolume;
  }

  @override
  int get hashCode => Object.hash(
        superseded,
        shortened,
        completed,
        clockWentBack,
        degradedInputs,
        clampedVolume,
      );

  @override
  String toString() => 'CrossfadeStats(superseded=$superseded, '
      'shortened=$shortened, completed=$completed, '
      'clockWentBack=$clockWentBack, degraded=$degradedInputs, '
      'clamped=$clampedVolume)';
}

/// 一条轨的内部状态。
final class _TrackState {
  _TrackState({
    required this.id,
    required this.baseVolume,
    required this.durationMs,
    required this.startedAtMs,
  });

  final String id;
  double baseVolume;
  final int? durationMs;
  final int startedAtMs;
  double curve = 1.0;
  TrackRole role = TrackRole.idle;

  /// 出轨在 [atMs] 时刻还剩多少毫秒；未知时长返回 null（不收缩）。
  int? remainingAt(int atMs) {
    final int? d = durationMs;
    if (d == null) {
      return null;
    }
    final int used = atMs - startedAtMs;
    final int rem = used <= 0 ? d : d - used;
    return rem < 0 ? 0 : rem;
  }
}

/// 一次进行中的淡变。
final class _Fade {
  const _Fade({
    required this.outId,
    required this.inId,
    required this.startMs,
    required this.endMs,
    required this.fadeMs,
    required this.outStartGain,
  });

  final String outId;
  final String inId;

  /// 淡出起点 = 调用方给的 atMs（不是「从现在起」）。
  final int startMs;

  /// 收口时刻 = startMs + fadeMs。
  final int endMs;
  final int fadeMs;

  /// 出轨在淡变开始时的曲线值（正常是 1.0；被打断接续时可能 < 1）。
  final double outStartGain;
}

/// 交叉淡入淡出调度器。
///
/// 用法：
/// ```dart
/// final s = CrossfadeScheduler()
///   ..addTrack('A', baseVolume: 1.0, durationMs: 200000, atMs: 0)
///   ..addTrack('B', baseVolume: 0.8)
///   ..beginCrossfade('A', 'B', 196000, 4000);
/// final snapshot = s.tick(196000);
/// ```
final class CrossfadeScheduler {
  final Map<String, _TrackState> _tracks = <String, _TrackState>{};
  _Fade? _fade;
  int? _lastTickMs;
  CrossfadeSnapshot? _snapshotCache;

  int _superseded = 0;
  int _shortened = 0;
  int _completed = 0;
  int _clockWentBack = 0;
  int _degraded = 0;
  int _clamped = 0;

  /// 上一次被接受的调度时刻；从未 tick 过为 null。
  int? get lastTickMs => _lastTickMs;

  /// 是否存在进行中的淡变。
  bool get hasActiveFade => _fade != null;

  /// 当前淡变的收口时刻（`atMs + fadeMs`，可能已被剩余时长收缩）。
  int? get activeFadeEndMs => _fade?.endMs;

  /// 当前淡变的起点时刻。
  int? get activeFadeStartMs => _fade?.startMs;

  CrossfadeStats get stats => CrossfadeStats(
        superseded: _superseded,
        shortened: _shortened,
        completed: _completed,
        clockWentBack: _clockWentBack,
        degradedInputs: _degraded,
        clampedVolume: _clamped,
      );

  /// 登记一条轨。
  ///
  /// [durationMs] 可选，仅用于第 4 条「fadeMs 超出剩余时长要收缩」；
  /// [atMs] 是它开始播放的时刻（默认 0），剩余时长按 `durationMs - (T - atMs)` 算。
  /// 重复登记同 id 只更新音量与时长，不清空已有曲线状态（幂等）。
  bool addTrack(
    String id, {
    double baseVolume = 1.0,
    int? durationMs,
    int atMs = 0,
  }) {
    if (id.isEmpty) {
      _degraded++;
      return false;
    }
    var base = baseVolume;
    if (base.isNaN) {
      base = 0.0;
      _degraded++;
    } else if (base.isInfinite) {
      base = base > 0 ? 1.0 : 0.0;
      _degraded++;
      _clamped++;
    }
    if (base > 1.0) {
      base = 1.0;
      _clamped++;
    } else if (base < 0.0) {
      base = 0.0;
      _clamped++;
    }
    var start = atMs;
    if (start < 0) {
      start = 0;
      _degraded++;
    }
    var dur = durationMs;
    if (dur != null && dur < 0) {
      dur = 0;
      _degraded++;
    }
    final _TrackState? existing = _tracks[id];
    if (existing != null) {
      existing.baseVolume = base;
      _snapshotCache = null;
      return false;
    }
    _tracks[id] = _TrackState(
      id: id,
      baseVolume: base,
      durationMs: dur,
      startedAtMs: start,
    );
    _snapshotCache = null;
    return true;
  }

  /// 手动下线一条轨（调用方在此释放解码器）。
  ///
  /// 若该轨正参与淡变，淡变被整体丢弃，另一侧轨停在当前曲线值上转为 idle。
  bool removeTrack(String id) {
    if (id.isEmpty) {
      _degraded++;
      return false;
    }
    final _TrackState? removed = _tracks.remove(id);
    if (removed == null) {
      _degraded++;
      return false;
    }
    final _Fade? f = _fade;
    if (f != null && (f.outId == id || f.inId == id)) {
      final _TrackState? other = _tracks[f.outId == id ? f.inId : f.outId];
      if (other != null) {
        other.role = TrackRole.idle;
      }
      _fade = null;
    }
    _snapshotCache = null;
    return true;
  }

  /// 单次淡变时长上限（约 34 年），防止 `1e300` 这类有限但会溢出的入参把 round() 打爆。
  static const int maxFadeMs = 1 << 40;

  /// 开始一次淡变。
  ///
  /// [atMs] 是淡出的**起点**，不是「从现在起」；`endMs = atMs + fadeMs`。
  /// [fadeMs] 用 [num] 接收，才能把 `NaN` / `Infinity` 这些非法值降级而不是崩掉。
  /// 返回是否真的落地了一次淡变（或瞬时切换）。非法输入一律返回 false 并计 degrade。
  bool beginCrossfade(
    String outgoingId,
    String incomingId,
    int atMs,
    num fadeMs,
  ) {
    var deferredDegrade = false;
    var start = atMs;
    if (start < 0) {
      start = 0;
      deferredDegrade = true;
    }

    final _TrackState? out = _tracks[outgoingId];
    final _TrackState? inc = _tracks[incomingId];
    if (outgoingId.isEmpty ||
        incomingId.isEmpty ||
        out == null ||
        inc == null ||
        outgoingId == incomingId) {
      _degraded++;
      return false;
    }
    // 静音轨不参与淡变（淡入会突然出声，是明确 bug），直接拒绝。
    if (out.baseVolume <= 0.0 || inc.baseVolume <= 0.0) {
      _degraded++;
      return false;
    }

    var dur = 0;
    if (fadeMs.isNaN || fadeMs.isInfinite) {
      dur = 0;
      _degraded++;
    } else if (fadeMs <= 0) {
      dur = 0;
    } else if (fadeMs > maxFadeMs) {
      dur = maxFadeMs;
      _degraded++;
    } else {
      dur = fadeMs.round();
    }

    final _Fade? current = _fade;
    if (current != null) {
      // 想淡出的正是当前正在淡出的那条：它马上要归 0，无从接续，视为非法。
      if (current.outId == outgoingId) {
        _degraded++;
        return false;
      }
      // 旧淡变立即收口：旧出轨归 0 并摘除，旧入轨按「此刻」的曲线值定格。
      _collapseFade(start);
    }
    if (deferredDegrade) {
      _degraded++;
    }

    // 第 4 条：不得晚于出轨剩余时长。
    final int? remaining = out.remainingAt(start);
    if (remaining != null && dur > remaining) {
      dur = remaining;
      _shortened++;
    }

    // 第 3 条：非正时长 = 瞬时切换，不进曲线计算，也绝不除零。
    if (dur <= 0) {
      _tracks.remove(outgoingId);
      inc.curve = 1.0;
      inc.role = TrackRole.idle;
      _fade = null;
      _completed++;
      _snapshotCache = null;
      return true;
    }

    final double gain = _clamp01(out.curve);
    _fade = _Fade(
      outId: outgoingId,
      inId: incomingId,
      startMs: start,
      endMs: start + dur,
      fadeMs: dur,
      outStartGain: gain,
    );
    out.role = TrackRole.fadingOut;
    out.curve = gain;
    inc.role = TrackRole.fadingIn;
    inc.curve = 0.0;
    _snapshotCache = null;
    return true;
  }

  /// 旧淡变收口：出轨直接归 0 并从活跃表摘除，入轨定格在当前曲线值。
  ///
  /// 「定格」是 rule 6 的接续机制：紧接着 [beginCrossfade] 会把这个定格值取成
  /// 新淡变的 `outStartGain`，于是 B 从 0.7071 继续而不是从 1.0 重来。
  /// 若新淡变的出轨不是这条轨，它就以定格值留在 idle 角色上（语义按字面取舍：
  /// 宁可变小也不许「啪」地跳回 1.0，跳变是爆音）。
  void _collapseFade(int atMs) {
    final _Fade? f = _fade;
    if (f == null) {
      return;
    }
    final _TrackState? inc = _tracks[f.inId];
    if (inc != null) {
      inc.curve = CrossfadeCurve.fadeIn(_progressOf(f, atMs));
      inc.role = TrackRole.idle;
    }
    _tracks.remove(f.outId);
    _fade = null;
    _superseded++;
  }

  double _progressOf(_Fade f, int atMs) {
    if (f.fadeMs <= 0) {
      return 1.0;
    }
    return _clamp01((atMs - f.startMs) / f.fadeMs);
  }

  /// 推进到 [nowMs] 并返回快照。
  ///
  /// - 同一 nowMs 重复调用返回同一实例（幂等）；
  /// - `nowMs < lastTickMs` 只计数、不推进、不改 lastTickMs。
  CrossfadeSnapshot tick(int nowMs) {
    var requested = nowMs;
    if (requested < 0) {
      requested = 0;
      _degraded++;
    }
    final int? last = _lastTickMs;
    if (last != null && requested < last) {
      _clockWentBack++;
      _snapshotCache = null;
      return _buildSnapshot(last, true);
    }
    final CrossfadeSnapshot? cached = _snapshotCache;
    if (cached != null && last == requested) {
      return cached;
    }
    _lastTickMs = requested;
    _advance(requested);
    final CrossfadeSnapshot snap = _buildSnapshot(requested, false);
    _snapshotCache = snap;
    return snap;
  }

  void _advance(int nowMs) {
    final _Fade? f = _fade;
    if (f == null) {
      return;
    }
    final double t = _progressOf(f, nowMs);
    if (t >= 1.0) {
      // 第 10 条：收口后出轨必须从活跃表消失（否则等于泄漏一路解码器）。
      _tracks.remove(f.outId);
      final _TrackState? inc = _tracks[f.inId];
      if (inc != null) {
        inc.curve = 1.0;
        inc.role = TrackRole.idle;
      }
      _fade = null;
      _completed++;
      return;
    }
    final _TrackState? out = _tracks[f.outId];
    if (out != null) {
      out.role = TrackRole.fadingOut;
      out.curve = _clamp01(f.outStartGain * CrossfadeCurve.fadeOut(t));
    }
    final _TrackState? inc = _tracks[f.inId];
    if (inc != null) {
      inc.role = TrackRole.fadingIn;
      inc.curve = CrossfadeCurve.fadeIn(t);
    }
  }

  CrossfadeSnapshot _buildSnapshot(int nowMs, bool clockWentBack) {
    final List<String> ids = _tracks.keys.toList()..sort();
    final List<TrackLevel> levels = <TrackLevel>[];
    for (final String id in ids) {
      final _TrackState s = _tracks[id]!;
      final double curve =
          s.curve.isFinite ? _clamp01(s.curve) : 0.0;
      double vol = s.baseVolume * curve;
      if (!vol.isFinite) {
        vol = 0.0;
      }
      vol = _clamp01(vol);
      levels.add(TrackLevel(
        trackId: id,
        baseVolume: s.baseVolume,
        curve: curve,
        volume: vol,
        role: s.role,
      ));
    }
    return CrossfadeSnapshot(
      nowMs: nowMs,
      tracks: levels,
      clockWentBack: clockWentBack,
    );
  }

  /// 清空全部状态（含计数），便于复用与测试。
  void reset() {
    _tracks.clear();
    _fade = null;
    _lastTickMs = null;
    _snapshotCache = null;
    _superseded = 0;
    _shortened = 0;
    _completed = 0;
    _clockWentBack = 0;
    _degraded = 0;
    _clamped = 0;
  }
}
