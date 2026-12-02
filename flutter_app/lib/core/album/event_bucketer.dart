// file: lib/core/album/event_bucketer.dart
//
// 相册事件分桶：纯函数、时间全注入、无 DateTime / 无 Timer / 无第三方依赖。
//
// 契约（TH-041）：
//  1. 时间一律 UTC 毫秒 int；本地化只做一次线性平移 localMs = takenAtMs + offset*60000。
//     所有「哪一天 / 哪一月」的判断都在 localMs 上做，绝不在 UTC 上做再补偿。
//  2. 相邻间隔 d > gapMs 才切一刀（d == gapMs 不切，闭区间同桶）。
//  3. 跨午夜不切：只要间隔不超阈值，23:58 与次日 00:03 必须同桶。
//  4. 非法输入静默兜底（不抛）：gapMs <= 0 → 全部同桶；offsetMinutes 夹到 [-1440, 1440]（闭）；
//     时间戳 < 0 或 > 2100-01-01 的 → 进 unassignedIds，不丢照片。
//  5. 标准库没有「本地日历日期」类型（DateTime 必然读系统时区，本任务禁用），
//     因此年月日用 int dayIndex + civil_from_days 算法自行换算（纯整数运算）。
//
// 一个可选附加字段 photoTimesMs（见 AlbumEvent 注释）：只为让 insertOne 在桶内 O(log n) 定位插入点，
// 从而维持 photoIds 的时间升序；外部只传原本的 4 个字段也能构造。

/// 一张照片的时间戳。id 用于增量插入去重，必须稳定。
class PhotoStamp {
  final String id;
  final int takenAtMs; // UTC 毫秒
  const PhotoStamp({required this.id, required this.takenAtMs});

  @override
  String toString() => 'PhotoStamp($id, $takenAtMs)';
}

/// 一个事件桶。
///
/// 边界约定：桶区间是**闭区间** [startMs, endMs]，两端都是**本地毫秒**
/// （= takenAtMs + offsetMinutes*60000），可以直接按本地日历解释。
/// 相邻桶严格不重叠：events[i].endMs < events[i+1].startMs。
class AlbumEvent {
  final int index; // 桶序号，从 0 开始
  final int startMs; // 本地时间下「桶内第一张」的时间（闭端）
  final int endMs; // 本地时间下「桶内最后一张」的时间（闭端）
  final List<String> photoIds; // 桶内 id，按 (takenAtMs, id) 升序

  /// 与 photoIds 一一对应的**本地毫秒**。可选：只传前 4 个字段也能构造，
  /// 此时 insertOne 只能按 startMs/endMs 退化定位（前插/追加）。
  /// bucket() 必定填满它，所以正常链路里插入点始终精确。
  final List<int> photoTimesMs;

  const AlbumEvent({
    required this.index,
    required this.startMs,
    required this.endMs,
    required this.photoIds,
    this.photoTimesMs = const <int>[],
  });

  int get count => photoIds.length;

  @override
  String toString() => 'AlbumEvent(#$index, [$startMs, $endMs], count=$count)';
}

/// 月份聚合：同一个事件绝不跨月，归属按其 startMs 所在的本地年月。
class MonthGroup {
  final int year;
  final int month; // 1..12
  final List<int> eventIndexes; // 原 EventBucketResult.events 的下标，升序
  const MonthGroup({
    required this.year,
    required this.month,
    required this.eventIndexes,
  });

  @override
  String toString() => 'MonthGroup($year-$month, $eventIndexes)';
}

class EventBucketResult {
  final List<AlbumEvent> events; // 按 startMs 升序，互不重叠
  final List<String> unassignedIds; // 时间戳非法、无法归桶的 id（按输入顺序）

  const EventBucketResult({
    required this.events,
    required this.unassignedIds,
  });

  @override
  String toString() =>
      'EventBucketResult(events=${events.length}, unassigned=${unassignedIds.length})';
}

class EventBucketer {
  EventBucketer._(); // 纯静态工具类，不实例化

  /// 合法时间戳下界（含）。
  static const int minTimestampMs = 0;

  /// 合法时间戳上界（含）：4102444800000 == 2100-01-01T00:00:00Z。
  static const int maxTimestampMs = 4102444800000;

  static const int _msPerMinute = 60000;
  static const int _msPerDay = 86400000;

  // ───────────────────────────── 基础工具 ─────────────────────────────

  /// 标准库没有 floorDiv（`~/` 向零截断），负数需要向下取整，这里自己补。
  static int _floorDiv(int a, int b) {
    final int q = a ~/ b;
    if (a % b != 0 && (a < 0) != (b < 0)) {
      return q - 1;
    }
    return q;
  }

  /// 标准库没有「夹到闭区间」的成员，用两个比较替代。
  static int _clampOffset(int value) {
    if (value < -1440) {
      return -1440;
    }
    if (value > 1440) {
      return 1440;
    }
    return value;
  }

  static int _local(int utcMs, int offsetMs) => utcMs + offsetMs;

  /// 标准库没有 LocalDate / CivilDate，这里用私有三元组表达。
  static _CivilDate _civilFromDayIndex(int dayIndex) {
    // Howard Hinnant 的 civil_from_days：输入「1970-01-01 起的天数」，输出公历年月日。
    final int z = dayIndex + 719468;
    final int era = (z >= 0 ? z : z - 146096) ~/ 146097;
    final int doe = z - era * 146097; // [0, 146096]
    final int yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
    final int y = yoe + era * 400;
    final int doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100); // [0, 365]
    final int mp = (5 * doy + 2) ~/ 153; // [0, 11]
    final int d = doy - (153 * mp + 2) ~/ 5 + 1; // [1, 31]
    final int m = mp < 10 ? mp + 3 : mp - 9; // [1, 12]
    return _CivilDate(m <= 2 ? y + 1 : y, m, d);
  }

  static bool _isValidStamp(int takenAtMs) =>
      takenAtMs >= minTimestampMs && takenAtMs <= maxTimestampMs;

  // ───────────────────────────── 主分桶 ─────────────────────────────

  /// 全量分桶（纯函数、幂等）。
  ///
  /// 排序键：先 takenAtMs 升序，**相同时间用 id 做次级排序** → 同一输入恒得同一输出。
  /// 切分：d = localMs[i+1] - localMs[i]，**d > gapMs 才切**（闭区间同桶）。
  /// minEventSize > 1：小于该值的桶**并入前一个桶**；第一个桶不足则**并入后一个**；
  ///                   前后都没有可并的就保留原样（绝不丢照片）。
  static EventBucketResult bucket({
    required List<PhotoStamp> photos,
    required int gapMs,
    required int offsetMinutes,
    int minEventSize = 1,
  }) {
    final int offsetMs = _clampOffset(offsetMinutes) * _msPerMinute;

    // 1) 校验：非法时间戳不丢，单独列出（保持输入顺序）。
    final List<PhotoStamp> valid = <PhotoStamp>[];
    final List<String> unassigned = <String>[];
    for (int i = 0; i < photos.length; i++) {
      final PhotoStamp p = photos[i];
      if (_isValidStamp(p.takenAtMs)) {
        valid.add(p);
      } else {
        unassigned.add(p.id);
      }
    }

    // 2) 稳定排序：时间为主键，id 为次级键。
    valid.sort((PhotoStamp a, PhotoStamp b) {
      final int byTime = a.takenAtMs.compareTo(b.takenAtMs);
      if (byTime != 0) {
        return byTime;
      }
      return a.id.compareTo(b.id);
    });

    // 3) 切成若干「下标区间」[from, to)。gapMs <= 0 时不切（全部同桶）。
    final List<List<int>> ranges = <List<int>>[];
    if (valid.isNotEmpty) {
      int start = 0;
      for (int i = 1; i < valid.length; i++) {
        final int d = _local(valid[i].takenAtMs, offsetMs) -
            _local(valid[i - 1].takenAtMs, offsetMs);
        if (gapMs > 0 && d > gapMs) {
          ranges.add(<int>[start, i]);
          start = i;
        }
      }
      ranges.add(<int>[start, valid.length]);
    }

    // 4) minEventSize 合并。
    final List<List<int>> groups = _mergeSmall(ranges, minEventSize);

    // 5) 物化事件（时间全部换成本地毫秒）。
    final List<AlbumEvent> events = <AlbumEvent>[];
    for (int k = 0; k < groups.length; k++) {
      final int from = groups[k][0];
      final int to = groups[k][1];
      final List<String> ids = <String>[];
      final List<int> times = <int>[];
      for (int j = from; j < to; j++) {
        ids.add(valid[j].id);
        times.add(_local(valid[j].takenAtMs, offsetMs));
      }
      events.add(AlbumEvent(
        index: k,
        startMs: times[0],
        endMs: times[times.length - 1],
        photoIds: List<String>.unmodifiable(ids),
        photoTimesMs: List<int>.unmodifiable(times),
      ));
    }

    return EventBucketResult(
      events: List<AlbumEvent>.unmodifiable(events),
      unassignedIds: List<String>.unmodifiable(unassigned),
    );
  }

  /// 合并过小的桶。方向：优先并入**前一个**桶；第一个桶不足（且后面还有桶）→ 并入**后一个**；
  /// 只有一个桶且不足 → 原样保留。区间在索引空间连续，合并后 [from, to) 天然覆盖全部照片。
  static List<List<int>> _mergeSmall(List<List<int>> ranges, int minEventSize) {
    final int need = minEventSize < 1 ? 1 : minEventSize;
    final List<List<int>> work = <List<int>>[];
    for (int i = 0; i < ranges.length; i++) {
      work.add(<int>[ranges[i][0], ranges[i][1]]);
    }
    final List<List<int>> out = <List<int>>[];
    int i = 0;
    while (i < work.length) {
      final List<int> r = work[i];
      if (r[1] - r[0] >= need) {
        out.add(r);
        i++;
        continue;
      }
      if (out.isNotEmpty) {
        // 并入前一个桶（前一个必然已达标，合并只会更大）。
        final List<int> last = out.removeLast();
        out.add(<int>[last[0], r[1]]);
        i++;
        continue;
      }
      if (i + 1 < work.length) {
        // 第一个桶不足 → 吃进后一个，再回循环顶部重新判断是否仍不足。
        work[i + 1] = <int>[r[0], work[i + 1][1]];
        i++;
        continue;
      }
      // 前后都没有可并的 → 保留原样，不丢照片。
      out.add(r);
      i++;
    }
    return out;
  }

  // ───────────────────────────── 月份聚合 ─────────────────────────────

  /// 按「本地年月」把事件再上一层聚合，月份升序。
  ///
  /// 归属规则：按事件的 startMs（已是本地毫秒）所在年月确定；事件内部即使跨月，
  /// **整个事件也只属于 startMs 那个月**，绝不拆事件。
  ///
  /// offsetMinutes 在此只做合法性归一（夹到 ±1440，非法值静默兜底），**不参与换算** ——
  /// startMs 已经是本地毫秒，再加一次 offset 会二次偏移、整片错位。
  static List<MonthGroup> monthGroups({
    required EventBucketResult result,
    required int offsetMinutes,
  }) {
    final int normalizedOffset = _clampOffset(offsetMinutes); // 仅兜底校验
    final List<MonthGroup> groups = <MonthGroup>[];
    final List<int> current = <int>[];
    int currentYear = 0;
    int currentMonth = 0;

    for (int i = 0; i < result.events.length; i++) {
      final AlbumEvent e = result.events[i];
      final _CivilDate c = _civilFromDayIndex(_floorDiv(e.startMs, _msPerDay));
      if (current.isEmpty) {
        currentYear = c.year;
        currentMonth = c.month;
      } else if (c.year != currentYear || c.month != currentMonth) {
        groups.add(MonthGroup(
          year: currentYear,
          month: currentMonth,
          eventIndexes: List<int>.unmodifiable(current),
        ));
        current.clear();
        currentYear = c.year;
        currentMonth = c.month;
      }
      current.add(i);
    }
    if (current.isNotEmpty) {
      groups.add(MonthGroup(
        year: currentYear,
        month: currentMonth,
        eventIndexes: List<int>.unmodifiable(current),
      ));
    }
    assert(normalizedOffset >= -1440 && normalizedOffset <= 1440);
    return List<MonthGroup>.unmodifiable(groups);
  }

  // ───────────────────────────── 增量插入 ─────────────────────────────

  /// 增量插入一张照片：**不重算全表**。
  ///
  /// 不变式：未被影响的桶对象与 prev 中的对象**引用相等**（identical），
  /// 因此列表项不会整体重建、滚动位置不跳。
  ///
  /// 为什么最多只动 1~2 个桶：桶内相邻间隔恒 <= gapMs，所以「插进某个已有桶的 [startMs, endMs]」
  /// 只会把一段 <= gapMs 的间隔切成两段更小的间隔，**不可能把一个已有桶劈开**；
  /// 会改变桶数量的只有三种：两端新增、夹在两桶之间新增、把相邻两桶连成一桶 —— 都只涉及 1~2 桶。
  ///
  /// 幂等：同 id 已存在（无论在 events 还是 unassignedIds 里）→ 原样返回 prev 本身。
  /// 非法时间戳 → 只往 unassignedIds 追加，events 复用同一个 list 实例。
  ///
  /// index 说明：bucket() 保证 events[i].index == i；insertOne 复用旧对象时不重写 index，
  /// 因此新增/合并桶后，被复用的后段桶 index 可能滞后。需要规整序号时调用 [withReindexed]。
  static EventBucketResult insertOne({
    required EventBucketResult prev,
    required PhotoStamp photo,
    required int gapMs,
    required int offsetMinutes,
    int minEventSize = 1,
  }) {
    final int offsetMs = _clampOffset(offsetMinutes) * _msPerMinute;
    final List<AlbumEvent> ev = prev.events;

    // 幂等：id 已存在 → 返回同一个对象。
    for (int i = 0; i < ev.length; i++) {
      if (ev[i].photoIds.contains(photo.id)) {
        return prev;
      }
    }
    if (prev.unassignedIds.contains(photo.id)) {
      return prev;
    }

    // 非法时间戳：只加 unassignedIds，events 原样复用。
    if (!_isValidStamp(photo.takenAtMs)) {
      final List<String> un = <String>[...prev.unassignedIds, photo.id];
      return EventBucketResult(
        events: ev,
        unassignedIds: List<String>.unmodifiable(un),
      );
    }

    final int t = _local(photo.takenAtMs, offsetMs);
    final int need = minEventSize < 1 ? 1 : minEventSize;
    final List<AlbumEvent> out = <AlbumEvent>[];

    if (ev.isEmpty) {
      out.add(_single(t, photo.id, 0));
      return _wrap(prev, out);
    }

    final int n = ev.length;

    // 情况 A：落在第一个桶之前。
    if (t < ev[0].startMs) {
      final int distance = ev[0].startMs - t; // 开区间距离，> 0
      if (gapMs <= 0 || distance <= gapMs) {
        out.add(_insertInto(ev[0], 0, t, photo.id));
        out.addAll(ev.sublist(1));
      } else {
        final AlbumEvent fresh = _single(t, photo.id, 0);
        if (need > 1) {
          out.add(_merge(fresh, ev[0], 0)); // 前面没桶 → 并入后一个
          out.addAll(ev.sublist(1));
        } else {
          out.add(fresh);
          out.addAll(ev);
        }
      }
      return _wrap(prev, out);
    }

    // 情况 B：落在最后一个桶之后。
    if (t > ev[n - 1].endMs) {
      final int distance = t - ev[n - 1].endMs;
      if (gapMs <= 0 || distance <= gapMs) {
        out.addAll(ev.sublist(0, n - 1));
        out.add(_insertInto(ev[n - 1], n - 1, t, photo.id));
      } else {
        final AlbumEvent fresh = _single(t, photo.id, n);
        if (need > 1) {
          out.addAll(ev.sublist(0, n - 1));
          out.add(_merge(ev[n - 1], fresh, n - 1)); // 并入前一个
        } else {
          out.addAll(ev);
          out.add(fresh);
        }
      }
      return _wrap(prev, out);
    }

    // 情况 C：落在某个桶的闭区间 [startMs, endMs] 内 → 只改这一个桶，绝不劈开它。
    for (int i = 0; i < n; i++) {
      final AlbumEvent e = ev[i];
      if (t >= e.startMs && t <= e.endMs) {
        out.addAll(ev.sublist(0, i));
        out.add(_insertInto(e, i, t, photo.id));
        out.addAll(ev.sublist(i + 1));
        return _wrap(prev, out);
      }
    }

    // 情况 D：夹在相邻两桶之间的空隙里（左 gap 与右 gap 都 > 0）。
    for (int i = 0; i + 1 < n; i++) {
      if (t > ev[i].endMs && t < ev[i + 1].startMs) {
        final int leftGap = t - ev[i].endMs;
        final int rightGap = ev[i + 1].startMs - t;
        final bool leftFits = leftGap <= gapMs; // gapMs <= 0 时恒 false，用下面特判
        final bool rightFits = rightGap <= gapMs;
        out.addAll(ev.sublist(0, i));

        if (gapMs > 0 && leftFits && rightFits) {
          // 两侧都在阈值内 → 这一张把两个桶连成一个（只重建这两个桶）。
          // t 严格大于 ev[i].endMs 且小于 ev[i+1].startMs，所以它必然排在两段之间。
          out.add(_mergeWithPhoto(ev[i], ev[i + 1], i, photo.id, t));
          out.addAll(ev.sublist(i + 2));
        } else if (gapMs <= 0 || leftFits) {
          // gapMs <= 0 时一律靠左并入，避免每次插入都新建桶
          // （与「全部同桶」的规范结果可能不同；规范结果请重新调用 bucket()）。
          out.add(_insertInto(ev[i], i, t, photo.id));
          out.addAll(ev.sublist(i + 1));
        } else if (rightFits) {
          out.add(ev[i]);
          out.add(_insertInto(ev[i + 1], i + 1, t, photo.id));
          out.addAll(ev.sublist(i + 2));
        } else {
          // 两侧都够不着 → 独立成桶（这一张自己一个事件）。
          final AlbumEvent fresh = _single(t, photo.id, i + 1);
          if (need > 1) {
            out.add(_merge(ev[i], fresh, i)); // 前一个桶存在 → 并入前一个
            out.addAll(ev.sublist(i + 1));
          } else {
            out.add(ev[i]);
            out.add(fresh);
            out.addAll(ev.sublist(i + 1));
          }
        }
        return _wrap(prev, out);
      }
    }

    // 理论上不可达（t 必落在某桶闭区间内，或某段相邻空隙内）。
    return prev;
  }

  /// 只修 index 字段（不动分桶、不动时间），用于 insertOne 之后需要 events[i].index == i。
  static EventBucketResult withReindexed(EventBucketResult result) {
    final List<AlbumEvent> out = <AlbumEvent>[];
    for (int i = 0; i < result.events.length; i++) {
      final AlbumEvent e = result.events[i];
      out.add(e.index == i
          ? e
          : AlbumEvent(
              index: i,
              startMs: e.startMs,
              endMs: e.endMs,
              photoIds: e.photoIds,
              photoTimesMs: e.photoTimesMs,
            ));
    }
    return EventBucketResult(
      events: List<AlbumEvent>.unmodifiable(out),
      unassignedIds: result.unassignedIds,
    );
  }

  // ───────────────────────────── 内部构造 ─────────────────────────────

  static AlbumEvent _single(int t, String id, int index) {
    return AlbumEvent(
      index: index,
      startMs: t,
      endMs: t,
      photoIds: List<String>.unmodifiable(<String>[id]),
      photoTimesMs: List<int>.unmodifiable(<int>[t]),
    );
  }

  /// 把一张照片插入已有桶，并按 (时间, id) 维持升序。
  /// 桶内时间戳可用 → 二分定位（精确）；不可用 → 退化到前插/追加（startMs/endMs 仍正确）。
  static AlbumEvent _insertInto(AlbumEvent e, int index, int t, String id) {
    final int newStart = t < e.startMs ? t : e.startMs;
    final int newEnd = t > e.endMs ? t : e.endMs;

    if (e.photoTimesMs.length == e.photoIds.length) {
      int lo = 0;
      int hi = e.photoTimesMs.length;
      while (lo < hi) {
        final int mid = (lo + hi) >> 1;
        final int mt = e.photoTimesMs[mid];
        final bool goRight = mt < t ||
            (mt == t && e.photoIds[mid].compareTo(id) <= 0);
        if (goRight) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      final List<String> ids = <String>[];
      final List<int> times = <int>[];
      for (int i = 0; i < e.photoIds.length; i++) {
        if (i == lo) {
          ids.add(id);
          times.add(t);
        }
        ids.add(e.photoIds[i]);
        times.add(e.photoTimesMs[i]);
      }
      if (lo >= e.photoIds.length) {
        ids.add(id);
        times.add(t);
      }
      return AlbumEvent(
        index: index,
        startMs: newStart,
        endMs: newEnd,
        photoIds: List<String>.unmodifiable(ids),
        photoTimesMs: List<int>.unmodifiable(times),
      );
    }

    // 退化路径：没有桶内时间，只能按「比 startMs 小就前插，否则追加」。
    final List<String> ids =
        t <= e.startMs ? <String>[id, ...e.photoIds] : <String>[...e.photoIds, id];
    return AlbumEvent(
      index: index,
      startMs: newStart,
      endMs: newEnd,
      photoIds: List<String>.unmodifiable(ids),
    );
  }

  /// 把相邻两桶连成一桶，并把新照片（时间 t）插在两者之间。
  /// 调用前提：ev[i].endMs < t < ev[i+1].startMs，因此 (时间, id) 序必然是 a + 新照片 + b。
  static AlbumEvent _mergeWithPhoto(
    AlbumEvent a,
    AlbumEvent b,
    int index,
    String id,
    int t,
  ) {
    final List<String> ids = <String>[...a.photoIds, id, ...b.photoIds];
    final List<int> times;
    if (a.photoTimesMs.length == a.photoIds.length &&
        b.photoTimesMs.length == b.photoIds.length) {
      times = <int>[...a.photoTimesMs, t, ...b.photoTimesMs];
    } else {
      times = const <int>[];
    }
    return AlbumEvent(
      index: index,
      startMs: a.startMs,
      endMs: b.endMs,
      photoIds: List<String>.unmodifiable(ids),
      photoTimesMs: List<int>.unmodifiable(times),
    );
  }

  static AlbumEvent _merge(AlbumEvent a, AlbumEvent b, int index) {
    final List<String> ids = <String>[...a.photoIds, ...b.photoIds];
    final List<int> times;
    if (a.photoTimesMs.length == a.photoIds.length &&
        b.photoTimesMs.length == b.photoIds.length) {
      times = <int>[...a.photoTimesMs, ...b.photoTimesMs];
    } else {
      times = const <int>[];
    }
    return AlbumEvent(
      index: index,
      startMs: a.startMs <= b.startMs ? a.startMs : b.startMs,
      endMs: a.endMs >= b.endMs ? a.endMs : b.endMs,
      photoIds: List<String>.unmodifiable(ids),
      photoTimesMs: List<int>.unmodifiable(times),
    );
  }

  static EventBucketResult _wrap(
    EventBucketResult prev,
    List<AlbumEvent> events,
  ) {
    return EventBucketResult(
      events: List<AlbumEvent>.unmodifiable(events),
      unassignedIds: prev.unassignedIds,
    );
  }
}

/// 标准库没有 CivilDate，用私有不可变小类替代。
class _CivilDate {
  final int year;
  final int month;
  final int day;
  const _CivilDate(this.year, this.month, this.day);
}
