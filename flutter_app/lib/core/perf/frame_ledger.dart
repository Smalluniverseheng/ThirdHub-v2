// file: lib/core/perf/frame_ledger.dart

/// 一帧的归属标签。谁的活就算在谁头上。
class FrameSlice {
  const FrameSlice({
    required this.owner,
    required this.startedAtUs,
    required this.elapsedUs,
    required this.yieldedInside,
  });

  /// 稳定标识。空串在入库时归一为 `'unknown'`；超过 64 runes 按 runes 截断并补 `…`。
  final String owner;

  /// 相对本帧起点的微秒；同一 owner 合并后取最早一次。
  final int startedAtUs;

  /// 该 owner 在本帧累计占用的微秒，永远不为负。
  final int elapsedUs;

  /// 该 owner 在本帧内主动让出的次数，累加。
  final int yieldedInside;
}

/// jankReasons 的固定序号：0 over-budget / 1 soft-jank / 2 yield-flood /
/// 3 negative-slice / 4 auto-closed / 5 external(<externalReasons>) /
/// 6 external-truncated / 7 clock-backwards。
const String _rkOverBudget = 'over-budget';
const String _rkSoftJank = 'soft-jank';
const String _rkYieldFlood = 'yield-flood';
const String _rkNegativeSlice = 'negative-slice';
const String _rkAutoClosed = 'auto-closed';
const String _rkExternalTruncated = 'external-truncated';
const String _rkClockBackwards = 'clock-backwards';

/// 单帧最多保留 3 条外部原因，超出丢尾部并补 external-truncated。
const int _kMaxExternalReasons = 3;

/// owner 最长 64 runes。
const int _kMaxOwnerRunes = 64;

/// yield-flood 的最小让出次数。
const int _kYieldFloodMinYields = 4;

/// owner 为空时的占位符。
const String _kUnknownOwner = 'unknown';

/// 一帧的完整账：谁花了多少、超没超、按谁定的阈值判超。
class FrameRecord {
  const FrameRecord({
    required this.index,
    required this.budgetUs,
    required this.usedUs,
    required this.slices,
    required this.jankReasons,
    this.yields = 0,
  });

  /// 单调帧号，从 0 开始严格 +1。
  final int index;

  /// 判超基准（微秒）。
  final int budgetUs;

  /// 本帧实际耗时 = endFrame(nowUs) - beginFrame(nowUs)，夹到 >= 0。
  final int usedUs;

  /// 不可变、按 elapsedUs 降序、并列按 owner 字典序。
  final List<FrameSlice> slices;

  /// 不可变、按固定序号输出。
  final List<String> jankReasons;

  /// 本帧 noteYield 的次数（手工构造时默认 0）。
  final int yields;

  bool get overBudget => usedUs > budgetUs;

  /// 已归因微秒：所有切片之和，夹在 [0, usedUs]。派生值，不存重复状态。
  int get attributedUs {
    if (usedUs <= 0) {
      return 0;
    }
    int sum = 0;
    for (final FrameSlice slice in slices) {
      if (slice.elapsedUs > 0) {
        sum += slice.elapsedUs;
      }
    }
    if (sum <= 0) {
      return 0;
    }
    return sum > usedUs ? usedUs : sum;
  }

  /// 没打点的开销 = usedUs - attributedUs，恒 >= 0。
  int get unattributedUs => usedUs <= 0 ? 0 : usedUs - attributedUs;
}

/// 最近 capacity 帧的汇总。
class LedgerSummary {
  const LedgerSummary({
    required this.frames,
    required this.overBudgetFrames,
    required this.softJankFrames,
    required this.p90UsedUs,
    required this.p99UsedUs,
    required this.totalYields,
    required this.worstOwner,
  });

  final int frames;
  final int overBudgetFrames;
  final int softJankFrames;
  final int p90UsedUs;
  final int p99UsedUs;

  /// 只统计落在帧内的让出；孤儿让出单独走 orphanYields。
  final int totalYields;

  /// 累计占用最大的 owner，并列取字典序最小；无切片时为 null。
  final String? worstOwner;
}

/// 唯一的帧记账入口：调度器、FrameStats 归因、让出策略都往这里写。
class FrameLedger {
  FrameLedger({
    required this.budgetUs,
    required this.capacity,
    required this.yieldThresholdUs,
    required this.softJankFactor,
  })  : _cap = capacity <= 0 ? 1 : capacity,
        _ring = List<FrameRecord?>.filled(capacity <= 0 ? 1 : capacity, null);

  /// 判超基准（微秒）。
  final int budgetUs;

  /// 环形缓冲长度，<= 0 时按 1 处理。
  final int capacity;

  /// 让出策略与调度器共用的唯一阈值（闭区间）。
  final int yieldThresholdUs;

  /// usedUs > budgetUs * softJankFactor 记 soft-jank；<= 0 或非有限时整条规则跳过。
  final double softJankFactor;

  final int _cap;
  final List<FrameRecord?> _ring;

  /// 环形缓冲里最旧一格的绝对下标。
  int _start = 0;
  int _count = 0;

  /// 帧号只由这里 +1：不读系统时钟、不做取模回绕。
  int _nextIndex = 0;

  bool _open = false;
  int _frameBeginUs = 0;
  int _frameIndex = 0;
  int _frameYields = 0;
  bool _frameNegative = false;

  /// 当前帧按 owner 合并后的切片；空表说明本帧还没人打点。
  final Map<String, _SliceAcc> _acc = <String, _SliceAcc>{};

  /// 没开帧就 addSlice 的脏入参：先缓存，下一帧开盘时并入，不丢账。
  final List<FrameSlice> _pending = <FrameSlice>[];
  bool _pendingNegative = false;

  /// 没有帧可归的让出次数（不计入 totalYields，但不许丢）。
  int _orphanYields = 0;

  bool get hasOpenFrame => _open;

  int get orphanYields => _orphanYields;

  /// 开一帧。上一帧若还没 close，先按 nowUs 自动收掉并补 'auto-closed'。
  int beginFrame({required int nowUs}) {
    if (_open) {
      _close(
        nowUs: nowUs,
        externalReasons: const <String>[],
        autoClosed: true,
      );
    }
    _open = true;
    _frameBeginUs = nowUs;
    _frameIndex = _nextIndex;
    _nextIndex = _nextIndex + 1;
    _frameYields = 0;
    _frameNegative = false;
    _acc.clear();
    _absorbPending();
    return _frameIndex;
  }

  /// 记一段切片。owner 空串 -> 'unknown'；elapsedUs 负数 -> 夹 0 并记 'negative-slice'。
  void addSlice({
    required String owner,
    required int startedAtUs,
    required int elapsedUs,
    int yieldedInside = 0,
  }) {
    final String key = _normalizeOwner(owner);
    final int safeElapsed = elapsedUs < 0 ? 0 : elapsedUs;
    final int safeYielded = yieldedInside < 0 ? 0 : yieldedInside;
    if (elapsedUs < 0) {
      if (_open) {
        _frameNegative = true;
      } else {
        _pendingNegative = true;
      }
    }
    if (_open) {
      _mergeSlice(key, startedAtUs, safeElapsed, safeYielded);
    } else {
      _pending.add(
        FrameSlice(
          owner: key,
          startedAtUs: startedAtUs,
          elapsedUs: safeElapsed,
          yieldedInside: safeYielded,
        ),
      );
    }
  }

  /// 记一次让出。没开帧时记进 orphanYields，绝不丢、绝不抛。
  void noteYield({required String owner, required int nowUs}) {
    if (!_open) {
      _orphanYields = _orphanYields + 1;
      return;
    }
    _frameYields = _frameYields + 1;
  }

  /// 关帧，返回这一帧的账。
  FrameRecord endFrame({
    required int nowUs,
    List<String> externalReasons = const <String>[],
  }) {
    if (!_open) {
      // 没开帧就收帧：补一张零长度的空帧，账不丢、不抛。
      _open = true;
      _frameBeginUs = nowUs;
      _frameIndex = _nextIndex;
      _nextIndex = _nextIndex + 1;
      _frameYields = 0;
      _frameNegative = false;
      _acc.clear();
      _absorbPending();
    }
    return _close(
      nowUs: nowUs,
      externalReasons: externalReasons,
      autoClosed: false,
    );
  }

  /// 最近 n 帧，最旧在前。n <= 0 返回空表；n > 缓冲内容截到实际帧数。
  List<FrameRecord> recent(int n) {
    if (n <= 0 || _count == 0) {
      return List<FrameRecord>.unmodifiable(const <FrameRecord>[]);
    }
    final int take = n > _count ? _count : n;
    final List<FrameRecord> out = <FrameRecord>[];
    for (int i = _count - take; i < _count; i++) {
      final FrameRecord? record = _ring[(_start + i) % _cap];
      if (record != null) {
        out.add(record);
      }
    }
    return List<FrameRecord>.unmodifiable(out);
  }

  /// 汇总最近 capacity 帧。
  LedgerSummary summarize() {
    final List<FrameRecord> frames = _all();
    if (frames.isEmpty) {
      return const LedgerSummary(
        frames: 0,
        overBudgetFrames: 0,
        softJankFrames: 0,
        p90UsedUs: 0,
        p99UsedUs: 0,
        totalYields: 0,
        worstOwner: null,
      );
    }
    final List<int> used = <int>[];
    int over = 0;
    int soft = 0;
    int yields = 0;
    for (final FrameRecord record in frames) {
      used.add(record.usedUs);
      if (record.overBudget) {
        over = over + 1;
      }
      if (record.jankReasons.contains(_rkSoftJank)) {
        soft = soft + 1;
      }
      yields = yields + record.yields;
    }
    used.sort();
    return LedgerSummary(
      frames: frames.length,
      overBudgetFrames: over,
      softJankFrames: soft,
      p90UsedUs: _nearestRank(used, 90),
      p99UsedUs: _nearestRank(used, 99),
      totalYields: yields,
      worstOwner: _worstOwner(frames),
    );
  }

  /// 谁最常出现在超帧里：owner -> 出现帧数，次数降序、并列按 owner 字典序。
  Map<String, int> offendersInJank({int topN = 3}) {
    if (topN <= 0) {
      return Map<String, int>.unmodifiable(const <String, int>{});
    }
    final Map<String, int> counts = <String, int>{};
    for (final FrameRecord record in _all()) {
      if (!record.overBudget) {
        continue;
      }
      final Set<String> seen = <String>{};
      for (final FrameSlice slice in record.slices) {
        seen.add(slice.owner);
      }
      for (final String owner in seen) {
        counts[owner] = (counts[owner] ?? 0) + 1;
      }
    }
    final List<String> owners = counts.keys.toList();
    owners.sort((String a, String b) {
      final int byCount = counts[b]!.compareTo(counts[a]!);
      if (byCount != 0) {
        return byCount;
      }
      return a.compareTo(b);
    });
    final Map<String, int> out = <String, int>{};
    for (int i = 0; i < owners.length && i < topN; i++) {
      out[owners[i]] = counts[owners[i]]!;
    }
    return Map<String, int>.unmodifiable(out);
  }

  /// 唯一的让出判定：闭区间，elapsed >= yieldThresholdUs 就让。
  bool shouldYieldNow(int elapsedThisFrameUs) =>
      elapsedThisFrameUs >= yieldThresholdUs;

  /// 清空全部状态，帧号回到 0。
  void reset() {
    for (int i = 0; i < _cap; i++) {
      _ring[i] = null;
    }
    _start = 0;
    _count = 0;
    _nextIndex = 0;
    _open = false;
    _frameBeginUs = 0;
    _frameIndex = 0;
    _frameYields = 0;
    _frameNegative = false;
    _acc.clear();
    _pending.clear();
    _pendingNegative = false;
    _orphanYields = 0;
  }

  // ---------------------------------------------------------------- 内部实现

  FrameRecord _close({
    required int nowUs,
    required List<String> externalReasons,
    required bool autoClosed,
  }) {
    final int rawUsed = nowUs - _frameBeginUs;
    final bool clockBackwards = rawUsed < 0;
    final int usedUs = clockBackwards ? 0 : rawUsed;

    final List<FrameSlice> slices = <FrameSlice>[];
    for (final MapEntry<String, _SliceAcc> entry in _acc.entries) {
      slices.add(
        FrameSlice(
          owner: entry.key,
          startedAtUs: entry.value.startedAtUs,
          elapsedUs: entry.value.elapsedUs,
          yieldedInside: entry.value.yieldedInside,
        ),
      );
    }
    slices.sort(_compareSlices);

    final int yields = _frameYields;
    final bool overBudget = usedUs > budgetUs;
    final bool softJank = !overBudget && _isSoftJank(usedUs);
    final bool yieldFlood =
        yields >= _kYieldFloodMinYields && usedUs > yieldThresholdUs;

    final FrameRecord record = FrameRecord(
      index: _frameIndex,
      budgetUs: budgetUs,
      usedUs: usedUs,
      slices: List<FrameSlice>.unmodifiable(slices),
      jankReasons: List<String>.unmodifiable(
        _buildReasons(
          overBudget: overBudget,
          softJank: softJank,
          yieldFlood: yieldFlood,
          negativeSlice: _frameNegative,
          autoClosed: autoClosed,
          clockBackwards: clockBackwards,
          externalReasons: externalReasons,
        ),
      ),
      yields: yields,
    );

    _push(record);
    _open = false;
    _frameBeginUs = 0;
    _frameYields = 0;
    _frameNegative = false;
    _acc.clear();
    return record;
  }

  bool _isSoftJank(int usedUs) {
    final double factor = softJankFactor;
    if (!factor.isFinite || factor <= 0) {
      return false;
    }
    final double limit = budgetUs * factor;
    if (!limit.isFinite) {
      return false;
    }
    final int floorLimit = limit.floor();
    return usedUs > floorLimit;
  }

  /// 固定序号输出：外部原因按传入顺序占据第 5 位，最多 3 条。
  List<String> _buildReasons({
    required bool overBudget,
    required bool softJank,
    required bool yieldFlood,
    required bool negativeSlice,
    required bool autoClosed,
    required bool clockBackwards,
    required List<String> externalReasons,
  }) {
    final List<String> externals = <String>[];
    for (final String raw in externalReasons) {
      final String trimmed = raw.trim();
      if (trimmed.isEmpty || externals.contains(trimmed)) {
        continue;
      }
      externals.add(trimmed);
    }
    final bool truncated = externals.length > _kMaxExternalReasons;
    final List<String> kept = truncated
        ? externals.sublist(0, _kMaxExternalReasons)
        : externals;

    final List<String> ordered = <String>[];
    if (overBudget) {
      ordered.add(_rkOverBudget);
    }
    if (softJank) {
      ordered.add(_rkSoftJank);
    }
    if (yieldFlood) {
      ordered.add(_rkYieldFlood);
    }
    if (negativeSlice) {
      ordered.add(_rkNegativeSlice);
    }
    if (autoClosed) {
      ordered.add(_rkAutoClosed);
    }
    ordered.addAll(kept);
    if (truncated) {
      ordered.add(_rkExternalTruncated);
    }
    if (clockBackwards) {
      ordered.add(_rkClockBackwards);
    }

    final List<String> deduped = <String>[];
    for (final String reason in ordered) {
      if (!deduped.contains(reason)) {
        deduped.add(reason);
      }
    }
    return deduped;
  }

  void _absorbPending() {
    if (_pendingNegative) {
      _frameNegative = true;
      _pendingNegative = false;
    }
    for (final FrameSlice slice in _pending) {
      _mergeSlice(
        slice.owner,
        slice.startedAtUs,
        slice.elapsedUs,
        slice.yieldedInside,
      );
    }
    _pending.clear();
  }

  void _mergeSlice(
    String owner,
    int startedAtUs,
    int elapsedUs,
    int yieldedInside,
  ) {
    final _SliceAcc? existing = _acc[owner];
    if (existing == null) {
      _acc[owner] = _SliceAcc(startedAtUs, elapsedUs, yieldedInside);
      return;
    }
    if (startedAtUs < existing.startedAtUs) {
      existing.startedAtUs = startedAtUs;
    }
    existing.elapsedUs = existing.elapsedUs + elapsedUs;
    existing.yieldedInside = existing.yieldedInside + yieldedInside;
  }

  void _push(FrameRecord record) {
    if (_count < _cap) {
      _ring[(_start + _count) % _cap] = record;
      _count = _count + 1;
      return;
    }
    _ring[_start] = record;
    _start = (_start + 1) % _cap;
  }

  List<FrameRecord> _all() {
    final List<FrameRecord> out = <FrameRecord>[];
    for (int i = 0; i < _count; i++) {
      final FrameRecord? record = _ring[(_start + i) % _cap];
      if (record != null) {
        out.add(record);
      }
    }
    return out;
  }

  String? _worstOwner(List<FrameRecord> frames) {
    final Map<String, int> totals = <String, int>{};
    for (final FrameRecord record in frames) {
      for (final FrameSlice slice in record.slices) {
        totals[slice.owner] = (totals[slice.owner] ?? 0) + slice.elapsedUs;
      }
    }
    String? best;
    int bestUs = -1;
    for (final MapEntry<String, int> entry in totals.entries) {
      final String? current = best;
      if (entry.value > bestUs) {
        bestUs = entry.value;
        best = entry.key;
      } else if (current != null &&
          entry.value == bestUs &&
          entry.key.compareTo(current) < 0) {
        best = entry.key;
      }
    }
    return best;
  }

  /// nearest-rank：p = ceil(q/100 * n) - 1，夹到 [0, n-1]，不做插值。
  int _nearestRank(List<int> sortedUs, int q) {
    final int n = sortedUs.length;
    if (n == 0) {
      return 0;
    }
    int clampedQ = q;
    if (clampedQ < 1) {
      clampedQ = 1;
    }
    if (clampedQ > 100) {
      clampedQ = 100;
    }
    int index = ((clampedQ * n + 99) ~/ 100) - 1;
    if (index < 0) {
      index = 0;
    }
    if (index > n - 1) {
      index = n - 1;
    }
    return sortedUs[index];
  }

  /// 空串 -> 'unknown'；超长按 runes 截到 64 并补 '…'，绝不切代理对。
  String _normalizeOwner(String owner) {
    if (owner.trim().isEmpty) {
      return _kUnknownOwner;
    }
    final Runes runes = owner.runes;
    if (runes.length <= _kMaxOwnerRunes) {
      return owner;
    }
    final List<int> head = <int>[];
    for (final int rune in runes) {
      if (head.length >= _kMaxOwnerRunes) {
        break;
      }
      head.add(rune);
    }
    return '${String.fromCharCodes(head)}…';
  }
}

/// 切片升序比较：elapsedUs 降序，并列按 owner 字典序（全序，不依赖稳定性）。
int _compareSlices(FrameSlice a, FrameSlice b) {
  if (a.elapsedUs != b.elapsedUs) {
    return b.elapsedUs.compareTo(a.elapsedUs);
  }
  return a.owner.compareTo(b.owner);
}

/// 单个 owner 在一帧内的可累积账。
class _SliceAcc {
  _SliceAcc(this.startedAtUs, this.elapsedUs, this.yieldedInside);

  int startedAtUs;
  int elapsedUs;
  int yieldedInside;
}
