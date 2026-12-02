// file: lib/core/gesture/gesture_arbiter.dart
//
// 纯 Dart 手势仲裁器：只依赖 dart:math，不 import flutter，可在纯 Dart 环境单测。
//
// 仲裁规则（每条都有对应单测 test/gesture_arbiter_test.dart）：
//  R1 双击窗口：本次 up 距上次 tap 的 up <= doubleTapWindowMs(300ms) 且两次落点距离
//     <= doubleTapSlop(24px) -> doubleTap。单击不立即发出，而是挂一个
//     deadline = up + 300ms 的"待提交 tap"，双击命中时直接把 pending 丢掉（撤销），
//     超时才提交为 tap。全程只比较 tMs，不创建任何 Timer，不做真实等待。
//  R2 方向锁：指针位移首次超过 directionLockSlop(12px) 时按 |dx| >= |dy| 定主轴，
//     锁定后不再改判（后续 move 只更新位移量）。
//  R3 边缘返回：down.x < edgeWidth(24) 且 |dx| > 30 且 |dx| > 2*|dy| -> edgeBack，
//     优先级高于 dragHorizontal。锁轴之后每次 move 仍会复查，保证"优先"而不是"先到先得"。
//  R4 多指：同屏指针数 >= pinchPointerThreshold(2) -> 立刻 pinch，此前的锁轴/拖拽全部作废
//     （意图切换为 pinch，位移基准重置）。
//  R5 cancel：清空全部中间态（含 pending tap、双击链），下一次 down 是干净起点。
//  R6 三连击：doubleTap 命中后进入 chainLockedUntil = up + 300ms，窗口内后续点击被吞掉，
//     因此三连击只产生一次 doubleTap。
import 'dart:math' as math;

/// 最终手势意图。`none` 表示"仲裁器还没有结论"，不是"用户什么都没做"。
enum GestureIntent {
  tap,
  doubleTap,
  longPress,
  dragHorizontal,
  dragVertical,
  pinch,
  edgeBack,
  none,
}

/// 指针阶段。
enum PointerPhase { down, move, up, cancel }

/// 指针位置快照（不可变值对象）。
class PointerSample {
  const PointerSample({required this.x, required this.y, required this.tMs});

  final double x;
  final double y;
  final int tMs;

  double distanceTo(PointerSample other) {
    final double dx = x - other.x;
    final double dy = y - other.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  @override
  String toString() => 'PointerSample($x, $y @${tMs}ms)';
}

/// 喂给仲裁器的一条指针事件样本。
class PointerEventSample {
  const PointerEventSample({
    required this.pointer,
    required this.phase,
    required this.x,
    required this.y,
    required this.tMs,
  });

  const PointerEventSample.down({
    required this.pointer,
    required this.x,
    required this.y,
    required this.tMs,
  }) : phase = PointerPhase.down;

  const PointerEventSample.move({
    required this.pointer,
    required this.x,
    required this.y,
    required this.tMs,
  }) : phase = PointerPhase.move;

  const PointerEventSample.up({
    required this.pointer,
    required this.x,
    required this.y,
    required this.tMs,
  }) : phase = PointerPhase.up;

  const PointerEventSample.cancel({
    required this.pointer,
    required this.x,
    required this.y,
    required this.tMs,
  }) : phase = PointerPhase.cancel;

  final int pointer;
  final PointerPhase phase;
  final double x;
  final double y;
  final int tMs;

  PointerSample get position => PointerSample(x: x, y: y, tMs: tMs);

  @override
  String toString() =>
      'PointerEventSample(#$pointer ${phase.name} $x,$y @${tMs}ms)';
}

/// 阈值集中在一处，便于播放页按业务微调；默认值就是需求里写死的数字。
class GestureArbiterConfig {
  const GestureArbiterConfig({
    this.doubleTapWindowMs = 300,
    this.doubleTapSlop = 24.0,
    this.directionLockSlop = 12.0,
    this.edgeWidth = 24.0,
    this.edgeBackDistance = 30.0,
    this.edgeBackRatio = 2.0,
    this.longPressMs = 500,
    this.pinchPointerThreshold = 2,
  })  : assert(doubleTapWindowMs >= 0),
        assert(doubleTapSlop >= 0),
        assert(directionLockSlop >= 0),
        assert(edgeWidth >= 0),
        assert(edgeBackDistance >= 0),
        assert(edgeBackRatio >= 1),
        assert(longPressMs >= 0),
        assert(pinchPointerThreshold >= 2);

  final int doubleTapWindowMs;
  final double doubleTapSlop;
  final double directionLockSlop;
  final double edgeWidth;
  final double edgeBackDistance;
  final double edgeBackRatio;
  final int longPressMs;
  final int pinchPointerThreshold;
}

/// 注入式时钟：仲裁器所有"延迟"都由外部推进它来触发，绝不自己起 Timer。
class Clock {
  Clock([int startMs = 0]) : _nowMs = startMs;

  int _nowMs;

  int get nowMs => _nowMs;

  void advance(int ms) {
    if (ms < 0) {
      throw ArgumentError.value(ms, 'ms', '时钟不能倒退');
    }
    _nowMs += ms;
  }

  void setTo(int tMs) {
    if (tMs < _nowMs) {
      throw ArgumentError.value(tMs, 'tMs', '时钟不能倒退（now=$_nowMs）');
    }
    _nowMs = tMs;
  }

  @override
  String toString() => 'Clock($nowMs ms)';
}

/// 测试/生产同一个实现，别名只是让测试读起来更直白。
typedef FakeClock = Clock;

/// 一次仲裁输出。客户端拿到 [intent] 做 UI 动作，[confidence] 用于冲突时降级。
class IntentDecision {
  const IntentDecision({
    required this.intent,
    required this.confidence,
    this.dx = 0,
    this.dy = 0,
    this.pointerCount = 0,
    this.tMs = 0,
    this.reason = '',
  });

  /// 什么都不判定（例如"tap 还在延迟窗口里，不许动 UI"）。
  static const IntentDecision none =
      IntentDecision(intent: GestureIntent.none, confidence: 0);

  final GestureIntent intent;
  final double confidence;

  /// 相对 down 点的累计位移。
  final double dx;
  final double dy;
  final int pointerCount;
  final int tMs;
  final String reason;

  bool get isNone => intent == GestureIntent.none;

  bool get isTerminal =>
      intent == GestureIntent.dragHorizontal ||
      intent == GestureIntent.dragVertical ||
      intent == GestureIntent.pinch ||
      intent == GestureIntent.edgeBack ||
      intent == GestureIntent.longPress ||
      intent == GestureIntent.doubleTap;

  @override
  String toString() => 'IntentDecision(${intent.name}, conf='
      '${confidence.toStringAsFixed(2)}, d=($dx, $dy), ptr=$pointerCount, '
      't=${tMs}ms${reason.isEmpty ? '' : ', $reason'})';
}

enum _Axis { horizontal, vertical }

class _Track {
  _Track({
    required this.downX,
    required this.downY,
    required this.downTMs,
    required this.x,
    required this.y,
  });

  final double downX;
  final double downY;
  final int downTMs;
  double x;
  double y;

  double get dx => x - downX;
  double get dy => y - downY;

  double get distance {
    final double ddx = dx;
    final double ddy = dy;
    return math.sqrt(ddx * ddx + ddy * ddy);
  }
}

class _PendingTap {
  _PendingTap({required this.deadlineMs});

  /// 到点即提交为 tap；双击命中则整个对象被丢弃 = 撤销。
  final int deadlineMs;
}

/// 状态机本体：纯同步、无 Timer、无 Future，输入样本 / 时间推进，输出决策列表。
class _GestureCore {
  _GestureCore(this.config);

  final GestureArbiterConfig config;

  final Map<int, _Track> _tracks = <int, _Track>{};
  GestureIntent _intent = GestureIntent.none;
  _Axis? _axis;
  bool _locked = false;
  bool _terminal = false;
  bool _edgeArmed = false;
  bool _longPressFired = false;
  bool _pinchActive = false;
  _PendingTap? _pendingTap;
  int? _lastTapUpMs;
  PointerSample? _lastTapUpPoint;
  int _chainLockedUntilMs = -1;
  bool _tapsSuppressed = false;

  /// 时间推进：只有这里会产生"到期"决策（tap 提交 / longPress）。
  List<IntentDecision> advanceTo(int nowMs) {
    final List<IntentDecision> out = <IntentDecision>[];

    final _PendingTap? pending = _pendingTap;
    if (pending != null && nowMs >= pending.deadlineMs) {
      // R1：过了双击窗口还没被撤销 -> 正式提交单次 tap
      _pendingTap = null;
      _lastTapUpMs = null;
      _lastTapUpPoint = null;
      _intent = GestureIntent.tap;
      out.add(IntentDecision(
        intent: GestureIntent.tap,
        confidence: 0.95,
        tMs: pending.deadlineMs,
        reason: '单次 tap 延迟 ${config.doubleTapWindowMs}ms 后提交（未被双击撤销）',
      ));
    }

    if (_tracks.length == 1 && !_locked && !_terminal && !_longPressFired) {
      final _Track track = _tracks.values.first;
      final int held = nowMs - track.downTMs;
      if (held >= config.longPressMs &&
          track.distance <= config.directionLockSlop) {
        _longPressFired = true;
        _terminal = true;
        _intent = GestureIntent.longPress;
        out.add(IntentDecision(
          intent: GestureIntent.longPress,
          confidence: 0.85,
          tMs: nowMs,
          pointerCount: 1,
          reason: '按住 $held ms 且位移未超过 ${config.directionLockSlop}px',
        ));
      }
    }
    return out;
  }

  List<IntentDecision> feed(PointerEventSample sample) {
    final List<IntentDecision> out = <IntentDecision>[];
    out.addAll(advanceTo(sample.tMs));
    if (sample.phase == PointerPhase.down) {
      _onDown(sample, out);
    } else if (sample.phase == PointerPhase.move) {
      _onMove(sample, out);
    } else if (sample.phase == PointerPhase.up) {
      _onUp(sample, out);
    } else {
      _onCancel(sample, out);
    }
    return out;
  }

  void resetAll() {
    _resetPerGesture();
    _pendingTap = null;
    _lastTapUpMs = null;
    _lastTapUpPoint = null;
    _chainLockedUntilMs = -1;
    _intent = GestureIntent.none;
  }

  void _resetPerGesture() {
    _tracks.clear();
    _locked = false;
    _axis = null;
    _terminal = false;
    _edgeArmed = false;
    _longPressFired = false;
    _pinchActive = false;
    _tapsSuppressed = false;
  }

  void _onDown(PointerEventSample s, List<IntentDecision> out) {
    _tracks[s.pointer] = _Track(
      downX: s.x,
      downY: s.y,
      downTMs: s.tMs,
      x: s.x,
      y: s.y,
    );

    if (_tracks.length >= config.pinchPointerThreshold) {
      // R4：多指插入，主轴拖拽立即作废
      _pinchActive = true;
      _locked = false;
      _axis = null;
      _terminal = true;
      _edgeArmed = false;
      _intent = GestureIntent.pinch;
      out.add(IntentDecision(
        intent: GestureIntent.pinch,
        confidence: 0.95,
        tMs: s.tMs,
        pointerCount: _tracks.length,
        reason: '同屏 ${_tracks.length} 指，作废此前主轴拖拽',
      ));
      return;
    }

    // 单指新起点
    _intent = GestureIntent.none;
    _locked = false;
    _axis = null;
    _terminal = false;
    _longPressFired = false;
    _pinchActive = false;
    _edgeArmed = s.x < config.edgeWidth;
    _tapsSuppressed = s.tMs < _chainLockedUntilMs;
  }

  void _onMove(PointerEventSample s, List<IntentDecision> out) {
    final _Track? track = _tracks[s.pointer];
    if (track == null) {
      return;
    }
    track.x = s.x;
    track.y = s.y;

    if (_pinchActive) {
      out.add(_pinchDecision(s.tMs, _tracks.length));
      return;
    }

    final double dx = track.dx;
    final double dy = track.dy;
    final double adx = dx.abs();
    final double ady = dy.abs();

    if (_terminal) {
      if (_intent == GestureIntent.dragHorizontal ||
          _intent == GestureIntent.dragVertical) {
        // R3 后半段：锁轴之后仍允许升级为 edgeBack，保证"边缘返回优先"
        if (_intent == GestureIntent.dragHorizontal &&
            _edgeArmed &&
            adx > config.edgeBackDistance &&
            adx > config.edgeBackRatio * ady) {
          _intent = GestureIntent.edgeBack;
          out.add(_edgeBackDecision(s.tMs, dx, dy, '锁轴后满足边缘条件，升级为 edgeBack'));
          return;
        }
        out.add(_dragDecision(s.tMs, dx, dy));
      }
      return;
    }

    if (!_locked) {
      if (track.distance <= config.directionLockSlop) {
        return; // 还在抖动区，不下结论
      }
      // R2：只锁一次
      _axis = adx >= ady ? _Axis.horizontal : _Axis.vertical;
      _locked = true;
    }

    if (_edgeArmed &&
        adx > config.edgeBackDistance &&
        adx > config.edgeBackRatio * ady) {
      _terminal = true;
      _intent = GestureIntent.edgeBack;
      out.add(_edgeBackDecision(s.tMs, dx, dy, 'down 落在边缘区，水平位移超阈值'));
      return;
    }

    _terminal = true;
    _intent = _axis == _Axis.horizontal
        ? GestureIntent.dragHorizontal
        : GestureIntent.dragVertical;
    out.add(_dragDecision(s.tMs, dx, dy));
  }

  void _onUp(PointerEventSample s, List<IntentDecision> out) {
    final _Track? track = _tracks.remove(s.pointer);
    if (track == null) {
      return;
    }

    if (_pinchActive) {
      out.add(_pinchDecision(s.tMs, _tracks.length + 1));
      if (_tracks.isEmpty) {
        _resetPerGesture();
      }
      return;
    }

    if (_terminal) {
      out.add(_finalDecision(s.tMs, s.x - track.downX, s.y - track.downY));
      _resetPerGesture();
      return;
    }

    final double dx = s.x - track.downX;
    final double dy = s.y - track.downY;
    final double distance = math.sqrt(dx * dx + dy * dy);

    if (distance > config.directionLockSlop) {
      // 只有一次 move 就抬手，_onMove 的锁轴分支可能没跑到，这里补判
      final bool edgeHit = _edgeArmed &&
          dx.abs() > config.edgeBackDistance &&
          dx.abs() > config.edgeBackRatio * dy.abs();
      if (edgeHit) {
        _intent = GestureIntent.edgeBack;
      } else {
        _intent = dx.abs() >= dy.abs()
            ? GestureIntent.dragHorizontal
            : GestureIntent.dragVertical;
      }
      out.add(_finalDecision(s.tMs, dx, dy));
      _resetPerGesture();
      return;
    }

    if (_tapsSuppressed) {
      // R6：双击链窗口内的后续点击直接吞掉，避免"三连击出两次 doubleTap"
      _tapsSuppressed = false;
      _intent = GestureIntent.none;
      out.add(IntentDecision(
        intent: GestureIntent.none,
        confidence: 0,
        tMs: s.tMs,
        reason: '双击链窗口内被吞掉的点击',
      ));
      _resetPerGesture();
      return;
    }

    final PointerSample point = PointerSample(x: s.x, y: s.y, tMs: s.tMs);
    final int? lastUp = _lastTapUpMs;
    final bool inWindow = lastUp != null &&
        (s.tMs - lastUp) >= 0 &&
        (s.tMs - lastUp) <= config.doubleTapWindowMs;
    final bool near = _lastTapUpPoint != null &&
        point.distanceTo(_lastTapUpPoint!) <= config.doubleTapSlop;

    if (inWindow && near) {
      // R1：命中双击 -> 撤销那个还没提交的 tap
      _pendingTap = null;
      _lastTapUpMs = null;
      _lastTapUpPoint = null;
      _chainLockedUntilMs = s.tMs + config.doubleTapWindowMs;
      _intent = GestureIntent.doubleTap;
      out.add(IntentDecision(
        intent: GestureIntent.doubleTap,
        confidence: 0.9,
        tMs: s.tMs,
        pointerCount: 1,
        reason: '双击命中，撤销延迟中的单次 tap',
      ));
      _resetPerGesture();
      return;
    }

    // 未命中双击：说明这是一个新的点击链。上一颗 tap 既然拼不成双击，就先把它结掉，
    // 否则会被后续 pending 覆盖掉（两次快速但落点很远 -> 两个 tap，不是零个）。
    final _PendingTap? stale = _pendingTap;
    if (stale != null) {
      _pendingTap = null;
      _intent = GestureIntent.tap;
      out.add(IntentDecision(
        intent: GestureIntent.tap,
        confidence: 0.95,
        tMs: s.tMs,
        pointerCount: 0,
        reason: '与上一颗 tap 拼不成双击，提前结算上一颗',
      ));
    }

    // 挂起新的 tap，等时钟推过窗口才提交
    _lastTapUpMs = s.tMs;
    _lastTapUpPoint = point;
    _pendingTap = _PendingTap(
      deadlineMs: s.tMs + config.doubleTapWindowMs,
    );
    _intent = GestureIntent.none;
    out.add(IntentDecision(
      intent: GestureIntent.none,
      confidence: 0,
      tMs: s.tMs,
      reason: 'tap 挂起待提交（deadline=${s.tMs + config.doubleTapWindowMs}ms，可被双击撤销）',
    ));
    _resetPerGesture();
  }

  void _onCancel(PointerEventSample s, List<IntentDecision> out) {
    // R5：cancel 之后必须 100% 干净，连双击链一起清
    resetAll();
    out.add(IntentDecision(
      intent: GestureIntent.none,
      confidence: 0,
      tMs: s.tMs,
      reason: 'cancel：清空全部中间态',
    ));
  }

  IntentDecision _pinchDecision(int tMs, int pointerCount) => IntentDecision(
        intent: GestureIntent.pinch,
        confidence: 0.95,
        tMs: tMs,
        pointerCount: pointerCount,
        reason: '多指缩放',
      );

  IntentDecision _edgeBackDecision(int tMs, double dx, double dy, String why) =>
      IntentDecision(
        intent: GestureIntent.edgeBack,
        confidence: 0.9,
        dx: dx,
        dy: dy,
        pointerCount: 1,
        tMs: tMs,
        reason: why,
      );

  IntentDecision _dragDecision(int tMs, double dx, double dy) => IntentDecision(
        intent: _intent,
        confidence: 0.8,
        dx: dx,
        dy: dy,
        pointerCount: 1,
        tMs: tMs,
        reason: _intent == GestureIntent.dragHorizontal ? '主轴=水平' : '主轴=垂直',
      );

  IntentDecision _finalDecision(int tMs, double dx, double dy) {
    if (_intent == GestureIntent.edgeBack) {
      return _edgeBackDecision(tMs, dx, dy, '抬手，最终意图 edgeBack');
    }
    if (_intent == GestureIntent.longPress) {
      return IntentDecision(
        intent: GestureIntent.longPress,
        confidence: 0.85,
        dx: dx,
        dy: dy,
        pointerCount: 1,
        tMs: tMs,
        reason: '抬手，最终意图 longPress',
      );
    }
    return _dragDecision(tMs, dx, dy);
  }
}

/// 对外门面：流式用法（accept + tick）与纯函数用法（decide）共用同一份状态机。
class GestureArbiter {
  GestureArbiter({GestureArbiterConfig? config, Clock? clock})
      : this._(config ?? const GestureArbiterConfig(), clock ?? Clock());

  GestureArbiter._(this.config, this.clock) : _core = _GestureCore(config);

  final GestureArbiterConfig config;
  final Clock clock;
  final _GestureCore _core;
  final List<IntentDecision> _log = <IntentDecision>[];
  IntentDecision _current = IntentDecision.none;

  /// 当前唯一有效意图（客户端只认这个，别自己再判一次）。
  IntentDecision get current => _current;

  /// 历史决策，含被 pinch 作废的中间态，仅用于调试与断言。
  List<IntentDecision> get log => List<IntentDecision>.unmodifiable(_log);

  int get nowMs => clock.nowMs;

  int countOf(GestureIntent intent) =>
      _log.where((IntentDecision d) => d.intent == intent).length;

  IntentDecision accept(PointerEventSample sample) {
    _record(_core.feed(sample));
    return _current;
  }

  IntentDecision down(int pointer, double x, double y) => accept(
        PointerEventSample.down(
          pointer: pointer,
          x: x,
          y: y,
          tMs: clock.nowMs,
        ),
      );

  IntentDecision move(int pointer, double x, double y) => accept(
        PointerEventSample.move(
          pointer: pointer,
          x: x,
          y: y,
          tMs: clock.nowMs,
        ),
      );

  IntentDecision up(int pointer, double x, double y) => accept(
        PointerEventSample.up(
          pointer: pointer,
          x: x,
          y: y,
          tMs: clock.nowMs,
        ),
      );

  IntentDecision cancel(int pointer, double x, double y) => accept(
        PointerEventSample.cancel(
          pointer: pointer,
          x: x,
          y: y,
          tMs: clock.nowMs,
        ),
      );

  /// 推进注入时钟到 [tMs] 并结算到期决策（单击提交 / 长按）。
  List<IntentDecision> advanceTo(int tMs) {
    clock.setTo(tMs);
    final List<IntentDecision> emitted = _core.advanceTo(tMs);
    _record(emitted);
    return emitted;
  }

  List<IntentDecision> tick(int deltaMs) => advanceTo(clock.nowMs + deltaMs);

  /// 只结算当前时刻，不推进。
  List<IntentDecision> drain() => advanceTo(clock.nowMs);

  /// 把双击窗口整体推完，返回值是最终意图。
  IntentDecision flush() {
    tick(config.doubleTapWindowMs + 1);
    return _current;
  }

  void reset() {
    _core.resetAll();
    _current = IntentDecision.none;
  }

  /// 纯函数入口：把样本序列当成一次完整录制回放，返回唯一最终意图。
  /// 结尾会自动把时钟推过双击窗口（相当于"录制结束后等 300ms"），否则单击永远处于待提交态。
  IntentDecision decide(
    List<PointerEventSample> samples, {
    bool flushPending = true,
  }) {
    final List<IntentDecision> decisions =
        decideAll(samples, flushPending: flushPending);
    for (int i = decisions.length - 1; i >= 0; i--) {
      if (!decisions[i].isNone) {
        return decisions[i];
      }
    }
    return IntentDecision.none;
  }

  /// 纯函数入口（完整决策日志）。使用独立状态机，不影响当前实例。
  List<IntentDecision> decideAll(
    List<PointerEventSample> samples, {
    bool flushPending = true,
  }) {
    final _GestureCore core = _GestureCore(config);
    final List<IntentDecision> log = <IntentDecision>[];
    for (final PointerEventSample s in samples) {
      log.addAll(core.feed(s));
    }
    if (flushPending) {
      final int lastT = samples.isEmpty ? 0 : samples.last.tMs;
      log.addAll(core.advanceTo(lastT + config.doubleTapWindowMs + 1));
    }
    return List<IntentDecision>.unmodifiable(log);
  }

  void _record(List<IntentDecision> emitted) {
    if (emitted.isEmpty) {
      return;
    }
    _log.addAll(emitted);
    _current = emitted.last;
  }
}
