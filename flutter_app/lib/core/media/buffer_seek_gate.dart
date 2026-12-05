// file: lib/core/media/buffer_seek_gate.dart
/// 纯 Dart、零依赖的缓冲区间对账与 seek 仲裁状态机。
///
/// 时间只由调用方注入（快照的 atMs、方法的 nowMs），内部不读任何时钟。
/// 数值约定：所有对外区间边界/位置/时长统一以 double 毫秒保存（可表达小数毫秒），
/// 构造入参用 num 接收以便拒绝脏值；NaN/Infinity 一律视为无效输入。

/// 有限数判定：NaN 时两个比较都为 false，配合 isInfinite 一并拒绝无穷。
bool _finite(num value) => (value >= 0 || value < 0) && !value.isInfinite;

double _doubleOrZero(num value) => _finite(value) ? value.toDouble() : 0.0;

double _checkedStart(num startValue, num endValue) {
  // !(x >= 0) 同时拒绝负数与 NaN；end > start 同时拒绝倒序与 NaN。
  if (!_finite(startValue) || !(startValue >= 0)) {
    throw ArgumentError.value(startValue, 'start', 'must be finite and >= 0');
  }
  if (!_finite(endValue) || !(endValue > startValue)) {
    throw ArgumentError.value(endValue, 'end', 'must be finite and > start');
  }
  return startValue.toDouble();
}

double _checkedEnd(num startValue, num endValue) => endValue.toDouble();

double _checkedTolerance(num value, String name) {
  if (!_finite(value) || !(value >= 0)) {
    throw ArgumentError.value(value, name, 'must be finite and >= 0');
  }
  return value.toDouble();
}

/// 左闭右开区间 [start, end)，单位毫秒。
class BufferRange {
  /// 内部统一存 double 毫秒：startValue/endValue 经 num 接收后转 double。
  final double start;
  final double end;

  BufferRange(num startValue, num endValue)
      : start = _checkedStart(startValue, endValue),
        end = _checkedEnd(startValue, endValue);

  double get length => end - start;

  bool contains(num pos) {
    final p = _doubleOrZero(pos);
    return p >= start && p < end;
  }

  @override
  String toString() => 'BufferRange($start,$end)';

  @override
  bool operator ==(Object other) =>
      other is BufferRange && other.start == start && other.end == end;

  @override
  int get hashCode => start.hashCode ^ end.hashCode;
}

/// 带代际号的缓冲快照；ranges 在构造时拷成不可变列表。
class BufferSnapshot {
  final int gen;
  final List<BufferRange> ranges;
  final double atMs;

  BufferSnapshot(this.gen, Iterable<BufferRange> ranges, num atMs)
      : ranges = List<BufferRange>.unmodifiable(List<BufferRange>.from(ranges)),
        atMs = _doubleOrZero(atMs);

  @override
  String toString() => 'BufferSnapshot($gen,${ranges.length},$atMs)';
}

/// 一次 seek 的凭据；gen 由状态机分配，调用方不得伪造。
class SeekTicket {
  final int gen;
  final double target;
  final bool coalesced;
  final double atMs;

  SeekTicket._(this.gen, this.target, this.coalesced, this.atMs);

  @override
  String toString() =>
      'SeekTicket(gen:$gen,target:$target,coalesced:$coalesced,at:$atMs)';
}

/// nextPending() 交还的最新目标；取走即消费，避免回放旧目标。
class PendingSeek {
  final double target;
  final double atMs;
  final int sourceGen;

  PendingSeek._(this.target, this.atMs, this.sourceGen);

  @override
  String toString() => 'PendingSeek(target:$target,at:$atMs,from:$sourceGen)';
}

/// 诊断快照；计数只反映事件，不参与任何返回值计算。
class SeekGateReport {
  final int staleSnapshots;
  final int coalescedSeeks;
  final int droppedResults;
  final int noiseDrops;
  final int ignoredCompletions;
  final int mergedRanges;

  /// bufferedRatio 因超过 1.0 被夹住的次数。
  final int overflow;

  const SeekGateReport({
    this.staleSnapshots = 0,
    this.coalescedSeeks = 0,
    this.droppedResults = 0,
    this.noiseDrops = 0,
    this.ignoredCompletions = 0,
    this.mergedRanges = 0,
    this.overflow = 0,
  });

  @override
  String toString() =>
      'SeekGateReport(stale:$staleSnapshots,coalesced:$coalescedSeeks,'
      'dropped:$droppedResults,noise:$noiseDrops,ignored:$ignoredCompletions,'
      'merged:$mergedRanges,overflow:$overflow)';
}

/// 缓冲区间 + seek 仲裁状态机（无内部计时器，时间由 nowMs 注入）。
class BufferSeekGate {
  final double toleranceMs;
  final double backJumpToleranceMs;
  final bool snapInsideBuffered;

  List<BufferRange> _merged = const <BufferRange>[];
  int _adoptedGen = -1;
  int _seekGen = 0;
  double _position = 0.0;
  double _durationMs = 0.0;
  double _lastNowMs = 0.0;
  double _lastSnapshotAtMs = 0.0;

  bool _inFlight = false;
  SeekTicket? _activeTicket;
  bool _hasPending = false;
  double _pendingTarget = 0.0;
  double _pendingAtMs = 0.0;
  int _pendingGen = 0;

  /// 本代 seek 的结果尚未落地：此时允许合法的大幅回退。
  bool _seekResultExpected = false;

  /// 用 List 而非 Set/Map，遍历顺序固定，重放逐位一致。
  final List<int> _completedGens = <int>[];

  int _staleSnapshots = 0;
  int _coalescedSeeks = 0;
  int _droppedResults = 0;
  int _noiseDrops = 0;
  int _ignoredCompletions = 0;
  int _overflow = 0;

  BufferSeekGate({
    num toleranceMs = 0,
    num backJumpToleranceMs = 300,
    this.snapInsideBuffered = false,
    num durationMs = 0,
    num initialPositionMs = 0,
  })  : toleranceMs = _checkedTolerance(toleranceMs, 'toleranceMs'),
        backJumpToleranceMs =
            _checkedTolerance(backJumpToleranceMs, 'backJumpToleranceMs'),
        _durationMs = _doubleOrZero(durationMs),
        _position = _doubleOrZero(initialPositionMs);

  int get seekGen => _seekGen;
  int get adoptedGen => _adoptedGen;
  bool get inFlight => _inFlight;
  double get position => _position;
  double get durationMs => _durationMs;
  double get lastNowMs => _lastNowMs;
  double get lastSnapshotAtMs => _lastSnapshotAtMs;
  List<BufferRange> get mergedRanges => _merged;
  PendingSeek? get pending =>
      _hasPending ? PendingSeek._(_pendingTarget, _pendingAtMs, _pendingGen) : null;
  SeekGateReport get report => SeekGateReport(
        staleSnapshots: _staleSnapshots,
        coalescedSeeks: _coalescedSeeks,
        droppedResults: _droppedResults,
        noiseDrops: _noiseDrops,
        ignoredCompletions: _ignoredCompletions,
        mergedRanges: _merged.length,
        overflow: _overflow,
      );

  void _setNow(num nowMs) {
    // 时间回拨只搬时间基准，绝不清空区间/计数/在途状态。
    if (_finite(nowMs)) _lastNowMs = nowMs.toDouble();
  }

  /// 显式推进（或回拨）时间基准。
  void noteNow(num nowMs) => _setNow(nowMs);

  void updateDuration(num durationMs) {
    // 未知时长（NaN/Infinity/<=0）统一按 0 处理：不夹上界。
    _durationMs = _finite(durationMs) && durationMs > 0
        ? durationMs.toDouble()
        : 0.0;
  }

  /// 排序后合并重叠、嵌套、相邻区间；返回不可变列表。
  List<BufferRange> _mergeRanges(Iterable<BufferRange> input) {
    final sorted = <BufferRange>[...input]
      ..sort((a, b) {
        final byStart = a.start.compareTo(b.start);
        return byStart != 0 ? byStart : a.end.compareTo(b.end);
      });
    final out = <BufferRange>[];
    for (final r in sorted) {
      if (out.isEmpty) {
        out.add(r);
        continue;
      }
      final cur = out[out.length - 1];
      if (r.start <= cur.end + toleranceMs) {
        final farEnd = r.end > cur.end ? r.end : cur.end;
        out[out.length - 1] = BufferRange(cur.start, farEnd);
      } else {
        out.add(r);
      }
    }
    return List<BufferRange>.unmodifiable(out);
  }

  /// 采纳快照。旧代整体丢弃；同代按并集吸收（不回缩），两者都计 stale。
  void acceptSnapshot(BufferSnapshot snapshot, [num nowMs = 0]) {
    _setNow(nowMs);
    if (_finite(snapshot.atMs)) _lastSnapshotAtMs = snapshot.atMs.toDouble();
    if (snapshot.gen <= _adoptedGen) {
      _staleSnapshots++;
      if (snapshot.gen == _adoptedGen) {
        _merged = _mergeRanges(<BufferRange>[..._merged, ...snapshot.ranges]);
      }
      return;
    }
    _adoptedGen = snapshot.gen;
    _merged = _mergeRanges(snapshot.ranges);
  }

  /// 覆盖 pos 的区间列表（合并后最多一个）；左闭右开。
  List<BufferRange> rangesContaining(num pos) {
    final p = _doubleOrZero(pos);
    final out = <BufferRange>[];
    for (final r in _merged) {
      if (p >= r.start && p < r.end) out.add(r);
    }
    return List<BufferRange>.unmodifiable(out);
  }

  /// 从 pos 起连续覆盖的毫秒数，遇到第一个断点即停。
  double bufferedAhead(num pos) {
    final p = _doubleOrZero(pos);
    var i = 0;
    while (i < _merged.length && !(p >= _merged[i].start && p < _merged[i].end)) {
      i++;
    }
    if (i >= _merged.length) return 0.0;
    var reach = _merged[i].end;
    var j = i + 1;
    while (j < _merged.length && _merged[j].start <= reach) {
      if (_merged[j].end > reach) reach = _merged[j].end;
      j++;
    }
    final covered = reach - p;
    return covered > 0.0 ? covered : 0.0;
  }

  bool isSeekable(num pos) {
    final p = _doubleOrZero(pos);
    for (final r in _merged) {
      if (p >= r.start && p < r.end) return true;
    }
    return false;
  }

  /// 每次请求都递增代际；在途时只覆盖最新目标，不排队。
  SeekTicket requestSeek(num target, [num nowMs = 0]) {
    _setNow(nowMs);
    _seekGen++;
    final t = clampTarget(target, _durationMs);
    final ticket = SeekTicket._(_seekGen, t, _inFlight, _lastNowMs);
    _seekResultExpected = true;
    if (_inFlight) {
      _hasPending = true;
      _pendingTarget = t;
      _pendingAtMs = _lastNowMs;
      _pendingGen = _seekGen;
      _coalescedSeeks++;
    } else {
      _inFlight = true;
      _activeTicket = ticket;
      // 有旧 pending 时直接发新请求：丢弃旧目标，绝不回放。
      _hasPending = false;
    }
    return ticket;
  }

  /// 完成请求：非在途凭据或旧代结果一律静默丢弃且位置不变；重复完成幂等。
  /// 只有真正在途请求的回调才结束单飞状态，否则 nextPending 永远拿不到目标。
  void completeSeek(SeekTicket ticket) {
    if (_completedGens.contains(ticket.gen)) {
      _ignoredCompletions++;
      return;
    }
    _completedGens.add(ticket.gen);
    if (!identical(ticket, _activeTicket)) {
      // 例如误拿 coalesced ticket 来完成：丢弃，且不碰在途状态。
      _droppedResults++;
      return;
    }
    _inFlight = false;
    _activeTicket = null;
    _seekResultExpected = false;
    if (ticket.gen != _seekGen) {
      // 旧结果晚到：释放单飞槽位供下一目标发出，但绝不改位置。
      _droppedResults++;
      return;
    }
    _position = ticket.target;
  }

  /// 取走最新待发目标（取走即消费）；在途或无待办返回 null。
  PendingSeek? nextPending() {
    if (_inFlight || !_hasPending) return null;
    final out = PendingSeek._(_pendingTarget, _pendingAtMs, _pendingGen);
    _hasPending = false;
    return out;
  }

  /// 只采纳当前 seek 代际的位置；同代内大幅回退且非 seek 结果时判噪声。
  void onPosition(num posMs, int gen) {
    if (gen != _seekGen) return;
    if (!_finite(posMs)) {
      _noiseDrops++;
      return;
    }
    final p = posMs.toDouble();
    if (_seekResultExpected) {
      _position = p;
      _seekResultExpected = false;
      return;
    }
    final floor = _position - backJumpToleranceMs;
    if (p < floor) {
      _noiseDrops++;
      return;
    }
    _position = p;
  }

  /// 夹取目标。duration<=0/NaN 时只夹下界；gap 内按策略吸附或原样保留。
  /// 全程手写 if，不使用 num.clamp（它会透传 NaN）。
  double clampTarget(num target, num durationMs) {
    var t = _doubleOrZero(target);
    if (t < 0.0) t = 0.0;
    final hasUpper = _finite(durationMs) && durationMs > 0;
    if (hasUpper && t > durationMs) t = durationMs.toDouble();

    if (snapInsideBuffered && _merged.isNotEmpty) {
      var best = t;
      var bestDist = double.infinity;
      for (final r in _merged) {
        final candidate = t < r.start ? r.start : (t >= r.end ? r.end : t);
        final dist = (candidate - t).abs();
        // 严格小于：等距时保留先遍历到的边界，保证确定性。
        if (dist < bestDist) {
          bestDist = dist;
          best = candidate;
        }
      }
      t = best;
      if (hasUpper && t > durationMs) t = durationMs.toDouble();
    }
    return t;
  }

  /// 缓冲比例；未知时长返回 0.0，并夹到 [0,1]。
  double get bufferedRatio {
    if (!(_durationMs > 0.0)) return 0.0;
    final raw = bufferedAhead(_position) / _durationMs;
    if (!(raw >= 0.0)) return 0.0;
    if (raw > 1.0) {
      _overflow++;
      return 1.0;
    }
    return raw;
  }
}
