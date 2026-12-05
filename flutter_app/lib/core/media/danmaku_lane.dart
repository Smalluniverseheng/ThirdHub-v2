// file: lib/core/media/danmaku_lane.dart
//
// 弹幕轨道分配与碰撞避让：纯 Dart，无 Flutter / dart:io 依赖，无隐藏时钟。
// 核心主张：轨道不是"当前帧有没有空位"，而是"下一条最早能在何时进入"。
//
// 对外 API（不可变值对象 + 纯调度器）：
//   DanmakuLaneConfig  轨道与调度参数
//   DanmakuInput       输入弹幕
//   DanmakuPlacement   输出结论（轨道 / 真正出现时刻 / 丢弃原因）
//   DanmakuStats       累计统计（恒等式可自检）
//   DanmakuSchedule    单次调度的完整结果
//   DanmakuLaneSolver  有状态调度器（seekTo 处理时间回拨 / 前进）

import 'dart:math' as math;

/// 默认滚动速度（像素/秒），速度非法时回落到此值。
const double kDanmakuDefaultSpeed = 120.0;

/// 时间上界（约 14 万年），防止 1e300 之类的输入把 int 撑爆。
const int kDanmakuMaxMs = 1 << 52;

/// 单条弹幕的处理结果。
enum DanmakuStatus {
  /// 已获得轨道，[DanmakuPlacement.appearMs] 即上屏时刻。
  placed,

  /// 轨道暂时排不上，已进入等待队列，[DanmakuPlacement.pendingUntilMs] 为最早可上屏时刻。
  pending,

  /// 不会上屏，原因见 [DanmakuPlacement.reason]。
  dropped,
}

/// 丢弃原因；[none] 只用于 placed / pending。
enum DanmakuDropReason {
  none,
  noLane,
  badWidth,
  waited,
  queueFull,
  duplicate,
}

double _positiveOr(double value, double fallback) {
  if (!value.isFinite || value <= 0.0) return fallback;
  return value;
}

/// 时间净化：负数按 0，NaN / 非有限值按 0，超过上界按上界。
int _toMs(double value) {
  if (value.isNaN) return 0;
  if (value >= kDanmakuMaxMs.toDouble()) return kDanmakuMaxMs;
  if (value <= 0.0) return 0;
  return value.round();
}

int _nonNegative(int value) => value < 0 ? 0 : value;

/// 轨道与调度参数，全部为不可变值。
class DanmakuLaneConfig {
  const DanmakuLaneConfig({
    this.laneCount = 8,
    this.laneHeight = 24.0,
    this.fontSize = 16.0,
    this.viewportWidth = 1280.0,
    this.defaultSpeed = kDanmakuDefaultSpeed,
    this.waitBudgetMs = 3000,
    this.maxPendingQueued = 64,
    this.duplicateWindowMs = 0,
  });

  /// 轨道条数；<= 0 时全部弹幕标 droppedNoLane（不抛异常）。
  final int laneCount;

  /// 单条轨道高度（像素）。
  final double laneHeight;

  /// 字号（像素），用于判定轨道高度是否被挤压。
  final double fontSize;

  /// 视口宽度（像素），只用于计算离场时刻，不参与追尾判定。
  final double viewportWidth;

  /// 速度非法时的回落值。
  final double defaultSpeed;

  /// 排队预算：从进入时刻起算，超过即 droppedWaited。
  final int waitBudgetMs;

  /// 等待队列上限，超出即 droppedQueueFull。
  final int maxPendingQueued;

  /// 同文本压制窗口；0 = 关闭。
  final int duplicateWindowMs;

  double get _minLaneHeight => _positiveOr(fontSize, 16.0) * 1.2;

  /// 轨道高度是否被字号撑开（规则 10：不静默变形）。
  bool get laneHeightExpanded => !(laneHeight >= _minLaneHeight);

  /// 实际生效的轨道高度。
  double get effectiveLaneHeight {
    final double minHeight = _minLaneHeight;
    return laneHeight >= minHeight ? laneHeight : minHeight;
  }
}

/// 输入弹幕。全部字段由调用方给出，不读任何全局时钟。
class DanmakuInput {
  const DanmakuInput({
    required this.text,
    required this.enterMs,
    required this.width,
    this.speed = kDanmakuDefaultSpeed,
    this.deferrable = false,
  });

  /// 原文，密度压制按原文比较（不裁剪）。
  final String text;

  /// 期望进入时刻（毫秒），负数按 0 处理。
  final int enterMs;

  /// 文本渲染宽度（像素）。
  final double width;

  /// 滚动速度（像素/秒）。
  final double speed;

  /// 是否允许无限期延后：true 时忽略排队预算，只受队列上限约束。
  final bool deferrable;
}

/// 单条弹幕的调度结论（不可变）。
class DanmakuPlacement {
  const DanmakuPlacement({
    required this.seq,
    required this.text,
    required this.enterMs,
    required this.status,
    required this.lane,
    required this.appearMs,
    required this.exitMs,
    required this.pendingUntilMs,
    required this.reason,
  });

  /// 输入顺序号（同刻排序的二级键）。
  final int seq;
  final String text;

  /// 净化后的进入时刻（负数已按 0）。
  final int enterMs;
  final DanmakuStatus status;

  /// 轨道索引；未上屏为 -1。
  final int lane;

  /// 真正上屏时刻；未上屏为 -1。
  final int appearMs;

  /// 完全离开视口的时刻；未上屏为 -1。
  final int exitMs;

  /// 排队时最早可上屏的时刻；非 pending 为 -1。
  final int pendingUntilMs;

  /// 丢弃原因；非 dropped 为 none。
  final DanmakuDropReason reason;

  bool get isPlaced => status == DanmakuStatus.placed;

  @override
  String toString() {
    final String statusText = switch (status) {
      DanmakuStatus.placed => 'placed(lane=$lane, at=$appearMs)',
      DanmakuStatus.pending => 'pending(until=$pendingUntilMs)',
      DanmakuStatus.dropped => 'dropped(${reason.name})',
    };
    return 'DanmakuPlacement#$seq "$text" enter=$enterMs $statusText';
  }
}

/// 累计统计，恒等式见 [identityHolds]。
class DanmakuStats {
  const DanmakuStats({
    required this.total,
    required this.placed,
    required this.pending,
    required this.droppedNoLane,
    required this.droppedBadWidth,
    required this.droppedWaited,
    required this.droppedQueueFull,
    required this.droppedDuplicate,
    required this.overlappedLanes,
  });

  final int total;
  final int placed;
  final int pending;
  final int droppedNoLane;
  final int droppedBadWidth;
  final int droppedWaited;
  final int droppedQueueFull;
  final int droppedDuplicate;

  /// 轨道高度被撑开的次数（每次调度至多计一次，不静默变形）。
  final int overlappedLanes;

  int get droppedTotal =>
      droppedNoLane +
      droppedBadWidth +
      droppedWaited +
      droppedQueueFull +
      droppedDuplicate;

  /// 规则 6 / 12①：total == placed + pending + 各类 dropped。
  bool get identityHolds => total == placed + pending + droppedTotal;

  @override
  String toString() =>
      'DanmakuStats(total=$total, placed=$placed, pending=$pending, '
      'noLane=$droppedNoLane, badWidth=$droppedBadWidth, waited=$droppedWaited, '
      'queueFull=$droppedQueueFull, duplicate=$droppedDuplicate)';
}

/// 单次调度的完整结果。
class DanmakuSchedule {
  DanmakuSchedule({
    required List<DanmakuPlacement> placements,
    required List<DanmakuPlacement> deferredPlacements,
    required this.stats,
    required List<int> laneFreeAtMs,
    required List<int> laneUseCount,
  })  : placements = List<DanmakuPlacement>.unmodifiable(placements),
        deferredPlacements =
            List<DanmakuPlacement>.unmodifiable(deferredPlacements),
        laneFreeAtMs = List<int>.unmodifiable(laneFreeAtMs),
        laneUseCount = List<int>.unmodifiable(laneUseCount);

  /// 与本次入参一一对应（同序）。
  final List<DanmakuPlacement> placements;

  /// 历史等待队列中在本次被真正上屏的弹幕（迟到者）。
  final List<DanmakuPlacement> deferredPlacements;

  final DanmakuStats stats;

  /// 每条轨道的腾空时刻（绝对毫秒）。
  final List<int> laneFreeAtMs;

  /// 每条轨道累计承载条数，求和恒等于 stats.placed。
  final List<int> laneUseCount;
}

class _PlacedRecord {
  const _PlacedRecord({
    required this.lane,
    required this.appearMs,
    required this.width,
    required this.speed,
    required this.seq,
  });

  final int lane;
  final int appearMs;
  final double width;
  final double speed;
  final int seq;
}

class _PendingItem {
  const _PendingItem({
    required this.seq,
    required this.text,
    required this.enterMs,
    required this.width,
    required this.speed,
    required this.deferrable,
  });

  final int seq;
  final String text;
  final int enterMs;
  final double width;
  final double speed;
  final bool deferrable;
}

/// 纯 Dart 调度器。同一串入参在同样调用序列下结果完全确定。
class DanmakuLaneSolver {
  DanmakuLaneSolver([this.config = const DanmakuLaneConfig()])
      : _laneCount = config.laneCount > 0 ? config.laneCount : 0,
        _defaultSpeed = _positiveOr(config.defaultSpeed, kDanmakuDefaultSpeed),
        _waitBudgetMs = config.waitBudgetMs < 0 ? 0 : config.waitBudgetMs,
        _maxPending =
            config.maxPendingQueued < 0 ? 0 : config.maxPendingQueued,
        _duplicateWindowMs =
            config.duplicateWindowMs < 0 ? 0 : config.duplicateWindowMs,
        _viewportWidth = _positiveOr(config.viewportWidth, 1280.0),
        _noUsableLanes = config.laneCount <= 0 || !(config.laneHeight > 0.0) {
    for (int i = 0; i < _laneCount; i++) {
      _freeAtMs.add(0);
      _useCount.add(0);
      _anchorEnterMs.add(_noAnchor);
      _anchorWidth.add(0.0);
      _anchorSpeed.add(0.0);
    }
  }

  static const int _noAnchor = -1;

  final DanmakuLaneConfig config;
  final int _laneCount;
  final double _defaultSpeed;
  final int _waitBudgetMs;
  final int _maxPending;
  final int _duplicateWindowMs;
  final double _viewportWidth;

  /// laneCount <= 0 或 laneHeight <= 0（含 NaN）时，没有任何可用轨道。
  final bool _noUsableLanes;

  /// 每条轨道"新弹幕最早能与之不追尾共存"的绝对时刻。
  final List<int> _freeAtMs = <int>[];

  /// 每条轨道最近一条已放置弹幕的锚点（用于规则 3 闭式解）。
  final List<int> _anchorEnterMs = <int>[];
  final List<double> _anchorWidth = <double>[];
  final List<double> _anchorSpeed = <double>[];

  final List<int> _useCount = <int>[];
  final List<_PlacedRecord> _history = <_PlacedRecord>[];
  final List<_PendingItem> _pending = <_PendingItem>[];
  final Map<String, int> _lastAcceptedMs = <String, int>{};

  int _lastNowMs = 0;
  int _seqCounter = 0;

  int _total = 0;
  int _placedCount = 0;
  int _droppedNoLane = 0;
  int _droppedBadWidth = 0;
  int _droppedWaited = 0;
  int _droppedQueueFull = 0;
  int _droppedDuplicate = 0;
  int _overlappedLanes = 0;

  int get laneCount => _laneCount;

  List<int> get laneFreeAtMs => List<int>.unmodifiable(_freeAtMs);

  List<int> get laneUseCount => List<int>.unmodifiable(_useCount);

  int get pendingCount => _pending.length;

  DanmakuStats get stats => DanmakuStats(
        total: _total,
        placed: _placedCount,
        pending: _pending.length,
        droppedNoLane: _droppedNoLane,
        droppedBadWidth: _droppedBadWidth,
        droppedWaited: _droppedWaited,
        droppedQueueFull: _droppedQueueFull,
        droppedDuplicate: _droppedDuplicate,
        overlappedLanes: _overlappedLanes,
      );

  /// 规则 3 的闭式解，独立可测。
  ///
  /// 不追尾的最小时间差按两段取大：`gap = max(w0/v0, w1/v1)`；
  /// 后车更快时追加追赶补偿 `(w1/v1)*(v1-v0)/v0`，否则快车必追尾慢车。
  static int earliestEntryMs({
    required int lastEnterMs,
    required double lastWidth,
    required double lastSpeed,
    required double width,
    required double speed,
  }) {
    final double v0 = _positiveOr(lastSpeed, kDanmakuDefaultSpeed);
    final double v1 = _positiveOr(speed, kDanmakuDefaultSpeed);
    final double w0 = _positiveOr(lastWidth, 0.0);
    final double w1 = _positiveOr(width, 0.0);

    final double ownSeconds = w0 / v0;
    final double candidateSeconds = w1 / v1;
    final double gapSeconds =
        ownSeconds > candidateSeconds ? ownSeconds : candidateSeconds;

    double resultMs = lastEnterMs + gapSeconds * 1000.0;
    if (v1 > v0) {
      resultMs += candidateSeconds * ((v1 - v0) / v0) * 1000.0;
    }
    if (!resultMs.isFinite) return _nonNegative(lastEnterMs);
    return _toMs(resultMs);
  }

  /// 时间回拨 / 前跳的统一入口。
  ///
  /// 回拨（ms < lastNowMs）：所有轨道失效化——freeAtMs 夹到 <= ms，锚点清空，
  /// 未来记录从校验历史中截断，但**不清空整条轨道**，避免跳转后一屏同时涌上同一轨。
  /// 前跳：占用状态原样保留（绝对时钟下"就地推进"无需改写 freeAtMs）。
  void seekTo(int ms) {
    _moveClockTo(_nonNegative(ms));
  }

  /// 调度一批弹幕。[nowMs] 是当前播放时刻，负数按 0。
  DanmakuSchedule schedule(List<DanmakuInput> stream, int nowMs) {
    final int now = _nonNegative(nowMs);
    _moveClockTo(now);

    if (config.laneHeightExpanded && _laneCount > 0) {
      _overlappedLanes += 1;
    }

    final List<DanmakuPlacement> deferred = _drainPending(now);
    final List<DanmakuPlacement> out = <DanmakuPlacement>[];
    for (int i = 0; i < stream.length; i++) {
      final int seq = _seqCounter;
      _seqCounter += 1;
      out.add(_accept(stream[i], seq, now));
    }

    return DanmakuSchedule(
      placements: out,
      deferredPlacements: deferred,
      stats: stats,
      laneFreeAtMs: _freeAtMs,
      laneUseCount: _useCount,
    );
  }

  /// 规则 12③：遍历所有已放置弹幕，逐对校验同轨间距 >= 规则 3 的 gap。
  bool verifyNoTailgating() {
    final Map<int, List<_PlacedRecord>> byLane = <int, List<_PlacedRecord>>{};
    for (final _PlacedRecord record in _history) {
      byLane.putIfAbsent(record.lane, () => <_PlacedRecord>[]).add(record);
    }
    for (final List<_PlacedRecord> lane in byLane.values) {
      lane.sort((_PlacedRecord a, _PlacedRecord b) {
        final int byTime = a.appearMs.compareTo(b.appearMs);
        return byTime != 0 ? byTime : a.seq.compareTo(b.seq);
      });
      for (int i = 1; i < lane.length; i++) {
        final _PlacedRecord previous = lane[i - 1];
        final _PlacedRecord current = lane[i];
        final int minGap = earliestEntryMs(
              lastEnterMs: previous.appearMs,
              lastWidth: previous.width,
              lastSpeed: previous.speed,
              width: current.width,
              speed: current.speed,
            ) -
            previous.appearMs;
        if (current.appearMs - previous.appearMs < minGap) return false;
      }
    }
    return true;
  }

  void _moveClockTo(int ms) {
    final int previous = _lastNowMs;
    if (ms < previous) _applyRewind(ms);
    _lastNowMs = ms;
  }

  void _applyRewind(int ms) {
    for (int i = 0; i < _laneCount; i++) {
      if (_freeAtMs[i] > ms) _freeAtMs[i] = ms;
      if (_freeAtMs[i] < 0) _freeAtMs[i] = 0;
      if (_anchorEnterMs[i] > ms) {
        _anchorEnterMs[i] = _noAnchor;
        _anchorWidth[i] = 0.0;
        _anchorSpeed[i] = 0.0;
      }
    }
    _history.removeWhere((_PlacedRecord r) => r.appearMs > ms);
  }

  List<DanmakuPlacement> _drainPending(int nowMs) {
    final List<DanmakuPlacement> resolved = <DanmakuPlacement>[];
    if (_pending.isEmpty) return resolved;

    final List<_PendingItem> queue = List<_PendingItem>.of(_pending);
    _pending.clear();
    for (final _PendingItem item in queue) {
      final DanmakuPlacement result = _attemptPlace(
        seq: item.seq,
        text: item.text,
        enterMs: item.enterMs,
        width: item.width,
        speed: item.speed,
        deferrable: item.deferrable,
        nowMs: nowMs,
      );
      if (result.status == DanmakuStatus.placed) resolved.add(result);
    }
    _pending.sort(_comparePending);
    return resolved;
  }

  DanmakuPlacement _accept(DanmakuInput raw, int seq, int nowMs) {
    _total += 1;
    final int enterMs = _nonNegative(raw.enterMs);

    if (_noUsableLanes) {
      return _drop(seq, raw.text, enterMs, DanmakuDropReason.noLane);
    }

    final double width = raw.width;
    if (!width.isFinite || width <= 0.0) {
      return _drop(seq, raw.text, enterMs, DanmakuDropReason.badWidth);
    }

    final double speed = _positiveOr(raw.speed, _defaultSpeed);

    if (_duplicateWindowMs > 0) {
      final int? previousMs = _lastAcceptedMs[raw.text];
      if (previousMs != null) {
        final int delta = enterMs - previousMs;
        if (delta >= 0 && delta < _duplicateWindowMs) {
          return _drop(seq, raw.text, enterMs, DanmakuDropReason.duplicate);
        }
      }
    }

    final DanmakuPlacement result = _attemptPlace(
      seq: seq,
      text: raw.text,
      enterMs: enterMs,
      width: width,
      speed: speed,
      deferrable: raw.deferrable,
      nowMs: nowMs,
    );
    if (result.status != DanmakuStatus.dropped) {
      _lastAcceptedMs[raw.text] = enterMs;
    }
    return result;
  }

  DanmakuPlacement _attemptPlace({
    required int seq,
    required String text,
    required int enterMs,
    required double width,
    required double speed,
    required bool deferrable,
    required int nowMs,
  }) {
    final int lane = _pickLane(width, speed, nowMs);
    if (lane >= 0) {
      final int tailFree = _toMs(nowMs + width / speed * 1000.0);
      _freeAtMs[lane] = math.max(_freeAtMs[lane], tailFree);
      _anchorEnterMs[lane] = nowMs;
      _anchorWidth[lane] = width;
      _anchorSpeed[lane] = speed;
      _useCount[lane] += 1;
      _placedCount += 1;
      _history.add(_PlacedRecord(
        lane: lane,
        appearMs: nowMs,
        width: width,
        speed: speed,
        seq: seq,
      ));
      return DanmakuPlacement(
        seq: seq,
        text: text,
        enterMs: enterMs,
        status: DanmakuStatus.placed,
        lane: lane,
        appearMs: nowMs,
        exitMs: _exitMs(nowMs, width, speed),
        pendingUntilMs: -1,
        reason: DanmakuDropReason.none,
      );
    }

    final int ready = _earliestLaneReadyMs(width, speed);
    if (!deferrable && ready - enterMs > _waitBudgetMs) {
      return _drop(seq, text, enterMs, DanmakuDropReason.waited);
    }
    if (_pending.length >= _maxPending) {
      return _drop(seq, text, enterMs, DanmakuDropReason.queueFull);
    }

    _pending.add(_PendingItem(
      seq: seq,
      text: text,
      enterMs: enterMs,
      width: width,
      speed: speed,
      deferrable: deferrable,
    ));
    _pending.sort(_comparePending);

    return DanmakuPlacement(
      seq: seq,
      text: text,
      enterMs: enterMs,
      status: DanmakuStatus.pending,
      lane: -1,
      appearMs: -1,
      exitMs: -1,
      pendingUntilMs: ready,
      reason: DanmakuDropReason.none,
    );
  }

  /// 规则 4：只在"现在就绪"的轨道里挑 freeAtMs 最小者，并列取索引小者。
  int _pickLane(double width, double speed, int nowMs) {
    int best = -1;
    for (int i = 0; i < _laneCount; i++) {
      if (_readyAtMs(i, width, speed) > nowMs) continue;
      if (best < 0 || _freeAtMs[i] < _freeAtMs[best]) best = i;
    }
    return best;
  }

  int _earliestLaneReadyMs(double width, double speed) {
    if (_laneCount <= 0) return 0;
    int best = _readyAtMs(0, width, speed);
    for (int i = 1; i < _laneCount; i++) {
      final int ready = _readyAtMs(i, width, speed);
      if (ready < best) best = ready;
    }
    return _nonNegative(best);
  }

  int _readyAtMs(int lane, double width, double speed) {
    final int freeAt = _freeAtMs[lane];
    final int anchor = _anchorEnterMs[lane];
    if (anchor < 0) return _nonNegative(freeAt);
    final int earliest = earliestEntryMs(
      lastEnterMs: anchor,
      lastWidth: _anchorWidth[lane],
      lastSpeed: _anchorSpeed[lane],
      width: width,
      speed: speed,
    );
    return _nonNegative(earliest > freeAt ? earliest : freeAt);
  }

  int _exitMs(int nowMs, double width, double speed) =>
      _toMs(nowMs + (_viewportWidth + width) / speed * 1000.0);

  DanmakuPlacement _drop(
    int seq,
    String text,
    int enterMs,
    DanmakuDropReason reason,
  ) {
    if (reason == DanmakuDropReason.noLane) {
      _droppedNoLane += 1;
    } else if (reason == DanmakuDropReason.badWidth) {
      _droppedBadWidth += 1;
    } else if (reason == DanmakuDropReason.waited) {
      _droppedWaited += 1;
    } else if (reason == DanmakuDropReason.queueFull) {
      _droppedQueueFull += 1;
    } else if (reason == DanmakuDropReason.duplicate) {
      _droppedDuplicate += 1;
    }
    return DanmakuPlacement(
      seq: seq,
      text: text,
      enterMs: enterMs,
      status: DanmakuStatus.dropped,
      lane: -1,
      appearMs: -1,
      exitMs: -1,
      pendingUntilMs: -1,
      reason: reason,
    );
  }

  /// 规则 8：显式二级键 (enterMs, seq)，不依赖 List.sort 的稳定性。
  static int _comparePending(_PendingItem a, _PendingItem b) {
    final int byTime = a.enterMs.compareTo(b.enterMs);
    return byTime != 0 ? byTime : a.seq.compareTo(b.seq);
  }
}
