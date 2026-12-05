// file: lib/core/time/repeat_rule.dart
/// 纯 Dart「墙钟」重复规则求解器（TH-139）。
///
/// 硬约束：
///   * 只依赖 Dart 核心库，不 import Flutter，也不 import 任何平台/异步库（io、async）；
///   * 不接触宿主提供的日期时刻类型，一切日期运算走「民用历元日」
///     （Howard Hinnant 的 days_from_civil / civil_from_days）；
///   * 全路径不抛任何异常，非法输入降级为「拒绝 + 累加 badInputs」。
///
/// 时间参数统一是「int 毫秒时间戳」，语义是**墙钟读数**（把时间戳的
/// UTC 拆解结果当作墙上时钟用），本层不做任何时区换算，因此也不存在夏令时漂移。
library;

// ---------------------------------------------------------------------------
// 常量
// ---------------------------------------------------------------------------

const int _msPerSecond = 1000;
const int _msPerMinute = 60 * 1000;
const int _msPerHour = 60 * 60 * 1000;
const int _msPerDay = 24 * 60 * 60 * 1000;

/// 2^53 - 1：dart2js 下超过此值的整数会丢精度，一律拒绝。
const int _maxSafeMs = 9007199254740991;

/// daily / weekly 单次求值最多向后探查的天数（规则 7）。
const int _maxScanDays = 400;

/// monthly 单次求值最多向后探查的月数（规则 7）。
const int _maxScanMonths = 24;

/// expandBetween 未指定 maxCount 时的硬上限，防调用方写出无界循环。
const int _hardMaxPoints = 100000;

/// expandBetween 迭代硬上限（含空转保护）。
const int _maxIterations = 200000;

/// 向下取整除法（Dart 的 `~/` 向零截断，民用历算法需要 floor）。
int _floorDiv(int a, int b) {
  final int q = a ~/ b;
  if (q * b == a) {
    return q;
  }
  return (a < 0) == (b < 0) ? q : q - 1;
}

String _pad(int value, int width) {
  final bool negative = value < 0;
  String digits = (negative ? -value : value).toString();
  while (digits.length < width) {
    digits = '0$digits';
  }
  return negative ? '-$digits' : digits;
}

// ---------------------------------------------------------------------------
// 民用历
// ---------------------------------------------------------------------------

/// 一个「年/月/日」三元组，没有时区概念。
class CivilDate implements Comparable<CivilDate> {
  const CivilDate(this.year, this.month, this.day);

  final int year;
  final int month;
  final int day;

  /// `YYYY-MM-DD`，仅用于日志与断言可读性。
  String toIsoDate() => '${_pad(year, 4)}-${_pad(month, 2)}-${_pad(day, 2)}';

  @override
  int compareTo(CivilDate other) {
    if (year != other.year) {
      return year < other.year ? -1 : 1;
    }
    if (month != other.month) {
      return month < other.month ? -1 : 1;
    }
    if (day != other.day) {
      return day < other.day ? -1 : 1;
    }
    return 0;
  }

  @override
  bool operator ==(Object other) =>
      other is CivilDate &&
      other.year == year &&
      other.month == month &&
      other.day == day;

  @override
  int get hashCode => Object.hash(year, month, day);

  @override
  String toString() => 'CivilDate(${toIsoDate()})';
}

/// 民用历算术。全部是纯函数，不做任何 I/O，也不会抛异常。
class CivilCalendar {
  const CivilCalendar._();

  static bool isLeapYear(int year) =>
      (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;

  /// 返回该月天数；非法月份返回 0（不抛异常）。
  static int daysInMonth(int year, int month) {
    switch (month) {
      case 1:
      case 3:
      case 5:
      case 7:
      case 8:
      case 10:
      case 12:
        return 31;
      case 4:
      case 6:
      case 9:
      case 11:
        return 30;
      case 2:
        return isLeapYear(year) ? 29 : 28;
      default:
        return 0;
    }
  }

  /// Hinnant `days_from_civil`：返回相对 1970-01-01 的天数，可为负。
  static int daysFromCivil(int year, int month, int day) {
    final int y = month <= 2 ? year - 1 : year;
    final int era = _floorDiv(y, 400);
    final int yoe = y - era * 400; // [0, 399]
    final int mp = month > 2 ? month - 3 : month + 9; // 3 月为 0
    final int doy = (153 * mp + 2) ~/ 5 + day - 1; // [0, 365]
    final int doe = yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy; // [0, 146096]
    return era * 146097 + doe - 719468;
  }

  /// Hinnant `civil_from_days`：`daysFromCivil` 的严格逆运算（含负数）。
  static CivilDate civilFromDays(int daysSinceEpoch) {
    final int z = daysSinceEpoch + 719468;
    final int era = _floorDiv(z, 146097);
    final int doe = z - era * 146097; // [0, 146096]
    final int yoe =
        (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365; // [0, 399]
    final int y = yoe + era * 400;
    final int doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100); // [0, 365]
    final int mp = (5 * doy + 2) ~/ 153; // [0, 11]
    final int d = doy - (153 * mp + 2) ~/ 5 + 1; // [1, 31]
    final int m = mp < 10 ? mp + 3 : mp - 9; // [1, 12]
    return CivilDate(m <= 2 ? y + 1 : y, m, d);
  }

  /// 1970-01-01 是星期四，故星期一 = 1 … 星期日 = 7。
  static int weekdayFromDays(int daysSinceEpoch) {
    final int w = (daysSinceEpoch + 3) % 7; // Dart 的 % 对负数也返回 [0, 6]
    return w + 1;
  }

  /// 连续月份序号，用于 monthly 的整数推进（不依赖年/月的进位）。
  static int monthIndex(int year, int month) => year * 12 + (month - 1);
}

// ---------------------------------------------------------------------------
// 墙钟时刻
// ---------------------------------------------------------------------------

/// 墙钟读数：`(y, m, d) + (h, mi, s, ms)`。
class WallClock {
  const WallClock({
    required this.year,
    required this.month,
    required this.day,
    this.hour = 0,
    this.minute = 0,
    this.second = 0,
    this.millisecond = 0,
  });

  /// 把毫秒时间戳拆成墙钟读数。负时间戳（1970 之前）同样正确。
  factory WallClock.fromEpochMillis(int epochMs) {
    final int days = _floorDiv(epochMs, _msPerDay);
    int rest = epochMs - days * _msPerDay; // [0, 86399999]
    final CivilDate date = CivilCalendar.civilFromDays(days);
    final int hour = rest ~/ _msPerHour;
    rest -= hour * _msPerHour;
    final int minute = rest ~/ _msPerMinute;
    rest -= minute * _msPerMinute;
    final int second = rest ~/ _msPerSecond;
    rest -= second * _msPerSecond;
    return WallClock(
      year: date.year,
      month: date.month,
      day: date.day,
      hour: hour,
      minute: minute,
      second: second,
      millisecond: rest,
    );
  }

  final int year;
  final int month;
  final int day;
  final int hour;
  final int minute;
  final int second;
  final int millisecond;

  /// 距 1970-01-01 的天数（可为负）。
  int get daysSinceEpoch =>
      CivilCalendar.daysFromCivil(year, month, day);

  /// 当天的毫秒偏移，`[0, 86399999]`。
  int get millisecondsOfDay =>
      hour * _msPerHour +
      minute * _msPerMinute +
      second * _msPerSecond +
      millisecond;

  /// 星期一 = 1 … 星期日 = 7。
  int get weekday => CivilCalendar.weekdayFromDays(daysSinceEpoch);

  /// 还原成毫秒时间戳（墙钟语义）。
  int get epochMillis => daysSinceEpoch * _msPerDay + millisecondsOfDay;

  /// `YYYY-MM-DD`，只取日期部分。
  String toIsoDate() => '${_pad(year, 4)}-${_pad(month, 2)}-${_pad(day, 2)}';

  String toIsoString() =>
      '${_pad(year, 4)}-${_pad(month, 2)}-${_pad(day, 2)}'
      'T${_pad(hour, 2)}:${_pad(minute, 2)}:${_pad(second, 2)}'
      '.${_pad(millisecond, 3)}';

  @override
  bool operator ==(Object other) =>
      other is WallClock &&
      other.year == year &&
      other.month == month &&
      other.day == day &&
      other.hour == hour &&
      other.minute == minute &&
      other.second == second &&
      other.millisecond == millisecond;

  @override
  int get hashCode => Object.hash(
        year,
        month,
        day,
        hour,
        minute,
        second,
        millisecond,
      );

  @override
  String toString() => 'WallClock(${toIsoString()})';
}

// ---------------------------------------------------------------------------
// 规则
// ---------------------------------------------------------------------------

/// 规则类型。
enum RepeatKind {
  /// 每 `interval` 天，时刻取锚点时分秒毫秒。
  daily,

  /// 每 `interval` 周，星期几默认取锚点那天的星期几。
  weekly,

  /// 每 `interval` 月，日号默认取锚点那天的日号；超月夹取到月末。
  monthly,
}

/// 构造结果：成功带 [rule]，失败带 [error]（字符串，不抛异常）。
class RepeatRuleResult {
  const RepeatRuleResult.ok(RepeatRule this.rule, this.badInputs)
      : error = null;

  const RepeatRuleResult.fail(String this.error, this.badInputs) : rule = null;

  final RepeatRule? rule;
  final String? error;

  /// 构造期被降级/修正的输入个数（目前只有 interval 回落会 +1）。
  final int badInputs;

  bool get ok => rule != null;
}

/// 不可变规则值对象。**不持有 anchor**：锚点属于求解上下文。
class RepeatRule {
  const RepeatRule._(
    this.kind,
    this.interval,
    this.byWeekday,
    this.byMonthDay,
    this.badInputs,
  );

  final RepeatKind kind;

  /// 每 N 个周期，>= 1（非法输入回落 1 并计 badInputs）。
  final int interval;

  /// 星期几集合，升序去重，`1..7`；空表示"按锚点那天的星期几"。
  final List<int> byWeekday;

  /// 月度日号，`1..31`；null 表示"按锚点那天的日号"。
  final int? byMonthDay;

  /// 构造期累计的坏输入数（interval 回落）。
  final int badInputs;

  /// 唯一的构造入口：校验失败返回失败原因串，不做"过滤坏项继续跑"。
  static RepeatRuleResult tryCreate({
    required RepeatKind kind,
    num interval = 1,
    List<int> byWeekday = const <int>[],
    num? byMonthDay,
  }) {
    int bad = 0;

    // --- interval：非法一律回落 1 并计数（规则 10 前半） ---
    int safeInterval = 1;
    if (interval is int) {
      if (interval <= 0) {
        bad += 1;
      } else {
        safeInterval = interval;
      }
    } else {
      final double d = interval.toDouble();
      if (!d.isFinite || d <= 0 || d != d.truncateToDouble()) {
        bad += 1;
      } else {
        safeInterval = d.toInt();
      }
    }

    // --- byMonthDay：越界即整条规则非法（规则 10 后半） ---
    int? safeMonthDay;
    if (byMonthDay != null) {
      final double d = byMonthDay.toDouble();
      if (!d.isFinite || d != d.truncateToDouble() || d < 1 || d > 31) {
        return RepeatRuleResult.fail(
          'byMonthDay 必须是 1..31 的整数，收到 $byMonthDay',
          bad,
        );
      }
      safeMonthDay = d.toInt();
    }

    // --- byWeekday：任一项越界即整条规则非法 ---
    final List<int> weekdays = <int>[];
    for (final int wd in byWeekday) {
      if (wd < 1 || wd > 7) {
        return RepeatRuleResult.fail(
          'byWeekday 必须是 1..7（周一=1…周日=7），收到 $wd',
          bad,
        );
      }
      weekdays.add(wd);
    }
    weekdays.sort();
    final List<int> uniqueWeekdays = <int>[];
    for (final int wd in weekdays) {
      if (uniqueWeekdays.isEmpty || uniqueWeekdays.last != wd) {
        uniqueWeekdays.add(wd);
      }
    }

    return RepeatRuleResult.ok(
      RepeatRule._(
        kind,
        safeInterval,
        List<int>.unmodifiable(uniqueWeekdays),
        safeMonthDay,
        bad,
      ),
      bad,
    );
  }

  @override
  String toString() {
    final String wd = byWeekday.isEmpty ? 'anchor-weekday' : byWeekday.join(',');
    final String dom = byMonthDay == null ? 'anchor-dom' : '$byMonthDay';
    return 'RepeatRule(${kind.name}, interval=$interval, '
        'byWeekday=[$wd], byMonthDay=$dom)';
  }
}

// ---------------------------------------------------------------------------
// 求解结果
// ---------------------------------------------------------------------------

/// 错过补偿点：`nowMs` 之前最近的一个触发点 + 迟到时长。
class CatchUpPoint {
  const CatchUpPoint(this.atMs, this.lateByMs);

  /// 补偿的触发点（墙钟毫秒时间戳）。
  final int atMs;

  /// `nowMs - atMs`，恒 >= 0。
  final int lateByMs;

  @override
  bool operator ==(Object other) =>
      other is CatchUpPoint &&
      other.atMs == atMs &&
      other.lateByMs == lateByMs;

  @override
  int get hashCode => Object.hash(atMs, lateByMs);

  @override
  String toString() => 'CatchUpPoint($atMs, late=$lateByMs)';
}

// ---------------------------------------------------------------------------
// 求解器
// ---------------------------------------------------------------------------

/// 无状态求解器：只持有 `(rule, anchor)`，**不记录"上次算到哪"**。
///
/// 三个可变字段（[badInputs] / [exhausted] / [truncated]）是**每次调用的诊断输出**，
/// 每次调用开头会被重置；它们不参与求解，也不影响幂等性。
class RepeatSolver {
  RepeatSolver(this.rule, this.anchorMs);

  final RepeatRule rule;
  final int anchorMs;

  /// 锚点的墙钟读数（懒初始化，纯算术语义，不触达系统时钟）。
  late final WallClock anchor = WallClock.fromEpochMillis(anchorMs);

  /// 本次调用中"被拒绝/被修正"的输入个数（构造期回落也会计入）。
  int badInputs = 0;

  /// 上一次 `nextAfter` / `expandBetween` 是否因探查上限而无解。
  bool exhausted = false;

  /// 上一次 `expandBetween` 是否因 `maxCount` 提前停止。
  bool truncated = false;

  late final List<int> _effectiveWeekdays = rule.byWeekday.isNotEmpty
      ? rule.byWeekday
      : List<int>.unmodifiable(<int>[anchor.weekday]);

  /// 输入校验：NaN / Infinity / 负数 / 超出 2^53-1 全部拒绝（规则 12）。
  static int? sanitizeMs(num value) {
    int ms;
    if (value is int) {
      ms = value;
    } else {
      final double d = value.toDouble();
      if (!d.isFinite || d != d.truncateToDouble()) {
        return null;
      }
      if (d < 0 || d > _maxSafeMs.toDouble()) {
        return null;
      }
      ms = d.toInt();
    }
    if (ms < 0 || ms > _maxSafeMs) {
      return null;
    }
    return ms;
  }

  bool get _anchorUsable => anchorMs >= 0 && anchorMs <= _maxSafeMs;

  void _resetDiagnostics() {
    badInputs = rule.badInputs;
    exhausted = false;
    truncated = false;
  }

  // -- 公开 API ------------------------------------------------------------

  /// 严格大于 [fromMs] 的下一个触发点；`null` 表示探查上限内无解（或输入被拒）。
  int? nextAfter(num fromMs) {
    _resetDiagnostics();
    final int? from = sanitizeMs(fromMs);
    if (from == null || !_anchorUsable) {
      badInputs += 1;
      return null;
    }
    final int? hit = _scan(from, strict: true);
    if (hit == null) {
      exhausted = true;
    }
    return hit;
  }

  /// `[fromMs, toMs]` 闭区间内全部触发点，严格升序、不可修改。
  List<int> expandBetween(num fromMs, num toMs, {num? maxCount}) {
    _resetDiagnostics();
    final int? from = sanitizeMs(fromMs);
    final int? to = sanitizeMs(toMs);
    if (from == null || to == null || !_anchorUsable) {
      badInputs += 1;
      return List<int>.unmodifiable(const <int>[]);
    }

    int cap = _hardMaxPoints;
    if (maxCount != null) {
      final double mc = maxCount.toDouble();
      if (!mc.isFinite || mc <= 0) {
        truncated = true;
        return List<int>.unmodifiable(const <int>[]);
      }
      cap = mc.truncate();
      if (cap < 1) {
        truncated = true;
        return List<int>.unmodifiable(const <int>[]);
      }
      if (cap > _hardMaxPoints) {
        cap = _hardMaxPoints;
      }
    }

    final List<int> out = <int>[];
    int cursor = from;
    bool strict = false; // 首轮包含 fromMs 本身
    for (int guard = 0; guard < _maxIterations; guard++) {
      if (out.length >= cap) {
        truncated = true;
        break;
      }
      final int? hit = _scan(cursor, strict: strict);
      if (hit == null) {
        exhausted = true;
        break;
      }
      if (hit > to) {
        break;
      }
      out.add(hit);
      cursor = hit;
      strict = true;
    }
    return List<int>.unmodifiable(out);
  }

  /// 错过补偿：只给 `nowMs` 之前（含等于）最近的一个触发点，绝不返回一串。
  CatchUpPoint? catchUp(num nowMs) {
    _resetDiagnostics();
    final int? now = sanitizeMs(nowMs);
    if (now == null || !_anchorUsable) {
      badInputs += 1;
      return null;
    }
    final int? at = _previousAtOrBefore(now);
    if (at == null) {
      return null;
    }
    return CatchUpPoint(at, now - at);
  }

  // -- 向前扫描 ------------------------------------------------------------

  int? _scan(int from, {required bool strict}) {
    switch (rule.kind) {
      case RepeatKind.daily:
        return _scanDaily(from, strict);
      case RepeatKind.weekly:
        return _scanWeekly(from, strict);
      case RepeatKind.monthly:
        return _scanMonthly(from, strict);
    }
  }

  int? _scanDaily(int from, bool strict) {
    final WallClock fromClock = WallClock.fromEpochMillis(from);
    final int fromDay = fromClock.daysSinceEpoch;
    final int anchorDay = anchor.daysSinceEpoch;
    final int anchorTod = anchor.millisecondsOfDay;
    final int baseDay = fromDay > anchorDay ? fromDay : anchorDay;

    int k = _floorDiv(fromDay - anchorDay, rule.interval);
    if (k < 0) {
      k = 0; // 规则自锚点起生效，锚点之前不触发
    }
    for (int guard = 0; guard < 8; guard++) {
      final int candDay = anchorDay + k * rule.interval;
      final int cand = candDay * _msPerDay + anchorTod;
      final bool hit = strict ? cand > from : cand >= from;
      if (hit && cand >= anchorMs) {
        if (candDay - baseDay > _maxScanDays) {
          return null; // 探查上限耗尽
        }
        return cand;
      }
      k += 1;
    }
    return null;
  }

  int? _scanWeekly(int from, bool strict) {
    final WallClock fromClock = WallClock.fromEpochMillis(from);
    final int fromDay = fromClock.daysSinceEpoch;
    final int anchorDay = anchor.daysSinceEpoch;
    final int anchorTod = anchor.millisecondsOfDay;
    final int baseDay = fromDay > anchorDay ? fromDay : anchorDay;
    final List<int> weekdays = _effectiveWeekdays;
    final int anchorWeekStart = anchorDay - (anchor.weekday - 1);

    int k = _floorDiv(_floorDiv(fromDay - anchorWeekStart, 7), rule.interval);
    if (k < 0) {
      k = 0;
    }
    for (int guard = 0; guard < 256; guard++) {
      final int weekStart = anchorWeekStart + k * 7 * rule.interval;
      for (final int wd in weekdays) {
        final int candDay = weekStart + (wd - 1);
        final int cand = candDay * _msPerDay + anchorTod;
        final bool hit = strict ? cand > from : cand >= from;
        if (hit && cand >= anchorMs) {
          if (candDay - baseDay > _maxScanDays) {
            return null;
          }
          return cand;
        }
      }
      k += 1;
    }
    return null;
  }

  int? _scanMonthly(int from, bool strict) {
    final WallClock fromClock = WallClock.fromEpochMillis(from);
    final int fromMI =
        CivilCalendar.monthIndex(fromClock.year, fromClock.month);
    final int anchorMI = CivilCalendar.monthIndex(anchor.year, anchor.month);
    final int anchorTod = anchor.millisecondsOfDay;
    final int dom = rule.byMonthDay ?? anchor.day;
    final int baseMI = fromMI > anchorMI ? fromMI : anchorMI;

    int k = _floorDiv(fromMI - anchorMI, rule.interval);
    if (k < 0) {
      k = 0;
    }
    for (int guard = 0; guard < 256; guard++) {
      final int mi = anchorMI + k * rule.interval;
      final int year = _floorDiv(mi, 12);
      final int month = mi - year * 12 + 1;
      final int dim = CivilCalendar.daysInMonth(year, month);
      final int day = dom <= dim ? dom : dim; // 月末夹取（规则 3）
      final int cand =
          CivilCalendar.daysFromCivil(year, month, day) * _msPerDay + anchorTod;
      final bool hit = strict ? cand > from : cand >= from;
      if (hit && cand >= anchorMs) {
        if (mi - baseMI > _maxScanMonths) {
          return null;
        }
        return cand;
      }
      k += 1;
    }
    return null;
  }

  // -- 向后扫描（catchUp 专用） --------------------------------------------

  int? _previousAtOrBefore(int now) {
    switch (rule.kind) {
      case RepeatKind.daily:
        return _previousDaily(now);
      case RepeatKind.weekly:
        return _previousWeekly(now);
      case RepeatKind.monthly:
        return _previousMonthly(now);
    }
  }

  int? _previousDaily(int now) {
    final WallClock nowClock = WallClock.fromEpochMillis(now);
    final int nowDay = nowClock.daysSinceEpoch;
    final int anchorDay = anchor.daysSinceEpoch;
    final int anchorTod = anchor.millisecondsOfDay;

    int k = _floorDiv(nowDay - anchorDay, rule.interval);
    if (k < 0) {
      k = 0;
    }
    for (int guard = 0; guard < 4; guard++) {
      final int cand = (anchorDay + k * rule.interval) * _msPerDay + anchorTod;
      if (cand <= now && cand >= anchorMs) {
        return cand;
      }
      k -= 1;
      if (k < 0) {
        return null;
      }
    }
    return null;
  }

  int? _previousWeekly(int now) {
    final WallClock nowClock = WallClock.fromEpochMillis(now);
    final int nowDay = nowClock.daysSinceEpoch;
    final int anchorDay = anchor.daysSinceEpoch;
    final int anchorTod = anchor.millisecondsOfDay;
    final List<int> weekdays = _effectiveWeekdays;
    final int anchorWeekStart = anchorDay - (anchor.weekday - 1);

    int k = _floorDiv(_floorDiv(nowDay - anchorWeekStart, 7), rule.interval);
    if (k < 0) {
      k = 0;
    }
    for (int guard = 0; guard < 8; guard++) {
      final int weekStart = anchorWeekStart + k * 7 * rule.interval;
      for (int i = weekdays.length - 1; i >= 0; i--) {
        final int cand = (weekStart + weekdays[i] - 1) * _msPerDay + anchorTod;
        if (cand <= now && cand >= anchorMs) {
          return cand;
        }
      }
      k -= 1;
      if (k < 0) {
        return null;
      }
    }
    return null;
  }

  int? _previousMonthly(int now) {
    final WallClock nowClock = WallClock.fromEpochMillis(now);
    final int nowMI = CivilCalendar.monthIndex(nowClock.year, nowClock.month);
    final int anchorMI = CivilCalendar.monthIndex(anchor.year, anchor.month);
    final int anchorTod = anchor.millisecondsOfDay;
    final int dom = rule.byMonthDay ?? anchor.day;

    int k = _floorDiv(nowMI - anchorMI, rule.interval);
    if (k < 0) {
      k = 0;
    }
    for (int guard = 0; guard < 8; guard++) {
      final int mi = anchorMI + k * rule.interval;
      final int year = _floorDiv(mi, 12);
      final int month = mi - year * 12 + 1;
      final int dim = CivilCalendar.daysInMonth(year, month);
      final int day = dom <= dim ? dom : dim;
      final int cand =
          CivilCalendar.daysFromCivil(year, month, day) * _msPerDay + anchorTod;
      if (cand <= now && cand >= anchorMs) {
        return cand;
      }
      k -= 1;
      if (k < 0) {
        return null;
      }
    }
    return null;
  }
}
