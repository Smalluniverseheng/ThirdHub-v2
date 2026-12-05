// file: lib/core/format/number_format.dart
// TH-165 纯 Dart、零依赖的数字与单位格式化器。
// 设计要点：舍入一律在十进制字符串上完成；任何舍入/进位之后都重新拆分整数与小数再分组；
// 所有异常输入都返回确定字符串，不抛异常。

/// 舍入语义。默认 [RoundMode.halfEven]（十进制半位取偶）。
/// 注意：Dart 的 num.round() 是"半位远离零"，因此这里不调用它。
enum RoundMode { halfUp, halfEven, truncate }

/// 不可变格式规格。
class NumberSpec {
  final int intDigits;
  final int fracDigits;
  final String groupSep;
  final String decimalSep;
  final int firstGroup;
  final int restGroup;
  final RoundMode round;
  final bool stripTrailingZeros;
  final bool keepNegativeZero;

  const NumberSpec({
    this.intDigits = 0,
    this.fracDigits = 2,
    this.groupSep = ',',
    this.decimalSep = '.',
    this.firstGroup = 3,
    this.restGroup = 3,
    this.round = RoundMode.halfEven,
    this.stripTrailingZeros = false,
    this.keepNegativeZero = false,
  });

  factory NumberSpec.compact() => const NumberSpec();

  factory NumberSpec.indian() => const NumberSpec(firstGroup: 3, restGroup: 2);

  /// 不分组档：restGroup=0 表示"不分组"，groupSep 仍非空以保持规格合法。
  factory NumberSpec.plain() =>
      const NumberSpec(groupSep: ',', decimalSep: '.', firstGroup: 3, restGroup: 0);

  bool get isValid =>
      intDigits >= 0 &&
      fracDigits >= 0 &&
      groupSep.isNotEmpty &&
      decimalSep.isNotEmpty &&
      firstGroup > 0;

  NumberSpec copyWith({
    int? intDigits,
    int? fracDigits,
    String? groupSep,
    String? decimalSep,
    int? firstGroup,
    int? restGroup,
    RoundMode? round,
    bool? stripTrailingZeros,
    bool? keepNegativeZero,
  }) {
    return NumberSpec(
      intDigits: intDigits ?? this.intDigits,
      fracDigits: fracDigits ?? this.fracDigits,
      groupSep: groupSep ?? this.groupSep,
      decimalSep: decimalSep ?? this.decimalSep,
      firstGroup: firstGroup ?? this.firstGroup,
      restGroup: restGroup ?? this.restGroup,
      round: round ?? this.round,
      stripTrailingZeros: stripTrailingZeros ?? this.stripTrailingZeros,
      keepNegativeZero: keepNegativeZero ?? this.keepNegativeZero,
    );
  }
}

/// 旁路诊断信息。对外暴露的列表始终是不可变视图。
class FormatNotes {
  final List<String> _items = <String>[];

  List<String> get values => List<String>.unmodifiable(_items);

  bool get isEmpty => _items.isEmpty;

  int get length => _items.length;

  void _add(String message) => _items.add(message);

  @override
  String toString() => values.toString();
}

void _note(FormatNotes? notes, String message) {
  if (notes != null) notes._add(message);
}

bool _isDigit(int code) => code >= 48 && code <= 57;

bool _allZero(String s) {
  for (int i = 0; i < s.length; i++) {
    if (s.codeUnitAt(i) != 48) return false;
  }
  return true;
}

bool _hasNonZero(String s) {
  for (int i = 0; i < s.length; i++) {
    if (s.codeUnitAt(i) > 48) return true;
  }
  return false;
}

String _zeros(int n) {
  if (n <= 0) return '';
  if (n > 100000) n = 100000;
  return '0' * n;
}

String _zeroString(bool negative, int keep) {
  final core = keep > 0 ? '0.' + _zeros(keep) : '0';
  return negative ? '-$core' : core;
}

/// 把 `1e+308` / `1.23e-7` 展开成普通十进制串，全程字符串运算，不经过 double。
String _expandExponent(String input) {
  int e = input.indexOf('e');
  if (e < 0) e = input.indexOf('E');
  if (e < 0) return input;
  final mantissa = input.substring(0, e);
  String expText = input.substring(e + 1);
  final expNegative = expText.startsWith('-');
  if (expText.startsWith('+') || expText.startsWith('-')) {
    expText = expText.substring(1);
  }
  final magnitude = int.tryParse(expText);
  if (magnitude == null) return mantissa;
  int exponent = expNegative ? -magnitude : magnitude;
  if (exponent > 100000) exponent = 100000;
  if (exponent < -100000) exponent = -100000;

  bool negative = false;
  String body = mantissa;
  if (body.startsWith('-')) {
    negative = true;
    body = body.substring(1);
  } else if (body.startsWith('+')) {
    body = body.substring(1);
  }
  final dot = body.indexOf('.');
  final intPart = dot < 0 ? body : body.substring(0, dot);
  final fracPart = dot < 0 ? '' : body.substring(dot + 1);
  final digits = intPart + fracPart;
  final point = intPart.length + exponent;
  String out;
  if (point <= 0) {
    out = '0.' + _zeros(-point) + digits;
  } else if (point >= digits.length) {
    out = digits + _zeros(point - digits.length);
  } else {
    out = digits.substring(0, point) + '.' + digits.substring(point);
  }
  return negative ? '-$out' : out;
}

/// 对纯十进制整数数字串加一，返回可能增长一位的新串。
String _addOne(String digits) {
  final bytes = List<int>.from(digits.codeUnits);
  for (int i = bytes.length - 1; i >= 0; i--) {
    if (bytes[i] < 57) {
      bytes[i] = bytes[i] + 1;
      return String.fromCharCodes(bytes);
    }
    bytes[i] = 48;
  }
  return '1' + String.fromCharCodes(bytes);
}

/// 在十进制字符串上舍入；keep=0 时不保留小数点和小数位。
/// [keepNegativeZero]=false 时把 `-0.00` 归一为 `0.00`。
String roundDecimal(
  String digits,
  int keep,
  RoundMode mode, {
  bool keepNegativeZero = false,
  FormatNotes? notes,
}) {
  if (keep < 0) {
    _note(notes, 'roundDecimal: keep<0 已按 0 处理');
    keep = 0;
  }
  if (keep > 100000) keep = 100000;
  String s = digits.trim();
  if (s.isEmpty || s == '-' || s == '+') return _zeroString(false, keep);

  bool negative = false;
  if (s.startsWith('-')) {
    negative = true;
    s = s.substring(1);
  } else if (s.startsWith('+')) {
    s = s.substring(1);
  }
  s = _expandExponent(s);
  if (s.startsWith('-')) {
    negative = !negative;
    s = s.substring(1);
  }
  if (s == 'NaN' || s == 'Infinity') return s;

  final dot = s.indexOf('.');
  String intPart = dot < 0 ? s : s.substring(0, dot);
  String fracPart = dot < 0 ? '' : s.substring(dot + 1);
  if (intPart.isEmpty) intPart = '0';
  for (int i = 0; i < intPart.length; i++) {
    if (!_isDigit(intPart.codeUnitAt(i))) {
      _note(notes, 'roundDecimal: 非法字符，按 0 输出');
      return _zeroString(false, keep);
    }
  }
  for (int i = 0; i < fracPart.length; i++) {
    if (!_isDigit(fracPart.codeUnitAt(i))) {
      _note(notes, 'roundDecimal: 非法字符，按 0 输出');
      return _zeroString(false, keep);
    }
  }

  if (fracPart.length > keep) {
    final dropped = fracPart.substring(keep);
    bool up = false;
    if (mode != RoundMode.truncate) {
      final first = dropped.codeUnitAt(0);
      if (first > 53) {
        up = true;
      } else if (first == 53) {
        if (mode == RoundMode.halfUp) {
          up = true;
        } else {
          final rest = dropped.substring(1);
          if (_hasNonZero(rest)) {
            up = true;
          } else {
            final lastKept = keep > 0
                ? fracPart.codeUnitAt(keep - 1)
                : intPart.codeUnitAt(intPart.length - 1);
            up = ((lastKept - 48) & 1) == 1;
          }
        }
      }
    }
    String kept = intPart + fracPart.substring(0, keep);
    if (up) kept = _addOne(kept);
    if (keep == 0) {
      intPart = kept;
      fracPart = '';
    } else if (kept.length <= keep) {
      intPart = '0';
      fracPart = kept.padLeft(keep, '0');
    } else {
      intPart = kept.substring(0, kept.length - keep);
      fracPart = kept.substring(kept.length - keep);
    }
  } else {
    fracPart = fracPart + _zeros(keep - fracPart.length);
  }

  if (negative && _allZero(intPart + fracPart) && !keepNegativeZero) {
    negative = false;
  }
  final core = keep > 0 ? '$intPart.$fracPart' : intPart;
  return negative ? '-$core' : core;
}

/// 从右往左切分整数：末组 [NumberSpec.firstGroup]，其余每组 [NumberSpec.restGroup]。
String groupDigits(String intPart, NumberSpec spec, {FormatNotes? notes}) {
  if (intPart.isEmpty) return '0';
  if (spec.restGroup <= 0 || spec.firstGroup <= 0 || spec.groupSep.isEmpty) {
    _note(notes, 'groupDigits: 分组位宽或分隔符无效，按不分组输出');
    return intPart;
  }
  final groups = <String>[];
  int end = intPart.length;
  int size = spec.firstGroup;
  while (end > 0) {
    final start = end - size > 0 ? end - size : 0;
    groups.add(intPart.substring(start, end));
    end = start;
    size = spec.restGroup;
  }
  return groups.reversed.join(spec.groupSep);
}

/// 主格式化入口。NaN / ±Infinity 直接返回对应字符串。
String formatNum(double value, NumberSpec spec, {FormatNotes? notes}) {
  if (value.isNaN) return 'NaN';
  if (value.isInfinite) {
    return value.isNegative ? '-Infinity' : 'Infinity';
  }
  NumberSpec effective = spec;
  if (!spec.isValid) {
    _note(notes, 'formatNum: spec 非法，降级为 NumberSpec.plain()');
    effective = NumberSpec.plain();
  }

  // toString() 是 double 的最短往返十进制表示；这里按需展开 e 记数法。
  final rounded = roundDecimal(
    value.toString(),
    effective.fracDigits,
    effective.round,
    keepNegativeZero: effective.keepNegativeZero,
    notes: notes,
  );
  bool negative = rounded.startsWith('-');
  final body = negative ? rounded.substring(1) : rounded;
  final dot = body.indexOf('.');
  String intPart = dot < 0 ? body : body.substring(0, dot);
  String fracPart = dot < 0 ? '' : body.substring(dot + 1);

  // 补位必须在分组之前。
  if (effective.intDigits > intPart.length) {
    intPart = _zeros(effective.intDigits - intPart.length) + intPart;
  }
  final grouped = groupDigits(intPart, effective, notes: notes);
  if (effective.stripTrailingZeros && fracPart.isNotEmpty) {
    while (fracPart.isNotEmpty && fracPart.endsWith('0')) {
      fracPart = fracPart.substring(0, fracPart.length - 1);
    }
  }
  if (negative && _allZero(intPart + fracPart) && !effective.keepNegativeZero) {
    negative = false;
  }
  final sign = negative ? '-' : '';
  if (effective.fracDigits == 0 || fracPart.isEmpty) {
    return '$sign$grouped';
  }
  return '$sign$grouped${effective.decimalSep}$fracPart';
}

/// 反向解析 formatNum 的输出。失败返回 null，不抛。
double? tryParseFormatted(String text, NumberSpec spec, {FormatNotes? notes}) {
  final s = text.trim();
  if (s.isEmpty) return null;
  if (s == 'NaN') return double.nan;
  if (s == 'Infinity') return double.infinity;
  if (s == '-Infinity') return double.negativeInfinity;
  if (s.contains('e') || s.contains('E')) return double.tryParse(s);

  bool negative = false;
  String body = s;
  if (body.startsWith('-')) {
    negative = true;
    body = body.substring(1);
  } else if (body.startsWith('+')) {
    body = body.substring(1);
  }
  if (body.isEmpty) return null;

  final decimalSep = spec.decimalSep.isEmpty ? '.' : spec.decimalSep;
  String intPart = body;
  String fracPart = '';
  final d = body.lastIndexOf(decimalSep);
  if (d >= 0) {
    intPart = body.substring(0, d);
    fracPart = body.substring(d + 1);
  }
  if (spec.groupSep.isNotEmpty) {
    intPart = intPart.replaceAll(spec.groupSep, '');
  }
  if (intPart.isEmpty) intPart = '0';
  final normalized = fracPart.isEmpty ? intPart : '$intPart.$fracPart';
  final parsed = double.tryParse(normalized);
  if (parsed == null) {
    _note(notes, 'tryParseFormatted: 无法解析 "$text"');
    return null;
  }
  return negative ? -parsed : parsed;
}

const List<String> _decimalUnits = <String>['', 'K', 'M', 'G', 'T', 'P'];
const List<String> _binaryUnits = <String>['', 'Ki', 'Mi', 'Gi', 'Ti', 'Pi'];
const List<String> _byteUnits = <String>['B', 'KB', 'MB', 'GB', 'TB', 'PB'];

/// 缩写核心：先舍入候选 k，再复核阈值；字节场景额外复核整位进位。
String _formatScaled(
  double magnitude,
  int base,
  int significantFrac,
  List<String> units, {
  bool integerBoundaryCarry = false,
  bool negative = false,
  FormatNotes? notes,
}) {
  final scale = base.toDouble();
  double scaled = magnitude;
  int k = 0;
  final maxK = units.length - 1;
  while (k < maxK) {
    final candidate = roundDecimal(
      scaled.toString(),
      significantFrac,
      RoundMode.halfEven,
      notes: notes,
    );
    final candidateValue = double.tryParse(candidate) ?? scaled;
    bool belowThreshold = candidateValue < scale;
    if (integerBoundaryCarry && belowThreshold) {
      final integerCandidate = roundDecimal(
        scaled.toString(),
        0,
        RoundMode.halfUp,
        notes: notes,
      );
      final integerValue = double.tryParse(integerCandidate) ?? scaled;
      belowThreshold = integerValue < scale;
    }
    if (belowThreshold) break;
    scaled = scaled / scale;
    k++;
  }
  final text = roundDecimal(
    scaled.toString(),
    significantFrac,
    RoundMode.halfEven,
    keepNegativeZero: false,
    notes: notes,
  );
  return '${negative ? '-' : ''}$text${units[k]}';
}

/// 量级缩写：999950 -> 1.0M；binary=true 使用 Ki/Mi/Gi。
String formatCompact(
  double value, {
  int base = 1000,
  int significantFrac = 1,
  bool binary = false,
  FormatNotes? notes,
}) {
  if (value.isNaN) return 'NaN';
  if (value.isInfinite) return value.isNegative ? '-Infinity' : 'Infinity';
  int effectiveBase = base;
  if (effectiveBase <= 1) {
    _note(notes, 'formatCompact: base<=1，回落 1000');
    effectiveBase = 1000;
  }
  int frac = significantFrac;
  if (frac < 0) {
    _note(notes, 'formatCompact: significantFrac<0，按 0 处理');
    frac = 0;
  }
  if (frac > 9) {
    _note(notes, 'formatCompact: significantFrac>9，按 9 处理');
    frac = 9;
  }
  final negative = value.isNegative && value != 0.0;
  return _formatScaled(
    value.abs(),
    effectiveBase,
    frac,
    binary ? _binaryUnits : _decimalUnits,
    negative: negative,
    notes: notes,
  );
}

/// 字节体积：base 仅允许 1000/1024，其余回落 1024 并记 note。
String formatBytes(
  int bytes, {
  int base = 1024,
  int significantFrac = 1,
  FormatNotes? notes,
}) {
  int effectiveBase = base;
  if (effectiveBase != 1000 && effectiveBase != 1024) {
    _note(notes, 'formatBytes: base 非法，回落 1024');
    effectiveBase = 1024;
  }
  int frac = significantFrac;
  if (frac < 0) {
    _note(notes, 'formatBytes: significantFrac<0，按 0 处理');
    frac = 0;
  }
  if (frac > 9) {
    _note(notes, 'formatBytes: significantFrac>9，按 9 处理');
    frac = 9;
  }
  final double raw = bytes.toDouble();
  final negative = raw.isNegative && raw != 0.0;
  return _formatScaled(
    raw.abs(),
    effectiveBase,
    frac,
    _byteUnits,
    integerBoundaryCarry: true,
    negative: negative,
    notes: notes,
  );
}

String _pad2(int v) => v < 10 ? '0$v' : '$v';

/// 时长：先按 fracDigits 舍入到"可打印的秒"，再拆 h/m/s 并逐级进位。
String formatDuration(
  double seconds, {
  int fracDigits = 0,
  bool padHours = false,
  bool padMinutes = true,
  bool padSeconds = true,
  int hoursPerDay = 0,
  FormatNotes? notes,
}) {
  if (seconds.isNaN) return 'NaN';
  if (seconds.isInfinite) return seconds.isNegative ? '-Infinity' : 'Infinity';
  int frac = fracDigits;
  if (frac < 0) {
    _note(notes, 'formatDuration: fracDigits<0，按 0 处理');
    frac = 0;
  }
  if (frac > 9) {
    _note(notes, 'formatDuration: fracDigits>9，按 9 处理');
    frac = 9;
  }
  int perDay = hoursPerDay;
  if (perDay < 0) {
    _note(notes, 'formatDuration: hoursPerDay<0，按 0 处理');
    perDay = 0;
  }

  final raw = seconds.abs();
  final negative = seconds.isNegative && raw != 0.0;
  final rounded = roundDecimal(raw.toString(), frac, RoundMode.halfEven, notes: notes);
  // 舍入后归零的输入不保留负号。
  final sign = negative && _allZero(rounded.replaceAll('.', '')) ? '' : (negative ? '-' : '');

  // 极端值不走整数路径，避免 int 溢出；仍返回确定字符串。
  if (raw > 1e9) {
    final hoursText = formatNum(
      raw / 3600.0,
      NumberSpec.plain().copyWith(fracDigits: 0),
      notes: notes,
    );
    return '$sign$hoursText:00:00';
  }

  final bare = rounded.replaceAll('.', '');
  final ticks = int.tryParse(bare) ?? 0;
  int scale = 1;
  for (int i = 0; i < frac; i++) {
    scale *= 10;
  }
  final whole = ticks ~/ scale;
  final remainder = ticks % scale;
  final sec = whole % 60;
  final totalMinutes = whole ~/ 60;
  final min = totalMinutes % 60;
  int hours = totalMinutes ~/ 60;
  String dayPrefix = '';
  if (perDay > 0 && hours >= perDay) {
    final days = hours ~/ perDay;
    hours = hours % perDay;
    dayPrefix = '${days}d ';
  }

  final showHours = hours > 0 || dayPrefix.isNotEmpty || padHours;
  final hText = showHours ? '${(padHours || dayPrefix.isNotEmpty) ? _pad2(hours) : hours}:' : '';
  final mText = (padMinutes && showHours) ? _pad2(min) : '$min';
  final sText = padSeconds ? _pad2(sec) : '$sec';
  final fraction = frac > 0 ? '.${remainder.toString().padLeft(frac, '0')}' : '';
  return '$sign$dayPrefix$hText$mText:$sText$fraction';
}

/// 长度/质量单位。换算经"基准单位"一次乘除，禁止链式往返。
enum Unit { m, cm, mm, km, inch, ft, mile, kg, g, lb }

enum _Dimension { length, mass }

_Dimension _dimensionOf(Unit unit) {
  switch (unit) {
    case Unit.m:
    case Unit.cm:
    case Unit.mm:
    case Unit.km:
    case Unit.inch:
    case Unit.ft:
    case Unit.mile:
      return _Dimension.length;
    case Unit.kg:
    case Unit.g:
    case Unit.lb:
      return _Dimension.mass;
  }
}

double _factorOf(Unit unit) {
  switch (unit) {
    case Unit.m:
      return 1.0;
    case Unit.cm:
      return 0.01;
    case Unit.mm:
      return 0.001;
    case Unit.km:
      return 1000.0;
    case Unit.inch:
      return 0.0254;
    case Unit.ft:
      return 0.3048;
    case Unit.mile:
      return 1609.344;
    case Unit.kg:
      return 1.0;
    case Unit.g:
      return 0.001;
    case Unit.lb:
      return 0.45359237;
  }
}

bool canConvert(Unit from, Unit to) => _dimensionOf(from) == _dimensionOf(to);

double convertUnit(double v, Unit from, Unit to, {FormatNotes? notes}) {
  if (!canConvert(from, to)) {
    _note(notes, 'convertUnit: 跨量纲 ${from.name}->${to.name}，返回 NaN');
    return double.nan;
  }
  final base = v * _factorOf(from);
  return base / _factorOf(to);
}
