// file: lib/core/io/byte_ranges.dart

/// 断点续传的字节区间账本（纯 Dart，无 Flutter / dart:io 依赖）。
///
/// 全部区间是**闭区间** `[start, end]`，单位字节，内部不出现半开区间。
/// 任何路径都不 `throw`：非法输入折算成 `badRanges` 计数器后丢弃。
library;

/// 64 位有符号整数上界。刻意写成十进制字面量：`1 << 63` 会溢出成负数。
const int kMaxSafeByte = 9223372036854775807;

/// 饱和加法：只在正向累加时防溢出。负数分支不参与本账本的计数。
int _satAdd(int a, int b) {
  if (b <= 0) {
    return a;
  }
  if (a > kMaxSafeByte - b) {
    return kMaxSafeByte;
  }
  return a + b;
}

/// 闭区间 `[start, end]`。不可变；归一化（夹 0、判非法）由账本负责。
final class ByteRange implements Comparable<ByteRange> {
  const ByteRange(this.start, this.end);

  final int start;
  final int end;

  /// 闭区间长度 `end - start + 1`，非法/溢出时饱和到 [kMaxSafeByte]。
  int get length {
    if (end < start) {
      return 0;
    }
    final int span = end - start;
    if (span < 0) {
      return kMaxSafeByte;
    }
    if (span >= kMaxSafeByte - 1) {
      return kMaxSafeByte;
    }
    return span + 1;
  }

  bool contains(int byte) => byte >= start && byte <= end;

  /// 与 [other] 的交集长度，无交集返回 0。
  int overlapLength(ByteRange other) {
    final int lo = start > other.start ? start : other.start;
    final int hi = end < other.end ? end : other.end;
    if (hi < lo) {
      return 0;
    }
    return ByteRange(lo, hi).length;
  }

  /// `start` 升序；`start` 相同按 `end` 降序（长的先吃，减少中间态）。
  @override
  int compareTo(ByteRange other) {
    if (start != other.start) {
      return start < other.start ? -1 : 1;
    }
    if (end != other.end) {
      return end > other.end ? -1 : 1;
    }
    return 0;
  }

  @override
  bool operator ==(Object other) =>
      other is ByteRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => '[$start, $end]';
}

/// 账本快照（不可变视图）。
final class ByteRangesSnapshot {
  const ByteRangesSnapshot({
    required this.ranges,
    required this.covered,
    required this.totalBytes,
    required this.progress,
    required this.isComplete,
    required this.etag,
  });

  final List<ByteRange> ranges;
  final int covered;
  final int? totalBytes;
  final double? progress;
  final bool isComplete;
  final String? etag;

  @override
  String toString() =>
      'ByteRangesSnapshot(covered: $covered, total: $totalBytes, '
      'progress: $progress, ranges: $ranges)';
}

/// 区间账本：合并已下载区间、算覆盖字节、算缺口、算下一段请求。
final class ByteRangeLedger {
  ByteRangeLedger({int? totalBytes, String? etag})
      : _totalBytes = _normalizeTotal(totalBytes),
        _etag = etag;

  /// 从一批（可能乱序、可能重叠的）区间建账本，内部只做一次全序扫描合并。
  factory ByteRangeLedger.fromRanges(
    Iterable<ByteRange> ranges, {
    int? totalBytes,
    String? etag,
  }) {
    final ByteRangeLedger ledger =
        ByteRangeLedger(totalBytes: totalBytes, etag: etag);
    ledger.addAll(ranges);
    return ledger;
  }

  final List<ByteRange> _ranges = <ByteRange>[];
  int _covered = 0;
  int? _totalBytes;
  String? _etag;

  int _addCount = 0;
  int _duplicates = 0;
  int _badRanges = 0;
  int _invalidations = 0;
  int _trimmedBytes = 0;
  int _trimmedRangeCount = 0;

  /// `<= 0` 或 `null` 一律视为"总长未知"，绝不把 0 当分母。
  static int? _normalizeTotal(int? value) {
    if (value == null || value <= 0) {
      return null;
    }
    return value;
  }

  // ---------------------------------------------------------------- 只读视图

  /// 已合并区间表的不可变深拷贝。
  List<ByteRange> snapshot() => List<ByteRange>.unmodifiable(_ranges);

  List<ByteRange> get ranges => snapshot();

  int get rangeCount => _ranges.length;

  /// 已覆盖字节数 = Σ(end - start + 1)（合并后求和不重复计数）。
  int get covered => _covered;

  int? get totalBytes => _totalBytes;

  String? get etag => _etag;

  int get addCount => _addCount;

  int get duplicates => _duplicates;

  int get badRanges => _badRanges;

  int get invalidations => _invalidations;

  /// 因总长收紧而被裁掉的字节数。
  int get trimmed => _trimmedBytes;

  /// 因总长收紧而整条丢弃 / 被夹过的区间条数。
  int get trimmedRangeCount => _trimmedRangeCount;

  /// 真正贡献了新区间的调用次数（恒有 addCount == duplicates + effectiveAdds）。
  int get effectiveAdds => _addCount - _duplicates;

  /// 总长未知时返回 `null`（调用方据此显示不确定进度条），否则夹到 `[0, 1]`。
  double? get progress {
    final int? total = _totalBytes;
    if (total == null || total <= 0) {
      return null;
    }
    final double ratio = _covered / total;
    if (ratio.isNaN) {
      return null;
    }
    if (ratio < 0) {
      return 0.0;
    }
    if (ratio > 1) {
      return 1.0;
    }
    return ratio;
  }

  bool get isComplete {
    final int? total = _totalBytes;
    if (total == null) {
      return false;
    }
    return _covered >= total;
  }

  ByteRangesSnapshot snapshotOf() => ByteRangesSnapshot(
        ranges: snapshot(),
        covered: _covered,
        totalBytes: _totalBytes,
        progress: progress,
        isComplete: isComplete,
        etag: _etag,
      );

  String describe() {
    final StringBuffer buffer = StringBuffer()
      ..write('total=${_totalBytes ?? 'null'} ')
      ..write('covered=$_covered ')
      ..write('etag=${_etag ?? 'null'} ')
      ..write('ranges=${_ranges.length}');
    for (final ByteRange r in _ranges) {
      buffer.write(' ${r.toString()}');
    }
    return buffer.toString();
  }

  // ---------------------------------------------------------------- 写入

  /// 录入一条区间，返回**本次实际新增**的字节数（0 表示全被已有区间覆盖）。
  int add(int start, int end) {
    _addCount += 1;
    final ({ByteRange? range, int bad, bool rejected}) norm =
        _normalizeInput(start, end);
    _badRanges += norm.bad;
    if (norm.rejected) {
      // 被丢弃的输入贡献 0 字节，计入 duplicates 以保住恒等式 ①。
      _duplicates += 1;
      return 0;
    }
    final int added = _insert(norm.range!.start, norm.range!.end);
    if (added == 0) {
      _duplicates += 1;
    }
    return added;
  }

  /// 批量录入：先归一化再排序，然后单趟扫描插入（不做两两比较）。
  int addAll(Iterable<ByteRange> input) {
    final List<ByteRange> incoming = <ByteRange>[];
    for (final ByteRange r in input) {
      _addCount += 1;
      final ({ByteRange? range, int bad, bool rejected}) norm =
          _normalizeInput(r.start, r.end);
      _badRanges += norm.bad;
      if (norm.rejected) {
        _duplicates += 1;
        continue;
      }
      incoming.add(norm.range!);
    }
    incoming.sort();
    int total = 0;
    for (final ByteRange r in incoming) {
      final int added = _insert(r.start, r.end);
      if (added == 0) {
        _duplicates += 1;
      }
      total = _satAdd(total, added);
    }
    return total;
  }

  /// 总长变更（`null` → 已知 / 已知 → 更小）。返回被裁掉的字节数。
  ///
  /// 已知总长时把越界区间的 `end` 夹到 `totalBytes - 1`；夹后 `end < start` 的整条丢弃。
  int updateTotal(int? newTotalBytes) {
    final int? next = _normalizeTotal(newTotalBytes);
    if (next == _totalBytes) {
      return 0;
    }
    _totalBytes = next;
    if (next == null) {
      return 0;
    }
    final int lastByte = next - 1;
    final List<ByteRange> kept = <ByteRange>[];
    int lost = 0;
    int lostRanges = 0;
    for (final ByteRange r in _ranges) {
      if (r.start > lastByte) {
        lost = _satAdd(lost, r.length);
        lostRanges += 1;
        continue;
      }
      if (r.end > lastByte) {
        final ByteRange clamped = ByteRange(r.start, lastByte);
        lost = _satAdd(lost, r.length - clamped.length);
        lostRanges += 1;
        kept.add(clamped);
        continue;
      }
      kept.add(r);
    }
    if (lostRanges > 0) {
      _ranges
        ..clear()
        ..addAll(kept);
      _recomputeCovered();
      _trimmedBytes = _satAdd(_trimmedBytes, lost);
      _trimmedRangeCount += lostRanges;
    }
    return lost;
  }

  /// 换 ETag / 总长变化导致旧偏移全失效时整体作废，返回被丢弃的字节数。
  ///
  /// ETag 与总长都没变 → 幂等，不清空并返回 0。
  int invalidate(int? newTotalBytes, String? newEtag) {
    final int? next = _normalizeTotal(newTotalBytes);
    final bool same = _etag == newEtag && _totalBytes == next;
    if (same) {
      return 0;
    }
    final int discarded = _covered;
    _ranges.clear();
    _covered = 0;
    _invalidations += 1;
    _etag = newEtag;
    _totalBytes = next;
    return discarded;
  }

  // ---------------------------------------------------------------- 查询

  /// `[lo, hi]` 内未被覆盖的区间（升序、互不相接）。`hi < lo` 返空表且不抛。
  List<ByteRange> gapsWithin(int lo, int hi) {
    if (hi < lo) {
      return const <ByteRange>[];
    }
    int low = lo < 0 ? 0 : lo;
    int high = hi;
    final int? total = _totalBytes;
    if (total != null) {
      final int lastByte = total - 1;
      if (high > lastByte) {
        high = lastByte;
      }
    }
    if (high < low) {
      return const <ByteRange>[];
    }
    final List<ByteRange> gaps = <ByteRange>[];
    int cursor = low;
    bool done = false;
    for (final ByteRange r in _ranges) {
      if (r.end < cursor) {
        continue;
      }
      if (r.start > high) {
        break;
      }
      if (r.start > cursor) {
        gaps.add(ByteRange(cursor, r.start - 1));
      }
      if (r.end >= high) {
        done = true;
        break;
      }
      cursor = r.end + 1;
    }
    if (!done && cursor <= high) {
      gaps.add(ByteRange(cursor, high));
    }
    return List<ByteRange>.unmodifiable(gaps);
  }

  /// 下一个 Range 请求：第一个缺口的前 `min(maxChunk, 缺口长)` 字节。
  ///
  /// `maxChunk <= 0` 按 1；无缺口返回 `null`（不是空区间）。
  ByteRange? nextRequest(int maxChunk) {
    int chunk = maxChunk <= 0 ? 1 : maxChunk;
    final int? total = _totalBytes;
    int upper;
    if (total != null) {
      upper = total - 1;
    } else {
      // 总长未知：缺口右端不可知，撑到"足够放下一个 chunk"为止。
      final int last = _ranges.isEmpty ? -1 : _ranges.last.end;
      final int padded = _satAdd(last < 0 ? 0 : last + 1, chunk);
      upper = padded < 0 ? kMaxSafeByte : padded;
    }
    final List<ByteRange> gaps = gapsWithin(0, upper);
    if (gaps.isEmpty) {
      return null;
    }
    final ByteRange first = gaps.first;
    final int take = chunk < first.length ? chunk : first.length;
    if (take <= 0) {
      return null;
    }
    final int end = _satAdd(first.start, take - 1);
    return ByteRange(first.start, end);
  }

  // ---------------------------------------------------------------- 内部

  ({ByteRange? range, int bad, bool rejected}) _normalizeInput(
    int start,
    int end,
  ) {
    int s = start;
    int e = end;
    int bad = 0;
    if (s < 0) {
      s = 0; // 负数起点夹 0，能用就用
      bad = 1;
    }
    if (e < s) {
      return (range: null, bad: bad == 0 ? 1 : bad, rejected: true);
    }
    final int? total = _totalBytes;
    if (total != null) {
      final int lastByte = total - 1;
      if (s > lastByte) {
        return (range: null, bad: bad, rejected: true);
      }
      if (e > lastByte) {
        e = lastByte; // 越界裁剪，保 covered <= totalBytes
      }
    }
    return (range: ByteRange(s, e), bad: bad, rejected: false);
  }

  /// 已排序的区间表里插一段并就地合并相邻窗口，返回新增字节数。
  int _insert(int s, int e) {
    final int ePlusOne = e >= kMaxSafeByte ? kMaxSafeByte : e + 1;
    final int sMinusOne = s - 1; // s >= 0，不会溢出

    int low = 0;
    int high = _ranges.length;
    while (low < high) {
      final int mid = (low + high) >> 1;
      if (_ranges[mid].end < sMinusOne) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final int first = low;

    if (first >= _ranges.length || _ranges[first].start > ePlusOne) {
      final ByteRange fresh = ByteRange(s, e);
      _ranges.insert(first, fresh);
      _covered = _satAdd(_covered, fresh.length);
      return fresh.length;
    }

    int last = first;
    while (last + 1 < _ranges.length && _ranges[last + 1].start <= ePlusOne) {
      last += 1;
    }
    int newStart = _ranges[first].start;
    if (s < newStart) {
      newStart = s;
    }
    int newEnd = _ranges[last].end;
    if (e > newEnd) {
      newEnd = e;
    }
    int removed = 0;
    for (int i = first; i <= last; i++) {
      removed = _satAdd(removed, _ranges[i].length);
    }
    final ByteRange merged = ByteRange(newStart, newEnd);
    int delta = merged.length - removed;
    if (delta < 0) {
      delta = 0;
    }
    _ranges.replaceRange(first, last + 1, <ByteRange>[merged]);
    _covered = _satAdd(_covered, delta);
    return delta;
  }

  void _recomputeCovered() {
    int sum = 0;
    for (final ByteRange r in _ranges) {
      sum = _satAdd(sum, r.length);
    }
    _covered = sum;
  }
}
