// file: lib/core/sanitize/sanitizer.dart

/// 一处降级的原因。既能给人看（message），也能给程序判（kind）。
enum SanitizeKind {
  ok,          // 原值合法，没改
  missing,     // 字段缺失 / null
  wrongType,   // 类型不对（字符串给数字字段等）
  notFinite,   // NaN / Infinity
  outOfRange,  // 超范围，已夹紧
  negative,    // 负数，已钳 0
  tooLong,     // 超长，已截断（可能截断在代理对中间）
  emptyPool,   // 候选集合为空，用默认值
}

class SanitizeOutcome<T> {
  final T value;            // 一定可用的安全值
  final SanitizeKind kind;  // ok 表示原值未改
  final String detail;      // 一句话说明（中文，给日志/调试用）
  const SanitizeOutcome(this.value, this.kind, this.detail);
  bool get wasClean => kind == SanitizeKind.ok;
}

/// 2^53：超过它 double 与整数不再一一对应，禁止调用 toInt()。
const int _maxSafeInteger = 9007199254740992;

/// 稳定英文短名：中文名不稳定，不能拿来做日志键或快照字段。
String kindName(SanitizeKind k) {
  switch (k) {
    case SanitizeKind.ok:
      return 'ok';
    case SanitizeKind.missing:
      return 'missing';
    case SanitizeKind.wrongType:
      return 'wrong-type';
    case SanitizeKind.notFinite:
      return 'not-finite';
    case SanitizeKind.outOfRange:
      return 'out-of-range';
    case SanitizeKind.negative:
      return 'negative';
    case SanitizeKind.tooLong:
      return 'too-long';
    case SanitizeKind.emptyPool:
      return 'empty-pool';
  }
}

int _severity(SanitizeKind k) {
  // 严重度写死：ok < missing < wrongType < notFinite < outOfRange < negative < tooLong < emptyPool
  switch (k) {
    case SanitizeKind.ok:
      return 0;
    case SanitizeKind.missing:
      return 1;
    case SanitizeKind.wrongType:
      return 2;
    case SanitizeKind.notFinite:
      return 3;
    case SanitizeKind.outOfRange:
      return 4;
    case SanitizeKind.negative:
      return 5;
    case SanitizeKind.tooLong:
      return 6;
    case SanitizeKind.emptyPool:
      return 7;
  }
}

/// 一组降级里取最严重的一个；空集合返回 ok。
SanitizeKind worstOf(Iterable<SanitizeKind> kinds) {
  var worst = SanitizeKind.ok;
  for (final k in kinds) {
    if (_severity(k) > _severity(worst)) worst = k;
  }
  return worst;
}

/// 数值 → [0,1] 闭区间。只接受 num（含 int）；String 宽容解析但仍报类型不对。
SanitizeOutcome<double> asFraction(Object? raw, {double fallback = 0.0}) {
  if (raw == null) {
    return SanitizeOutcome<double>(fallback, SanitizeKind.missing, '字段缺失，落 fallback=$fallback');
  }
  double v;
  var kind = SanitizeKind.ok;
  if (raw is num) {
    v = raw.toDouble();
  } else if (raw is String) {
    final parsed = double.tryParse(raw);
    if (parsed == null) {
      return SanitizeOutcome<double>(fallback, SanitizeKind.wrongType, '字符串无法解析为数值，落 fallback=$fallback');
    }
    v = parsed;
    kind = SanitizeKind.wrongType;
  } else {
    return SanitizeOutcome<double>(fallback, SanitizeKind.wrongType, '类型不是 num/String，落 fallback=$fallback');
  }
  // 顺序铁律：先 isFinite 再判范围。double.tryParse('NaN') 会成功返回 NaN 而不是 null，
  // 若先比较范围，NaN（以及 Infinity）会被当合法值放过去。
  if (!v.isFinite) {
    return SanitizeOutcome<double>(fallback, SanitizeKind.notFinite, 'NaN/Infinity 非有限，落 fallback=$fallback');
  }
  if (v < 0.0) {
    return SanitizeOutcome<double>(0.0, SanitizeKind.outOfRange, '低于下界 0，夹紧到 0.0');
  }
  if (v > 1.0) {
    return SanitizeOutcome<double>(1.0, SanitizeKind.outOfRange, '高于上界 1，夹紧到 1.0');
  }
  final detail = kind == SanitizeKind.ok ? '原值合法，未改' : '字符串宽容解析为 $v，值可用但类型不对';
  return SanitizeOutcome<double>(v, kind, detail);
}

/// 整数规范化。double 非整值向零截断；超 2^53 直接落 fallback，绝不 toInt()。
SanitizeOutcome<int> asInt(Object? raw, {int fallback = 0, int? min, int? max}) {
  if (raw == null) {
    return SanitizeOutcome<int>(fallback, SanitizeKind.missing, '字段缺失，落 fallback=$fallback');
  }
  num n;
  var kind = SanitizeKind.ok;
  var detail = '原值合法，未改';
  if (raw is int) {
    n = raw;
  } else if (raw is double) {
    if (!raw.isFinite) {
      // NaN.toInt() 在 VM 上抛 UnsupportedError，Web 上语义又不同，必须在 toInt 之前挡住。
      return SanitizeOutcome<int>(fallback, SanitizeKind.notFinite, 'NaN/Infinity 不能安全转 int，落 fallback=$fallback');
    }
    if (raw.abs() > _maxSafeInteger) {
      return SanitizeOutcome<int>(fallback, SanitizeKind.outOfRange, '绝对值超 2^53，落 fallback（Web 大整数 toInt 语义不同）');
    }
    n = raw;
  } else if (raw is String) {
    final parsedInt = int.tryParse(raw);
    if (parsedInt != null) {
      n = parsedInt;
    } else {
      final parsedDouble = double.tryParse(raw);
      if (parsedDouble == null || !parsedDouble.isFinite || parsedDouble.abs() > _maxSafeInteger) {
        return SanitizeOutcome<int>(fallback, SanitizeKind.wrongType, '字符串无法安全解析为 int，落 fallback=$fallback');
      }
      n = parsedDouble;
    }
    kind = SanitizeKind.wrongType;
    detail = '字符串宽容解析，值可用但类型不对';
  } else {
    return SanitizeOutcome<int>(fallback, SanitizeKind.wrongType, '类型不是 num/String，落 fallback=$fallback');
  }

  var v = n.toInt(); // 已排除 NaN/Infinity/超 2^53；double 在此向零截断，不是向下取整
  if (n is double && n != n.truncate()) {
    kind = worstOf(<SanitizeKind>[kind, SanitizeKind.outOfRange]);
    // 向零 = 负数往大走：-11.7 → -11，而不是 -12。
    detail = '非整值向零截断为 $v（3.7→3，-11.7→-11，负数往大走）';
  }
  if (min != null && v < min) {
    v = min;
    kind = worstOf(<SanitizeKind>[kind, SanitizeKind.outOfRange]);
    detail = '低于 min=$min，夹紧到 $min';
  }
  if (max != null && v > max) {
    v = max;
    kind = worstOf(<SanitizeKind>[kind, SanitizeKind.outOfRange]);
    detail = '高于 max=$max，夹紧到 $max';
  }
  return SanitizeOutcome<int>(v, kind, detail);
}

/// 文本规范化。num/bool 宁可 toString 留数据；超长按 UTF-16 unit 截断且不切代理对。
SanitizeOutcome<String> asText(Object? raw, {String fallback = '', int maxChars = 256}) {
  if (raw == null) {
    return SanitizeOutcome<String>(fallback, SanitizeKind.missing, '字段缺失，落 fallback');
  }
  String s;
  var kind = SanitizeKind.ok;
  var detail = '原值合法，未改';
  if (raw is String) {
    s = raw;
  } else if (raw is num || raw is bool) {
    s = raw.toString();
    kind = SanitizeKind.wrongType;
    detail = '非 String 但可 toString，保留数据';
  } else {
    return SanitizeOutcome<String>(fallback, SanitizeKind.wrongType, '类型不可安全转文本，落 fallback');
  }
  if (s.length > maxChars) {
    var cut = maxChars < 0 ? 0 : maxChars; // 负的 maxChars 也不能越界抛异常
    if (cut > 0) {
      final unit = s.codeUnitAt(cut - 1);
      // 切在高低代理之间会产出替换字符 U+FFFD：cut-1 是高位代理(0xD800..0xDBFF)就回退一位。
      if (unit >= 0xD800 && unit <= 0xDBFF) cut -= 1;
    }
    s = s.substring(0, cut);
    kind = worstOf(<SanitizeKind>[kind, SanitizeKind.tooLong]);
    detail = '超过 $maxChars 个 UTF-16 unit，截断到 $cut';
  }
  return SanitizeOutcome<String>(s, kind, detail);
}

/// 开区间量（宽高比等）。合法域是 (minOpen, +∞)，不是闭区间。
SanitizeOutcome<double> asPositive(double raw, {double fallback = 1.0, double minOpen = 0.0}) {
  // 开区间不能用闭区间判断，0.0 是脏值不是极小值，必须落 fallback。
  if (!raw.isFinite) {
    return SanitizeOutcome<double>(fallback, SanitizeKind.notFinite, '非有限，落 fallback=$fallback');
  }
  if (raw <= minOpen) {
    return SanitizeOutcome<double>(fallback, SanitizeKind.outOfRange, '落在开区间下界外（含 0.0），落 fallback=$fallback');
  }
  return SanitizeOutcome<double>(raw, SanitizeKind.ok, '原值在开区间内，未改');
}

/// 时间戳毫秒。先走 asInt，再挡负数与未来时间；时钟只由调用方传入。
SanitizeOutcome<int> asTimestampMs(Object? raw, {int nowMs = 0, int fallback = 0, int maxFutureMs = 86400000}) {
  final base = asInt(raw, fallback: fallback);
  final v = base.value;
  if (v < 0) {
    return SanitizeOutcome<int>(fallback, SanitizeKind.negative, '时间戳为负，落 fallback=$fallback');
  }
  // 禁止内部 DateTime.now()：nowMs 必须由调用方传，保证纯函数与可单测。
  final upper = nowMs + maxFutureMs;
  if (v > upper) {
    // 时钟漂移的数据很常见，夹到上限而不是丢弃，否则「最近删除」列表会被清空。
    return SanitizeOutcome<int>(upper, SanitizeKind.outOfRange, '超过 nowMs+maxFutureMs=$upper，夹到上限');
  }
  return SanitizeOutcome<int>(v, base.kind, base.detail);
}
