// file: lib/core/gesture/gesture_arena_lite.dart

/// 纯 Dart 手势仲裁层（零 Flutter 依赖、零 Timer、时间由调用方注入）。
///
/// 设计要点：
/// - 所有状态以 `pointerId` 索引，`pointerId` 是唯一身份，index 只是数组位置。
/// - `pending` 期不吐位移；锁定方向/授权赢家那一帧的 `outputAnchor` 取当前点，
///   因此首个输出帧位移为 0（首帧不跳），且已消耗的 slop 被永久吞掉、不会回吐。
/// - 方向锁只写一次（`_Segment.axis` 的写一次守卫），代码里不存在"改判"分支，
///   所以也不存在需要回收的历史偏移。
library;

import 'dart:math' as math;

/// 成员声明时的轴约束。
enum ArenaAxis { any, horizontal, vertical }

/// 赢家是如何产生的。
enum ArenaWinReason { none, drag, longPress }

/// 二维位移值对象（自备，不依赖 `dart:ui` 的 Offset）。
class Vec2 {
  const Vec2(this.dx, this.dy);

  static const Vec2 zero = Vec2(0, 0);

  final double dx;
  final double dy;

  double get length => math.sqrt(dx * dx + dy * dy);

  bool get isZero => dx == 0 && dy == 0;

  bool get isFinite => dx.isFinite && dy.isFinite;

  Vec2 operator +(Vec2 other) => Vec2(dx + other.dx, dy + other.dy);

  Vec2 operator -(Vec2 other) => Vec2(dx - other.dx, dy - other.dy);

  Vec2 operator -() => Vec2(-dx, -dy);

  @override
  bool operator ==(Object other) =>
      other is Vec2 && other.dx == dx && other.dy == dy;

  @override
  int get hashCode => Object.hash(dx, dy);

  @override
  String toString() => 'Vec2($dx, $dy)';
}

/// 参与仲裁的识别器声明。
class ArenaMember {
  const ArenaMember({
    required this.id,
    this.axis = ArenaAxis.any,
    this.activationSlop = 8,
    this.longPressMs,
  });

  /// 唯一标识；同一竞技场内请勿重复。
  final String id;

  /// 允许参与的轴。`any` 表示横纵都能赢。
  final ArenaAxis axis;

  /// 激活阈值（逻辑像素）。`<= 0`、`NaN`、`infinity` 一律按 1 处理。
  final double activationSlop;

  /// 长按时长；`null` 表示该成员不参与长按竞争。
  final int? longPressMs;

  /// 归一化后的阈值，永不小于 1 且必定有限。
  double get effectiveSlop {
    final double raw = activationSlop;
    if (!raw.isFinite) {
      return 1;
    }
    if (raw <= 0) {
      return 1;
    }
    return raw;
  }

  @override
  String toString() =>
      'ArenaMember($id, axis: ${axis.name}, slop: $effectiveSlop, '
      'longPressMs: $longPressMs)';
}

/// 一次事件处理后的结果（不可变值对象）。
class GestureOutcome {
  const GestureOutcome({
    this.winnerId,
    this.winReason = ArenaWinReason.none,
    this.delta = Vec2.zero,
    this.reverted = Vec2.zero,
    this.claimedByLongPress = false,
    this.isActive = false,
    this.ended = false,
    this.lockedAxis,
  });

  /// 什么都没发生：无赢家、无位移、无回滚。
  static const GestureOutcome none = GestureOutcome();

  /// 本帧属于哪个赢家；未授权时为 null。
  final String? winnerId;

  /// 赢家产生方式。
  final ArenaWinReason winReason;

  /// 本帧应当应用的增量位移。
  final Vec2 delta;

  /// 本帧应当回滚（退回）的累计位移。
  final Vec2 reverted;

  /// 是否由长按超时抢占产生。
  final bool claimedByLongPress;

  /// 本帧是否有赢家在消费位移。
  final bool isActive;

  /// 本段手势是否已结束。
  final bool ended;

  /// 本段已锁定的方向；未锁定时为 null。
  final ArenaAxis? lockedAxis;

  bool get hasDelta => !delta.isZero;

  bool get hasRevert => !reverted.isZero;

  @override
  bool operator ==(Object other) =>
      other is GestureOutcome &&
      other.winnerId == winnerId &&
      other.winReason == winReason &&
      other.delta == delta &&
      other.reverted == reverted &&
      other.claimedByLongPress == claimedByLongPress &&
      other.isActive == isActive &&
      other.ended == ended &&
      other.lockedAxis == lockedAxis;

  @override
  int get hashCode => Object.hash(
        winnerId,
        winReason,
        delta,
        reverted,
        claimedByLongPress,
        isActive,
        ended,
        lockedAxis,
      );

  @override
  String toString() => 'GestureOutcome(winner: $winnerId, reason: ${winReason.name}, '
      'delta: $delta, reverted: $reverted, '
      'claimedByLongPress: $claimedByLongPress, active: $isActive, '
      'ended: $ended, axis: ${lockedAxis?.name})';
}

/// 诊断计数快照（不可变）。
class ArenaStats {
  const ArenaStats({
    this.axisLocks = 0,
    this.longPressCancelled = 0,
    this.rejectedMembers = 0,
    this.stalePointerResets = 0,
    this.ignoredCancels = 0,
    this.secondaryPointers = 0,
    this.orphanUps = 0,
  });

  /// 方向锁定次数（每段最多 1 次）。
  final int axisLocks;

  /// 长按资格被永久撤销的次数。
  final int longPressCancelled;

  /// 因赢家确定而被拒绝的成员次数。
  final int rejectedMembers;

  /// 同一 pointerId 重复 down 导致的旧段重置次数。
  final int stalePointerResets;

  /// 对已结束/不存在段执行 cancel 的次数。
  final int ignoredCancels;

  /// 登记的非赢家指针数量。
  final int secondaryPointers;

  /// 没有对应 down 的 up 次数。
  final int orphanUps;

  ArenaStats copyWith({
    int? axisLocks,
    int? longPressCancelled,
    int? rejectedMembers,
    int? stalePointerResets,
    int? ignoredCancels,
    int? secondaryPointers,
    int? orphanUps,
  }) {
    return ArenaStats(
      axisLocks: axisLocks ?? this.axisLocks,
      longPressCancelled: longPressCancelled ?? this.longPressCancelled,
      rejectedMembers: rejectedMembers ?? this.rejectedMembers,
      stalePointerResets: stalePointerResets ?? this.stalePointerResets,
      ignoredCancels: ignoredCancels ?? this.ignoredCancels,
      secondaryPointers: secondaryPointers ?? this.secondaryPointers,
      orphanUps: orphanUps ?? this.orphanUps,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ArenaStats &&
      other.axisLocks == axisLocks &&
      other.longPressCancelled == longPressCancelled &&
      other.rejectedMembers == rejectedMembers &&
      other.stalePointerResets == stalePointerResets &&
      other.ignoredCancels == ignoredCancels &&
      other.secondaryPointers == secondaryPointers &&
      other.orphanUps == orphanUps;

  @override
  int get hashCode => Object.hash(
        axisLocks,
        longPressCancelled,
        rejectedMembers,
        stalePointerResets,
        ignoredCancels,
        secondaryPointers,
        orphanUps,
      );

  @override
  String toString() => 'ArenaStats(axisLocks: $axisLocks, '
      'longPressCancelled: $longPressCancelled, '
      'rejectedMembers: $rejectedMembers, '
      'stalePointerResets: $stalePointerResets, '
      'ignoredCancels: $ignoredCancels, '
      'secondaryPointers: $secondaryPointers, '
      'orphanUps: $orphanUps)';
}

/// 单指（一段）手势的会话状态。
class _Segment {
  _Segment({
    required this.pointerId,
    required Vec2 start,
    required this.startedAt,
    required this.longPressAlive,
  })  : start = start,
        current = start,
        lockPoint = start,
        outputAnchor = start;

  final int pointerId;
  final Vec2 start;
  final int startedAt;

  /// 仍具备长按资格的成员 id（声明顺序，便于确定性遍历）。
  final List<String> longPressAlive;

  Vec2 current;

  /// 方向锁：只写一次，`_tryLockAxis` 里的守卫保证不再改判。
  ArenaAxis? axis;

  /// 锁轴那一刻的位置快照，用于计算首帧输出（初值等同于起点）。
  Vec2 lockPoint;

  /// 已经吐出去的位移的"锚点"：下一次 delta = current - outputAnchor。
  Vec2 outputAnchor;

  /// 本段累计输出过的位移，回滚时原样返回，一位不差。
  Vec2 applied = Vec2.zero;

  String? winnerId;

  ArenaWinReason win = ArenaWinReason.none;

  bool get hasWinner => winnerId != null;
}

class _Counters {
  int axisLocks = 0;
  int longPressCancelled = 0;
  int rejectedMembers = 0;
  int stalePointerResets = 0;
  int ignoredCancels = 0;
  int secondaryPointers = 0;
  int orphanUps = 0;

  ArenaStats snapshot() => ArenaStats(
        axisLocks: axisLocks,
        longPressCancelled: longPressCancelled,
        rejectedMembers: rejectedMembers,
        stalePointerResets: stalePointerResets,
        ignoredCancels: ignoredCancels,
        secondaryPointers: secondaryPointers,
        orphanUps: orphanUps,
      );
}

/// 手势竞技场：多成员竞争，决胜者唯一。
///
/// 调用顺序约定：`onDown` -> 若干 `onMove` / `tick` -> `onUp` 或 `onCancel`。
/// 时间完全由 `nowMs` 注入，内部不创建任何 Timer，也不读取系统时钟。
class GestureArena {
  GestureArena({
    required List<ArenaMember> members,
    double dominanceRatio = 1.0,
  })  : _members = List<ArenaMember>.unmodifiable(members),
        _dominanceRatio = _normalizeRatio(dominanceRatio),
        _minSlop = _computeMinSlop(members);

  final List<ArenaMember> _members;

  /// 主轴相对次轴的领先倍数要求；1.0 表示纯比较。
  final double _dominanceRatio;

  /// 全场最小阈值：最先被越过，决定锁轴时机。
  final double _minSlop;

  final _Counters _counters = _Counters();

  _Segment? _segment;

  /// 非赢家指针：只登记、不参与计算。
  final List<int> _secondary = <int>[];

  /// 单调化后的时间基准（回拨时只抬高基准，不改写已记录的 startedAt）。
  int _lastNowMs = 0;

  static double _normalizeRatio(double value) {
    if (!value.isFinite) {
      return 1.0;
    }
    if (value <= 0) {
      return 1.0;
    }
    return value;
  }

  static double _computeMinSlop(List<ArenaMember> members) {
    if (members.isEmpty) {
      return double.infinity;
    }
    double min = members.first.effectiveSlop;
    for (int i = 1; i < members.length; i++) {
      final double slop = members[i].effectiveSlop;
      if (slop < min) {
        min = slop;
      }
    }
    return min;
  }

  static Vec2 _sanitize(Vec2 value) {
    final double dx = value.dx.isFinite ? value.dx : 0.0;
    final double dy = value.dy.isFinite ? value.dy : 0.0;
    return Vec2(dx, dy);
  }

  int _now(int nowMs) {
    if (nowMs < _lastNowMs) {
      // 回拨：把基准抬回上一帧，已记录的 startedAt 不动，剩余时长自然保持。
      return _lastNowMs;
    }
    _lastNowMs = nowMs;
    return nowMs;
  }

  List<ArenaMember> get members => _members;

  ArenaStats get stats => _counters.snapshot();

  String? get winnerId => _segment?.winnerId;

  ArenaWinReason get winReason => _segment?.win ?? ArenaWinReason.none;

  ArenaAxis? get lockedAxis => _segment?.axis;

  /// 本段至今累计输出过的位移（回滚量的唯一来源）。
  Vec2 get appliedDelta => _segment?.applied ?? Vec2.zero;

  bool get hasActiveWinner => _segment?.hasWinner ?? false;

  bool get isTracking => _segment != null;

  // ---------------------------------------------------------------- 指针事件

  GestureOutcome onDown({
    required int pointerId,
    required Vec2 position,
    required int nowMs,
  }) {
    if (_members.isEmpty) {
      // 没有任何识别器：整体退化为直通，任何事件都不产生状态。
      return GestureOutcome.none;
    }
    final int t = _now(nowMs);
    final Vec2 pos = _sanitize(position);
    final _Segment? segment = _segment;

    if (segment != null) {
      if (segment.pointerId == pointerId) {
        // 同一 pointerId 的 down 重复到达：旧段作废，按新段重算，基准点复位。
        final Vec2 reverted = segment.applied;
        final String? oldWinner = segment.winnerId;
        final ArenaWinReason oldWin = segment.win;
        final ArenaAxis? oldAxis = segment.axis;
        _segment = null;
        _secondary.clear();
        _counters.stalePointerResets++;
        _startSegment(pointerId, pos, t);
        return GestureOutcome(
          winnerId: oldWinner,
          winReason: oldWin,
          reverted: reverted,
          ended: true,
          lockedAxis: oldAxis,
        );
      }
      if (!_secondary.contains(pointerId)) {
        _secondary.add(pointerId);
        _counters.secondaryPointers++;
      }
      return GestureOutcome.none;
    }

    _startSegment(pointerId, pos, t);
    return GestureOutcome.none;
  }

  GestureOutcome onMove({
    required int pointerId,
    required Vec2 position,
    required int nowMs,
  }) {
    if (_members.isEmpty) {
      return GestureOutcome.none;
    }
    _now(nowMs);
    final _Segment? segment = _segment;
    if (segment == null) {
      return GestureOutcome.none;
    }
    if (segment.pointerId != pointerId) {
      // 次指 move 不参与仲裁，也不产生位移。
      return GestureOutcome.none;
    }

    segment.current = _sanitize(position);
    final Vec2 pos = segment.current;

    if (segment.hasWinner) {
      final Vec2 delta = pos - segment.outputAnchor;
      segment.outputAnchor = pos;
      segment.applied = segment.applied + delta;
      return GestureOutcome(
        winnerId: segment.winnerId,
        winReason: segment.win,
        delta: delta,
        isActive: true,
        lockedAxis: segment.axis,
      );
    }

    final double dx = pos.dx - segment.start.dx;
    final double dy = pos.dy - segment.start.dy;
    final double travel2 = dx * dx + dy * dy;

    _tryLockAxis(segment, dx, dy);
    _revokeLongPress(segment, travel2);

    final ArenaAxis? axis = segment.axis;
    if (axis == null) {
      // 还没过阈值：不授权、不吐位移。
      return GestureOutcome.none;
    }

    final ArenaMember? member = _firstQualified(segment, travel2);
    if (member == null) {
      // 轴已锁，但没有任何成员的阈值被越过：继续等。
      return GestureOutcome.none;
    }

    _grant(segment, member, ArenaWinReason.drag, pos);
    return GestureOutcome(
      winnerId: segment.winnerId,
      winReason: segment.win,
      delta: Vec2.zero,
      isActive: true,
      lockedAxis: segment.axis,
    );
  }

  GestureOutcome onUp({required int pointerId, required int nowMs}) {
    if (_members.isEmpty) {
      return GestureOutcome.none;
    }
    _now(nowMs);
    final _Segment? segment = _segment;
    if (segment == null) {
      _counters.orphanUps++;
      return GestureOutcome.none;
    }
    if (segment.pointerId != pointerId) {
      if (_secondary.remove(pointerId)) {
        return GestureOutcome.none;
      }
      _counters.orphanUps++;
      return GestureOutcome.none;
    }

    final String? winner = segment.winnerId;
    final ArenaWinReason win = segment.win;
    final ArenaAxis? axis = segment.axis;
    // 主指抬起即整段结束：即使还有次指登记，也不升级为新赢家。
    _segment = null;
    _secondary.clear();
    return GestureOutcome(
      winnerId: winner,
      winReason: win,
      ended: true,
      lockedAxis: axis,
    );
  }

  GestureOutcome onCancel({required int pointerId, required int nowMs}) {
    if (_members.isEmpty) {
      return GestureOutcome.none;
    }
    _now(nowMs);
    final _Segment? segment = _segment;
    if (segment == null) {
      _counters.ignoredCancels++;
      return GestureOutcome.none;
    }
    if (segment.pointerId != pointerId) {
      if (_secondary.remove(pointerId)) {
        return GestureOutcome.none;
      }
      _counters.ignoredCancels++;
      return GestureOutcome.none;
    }

    final Vec2 reverted = segment.applied;
    final String? winner = segment.winnerId;
    final ArenaWinReason win = segment.win;
    final ArenaAxis? axis = segment.axis;
    _segment = null;
    _secondary.clear();
    return GestureOutcome(
      winnerId: winner,
      winReason: win,
      reverted: reverted,
      ended: true,
      lockedAxis: axis,
    );
  }

  /// 外部强制收回（例如父级滚动容器需要接管）：语义等同 cancel，但不计 ignoredCancels。
  GestureOutcome forceRelease() {
    if (_members.isEmpty) {
      return GestureOutcome.none;
    }
    final _Segment? segment = _segment;
    if (segment == null) {
      return GestureOutcome.none;
    }
    final Vec2 reverted = segment.applied;
    final String? winner = segment.winnerId;
    final ArenaWinReason win = segment.win;
    final ArenaAxis? axis = segment.axis;
    _segment = null;
    _secondary.clear();
    return GestureOutcome(
      winnerId: winner,
      winReason: win,
      reverted: reverted,
      ended: true,
      lockedAxis: axis,
    );
  }

  /// 按帧推进时间，处理长按超时抢占。
  GestureOutcome tick({required int nowMs}) {
    if (_members.isEmpty) {
      return GestureOutcome.none;
    }
    final int t = _now(nowMs);
    final _Segment? segment = _segment;
    if (segment == null || segment.hasWinner) {
      return GestureOutcome.none;
    }
    if (segment.axis != null) {
      // 方向已锁 -> 长按资格已全部撤销，不可能在这里抢占。
      return GestureOutcome.none;
    }

    final double dx = segment.current.dx - segment.start.dx;
    final double dy = segment.current.dy - segment.start.dy;
    _revokeLongPress(segment, dx * dx + dy * dy);

    ArenaMember? best;
    int bestDeadline = 0;
    for (final ArenaMember member in _members) {
      final int? longPressMs = member.longPressMs;
      if (longPressMs == null) {
        continue;
      }
      if (!segment.longPressAlive.contains(member.id)) {
        continue;
      }
      final int delay = longPressMs < 0 ? 0 : longPressMs;
      final int deadline = segment.startedAt + delay;
      if (t < deadline) {
        continue;
      }
      if (best == null || deadline < bestDeadline) {
        best = member;
        bestDeadline = deadline;
      }
    }

    if (best == null) {
      return GestureOutcome.none;
    }

    // 抢占：已产生的位移一律不应用，锚点落在当前点。
    _grant(segment, best, ArenaWinReason.longPress, segment.current);
    return GestureOutcome(
      winnerId: segment.winnerId,
      winReason: ArenaWinReason.longPress,
      delta: Vec2.zero,
      claimedByLongPress: true,
      isActive: true,
      lockedAxis: segment.axis,
    );
  }

  // ------------------------------------------------------------------ 内部

  void _startSegment(int pointerId, Vec2 start, int startedAt) {
    final List<String> alive = <String>[];
    for (final ArenaMember member in _members) {
      if (member.longPressMs != null) {
        alive.add(member.id);
      }
    }
    _segment = _Segment(
      pointerId: pointerId,
      start: start,
      startedAt: startedAt,
      longPressAlive: alive,
    );
  }

  /// 一次性锁轴；`axis != null` 的守卫保证全程只写一次，绝不改判。
  void _tryLockAxis(_Segment segment, double dx, double dy) {
    if (segment.axis != null) {
      return;
    }
    final double travel2 = dx * dx + dy * dy;
    if (!(travel2 >= _minSlop * _minSlop)) {
      return;
    }
    final double adx = dx.abs();
    final double ady = dy.abs();
    final bool dominantIsX = adx >= ady;
    final double dominant = dominantIsX ? adx : ady;
    final double recessive = dominantIsX ? ady : adx;
    if (dominant < recessive * _dominanceRatio) {
      // 斜向抖动：主轴领先不够，这次不算，等更明确的采样。
      return;
    }
    segment.axis = dominantIsX ? ArenaAxis.horizontal : ArenaAxis.vertical;
    segment.lockPoint = segment.current;
    _counters.axisLocks++;
  }

  /// 位移越过阈值或方向已锁 -> 永久撤销长按资格（不回滚、不恢复）。
  void _revokeLongPress(_Segment segment, double travel2) {
    if (segment.longPressAlive.isEmpty) {
      return;
    }
    final bool axisLocked = segment.axis != null;
    for (final ArenaMember member in _members) {
      if (member.longPressMs == null) {
        continue;
      }
      if (!segment.longPressAlive.contains(member.id)) {
        continue;
      }
      final double slop = member.effectiveSlop;
      final bool tooFar = travel2 >= slop * slop;
      if (tooFar || axisLocked) {
        segment.longPressAlive.remove(member.id);
        _counters.longPressCancelled++;
      }
    }
  }

  /// 声明顺序中第一个"轴兼容且阈值已越过"的成员获胜（并列时靠声明顺序决胜）。
  ArenaMember? _firstQualified(_Segment segment, double travel2) {
    final ArenaAxis? axis = segment.axis;
    if (axis == null) {
      return null;
    }
    for (final ArenaMember member in _members) {
      if (!_compatible(member.axis, axis)) {
        continue;
      }
      final double slop = member.effectiveSlop;
      if (travel2 >= slop * slop) {
        return member;
      }
    }
    return null;
  }

  static bool _compatible(ArenaAxis memberAxis, ArenaAxis locked) {
    if (memberAxis == ArenaAxis.any) {
      return true;
    }
    return memberAxis == locked;
  }

  void _grant(_Segment segment, ArenaMember member, ArenaWinReason reason, Vec2 at) {
    segment.winnerId = member.id;
    segment.win = reason;
    segment.lockPoint = at;
    segment.outputAnchor = at;
    int others = 0;
    for (final ArenaMember other in _members) {
      if (other.id != member.id) {
        others++;
      }
    }
    _counters.rejectedMembers += others;
  }
}
