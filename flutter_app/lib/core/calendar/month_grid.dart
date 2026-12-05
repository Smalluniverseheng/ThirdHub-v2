// file: lib/core/calendar/month_grid.dart

/// Integer civil date: year, month and day as three independent fields.
class CivilDate {
  final int year;
  final int month;
  final int day;

  const CivilDate(this.year, this.month, this.day);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CivilDate &&
          other.year == year &&
          other.month == month &&
          other.day == day;

  @override
  int get hashCode => Object.hash(year, month, day);

  @override
  String toString() => 'CivilDate(year: $year, month: $month, day: $day)';
}

/// Floor division for a positive divisor.
///
/// Dart's ~/ truncates toward zero, so (-1) ~/ 7 is 0; floorDiv(-1, 7) is -1.
int floorDiv(int a, int b) {
  final int divisor = b > 0 ? b : 1;
  final int remainder = ((a % divisor) + divisor) % divisor;
  return (a - remainder) ~/ divisor;
}

/// Non-negative modulo for a positive divisor, built on [floorDiv].
int floorMod(int a, int b) {
  final int divisor = b > 0 ? b : 1;
  return ((a % divisor) + divisor) % divisor;
}

/// Gregorian leap-year rule, including the century exception.
bool isLeap(int year) =>
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;

const List<int> _monthLengths = <int>[
  31,
  28,
  31,
  30,
  31,
  30,
  31,
  31,
  30,
  31,
  30,
  31,
];

/// Length of a Gregorian month; out-of-range months are clamped to [1, 12].
int daysInMonth(int year, int month) {
  int m = month;
  if (m < 1) {
    m = 1;
  }
  if (m > 12) {
    m = 12;
  }
  if (m == 2 && isLeap(year)) {
    return 29;
  }
  return _monthLengths[m - 1];
}

/// Days since 1970-01-01, which has index zero.
///
/// Howard Hinnant's days_from_civil, rewritten with [floorDiv] so that years
/// before the epoch and day indices before zero stay exact.
int civilToDayIndex(int year, int month, int day) {
  int y = year;
  y -= month <= 2 ? 1 : 0;
  final int era = floorDiv(y, 400);
  final int yearOfEra = y - era * 400;
  final int shiftedMonth = month + (month > 2 ? -3 : 9);
  final int dayOfYear = (153 * shiftedMonth + 2) ~/ 5 + day - 1;
  final int dayOfEra = yearOfEra * 365 +
      yearOfEra ~/ 4 -
      yearOfEra ~/ 100 +
      dayOfYear;
  return era * 146097 + dayOfEra - 719468;
}

/// Inverse of [civilToDayIndex]: day index back to a civil date.
CivilDate dayIndexToCivil(int dayIndex) {
  final int shifted = dayIndex + 719468;
  final int era = floorDiv(shifted, 146097);
  final int dayOfEra = shifted - era * 146097;
  final int yearOfEra =
      (dayOfEra - dayOfEra ~/ 1460 + dayOfEra ~/ 36524 - dayOfEra ~/ 146096) ~/
          365;
  final int year = yearOfEra + era * 400;
  final int dayOfYear =
      dayOfEra - (365 * yearOfEra + yearOfEra ~/ 4 - yearOfEra ~/ 100);
  final int shiftedMonth = (5 * dayOfYear + 2) ~/ 153;
  final int day = dayOfYear - (153 * shiftedMonth + 2) ~/ 5 + 1;
  final int month = shiftedMonth + (shiftedMonth < 10 ? 3 : -9);
  return CivilDate(year + (month <= 2 ? 1 : 0), month, day);
}

/// ISO weekday of a day index: 1 is Monday and 7 is Sunday.
///
/// The anchor is 1970-01-01, a Thursday, hence the offset of three.
int weekdayOfDayIndex(int dayIndex) => floorMod(dayIndex + 3, 7) + 1;

/// ISO-8601 week number together with the year that owns that week.
class IsoWeekStamp {
  final int isoWeekYear;
  final int isoWeek;

  const IsoWeekStamp(this.isoWeekYear, this.isoWeek);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IsoWeekStamp &&
          other.isoWeekYear == isoWeekYear &&
          other.isoWeek == isoWeek;

  @override
  int get hashCode => Object.hash(isoWeekYear, isoWeek);

  @override
  String toString() =>
      'IsoWeekStamp(isoWeekYear: $isoWeekYear, isoWeek: $isoWeek)';
}

/// ISO week of a day, decided by the calendar year of that week's Thursday.
IsoWeekStamp isoWeekOfDayIndex(int dayIndex) {
  final int weekday = weekdayOfDayIndex(dayIndex);
  final int thursdayIndex = dayIndex + (4 - weekday);
  final int isoWeekYear = dayIndexToCivil(thursdayIndex).year;
  final int januaryFourth = civilToDayIndex(isoWeekYear, 1, 4);
  final int weekOneMonday =
      januaryFourth - (weekdayOfDayIndex(januaryFourth) - 1);
  final int isoWeek = floorDiv(thursdayIndex - weekOneMonday, 7) + 1;
  return IsoWeekStamp(isoWeekYear, isoWeek);
}

/// One immutable grid cell.
class GridCell {
  final int dayIndex;
  final int year;
  final int month;
  final int day;
  final bool inMonth;
  final int weekday;
  final int isoWeek;
  final int isoWeekYear;

  const GridCell({
    required this.dayIndex,
    required this.year,
    required this.month,
    required this.day,
    required this.inMonth,
    required this.weekday,
    required this.isoWeek,
    required this.isoWeekYear,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is GridCell &&
          other.dayIndex == dayIndex &&
          other.year == year &&
          other.month == month &&
          other.day == day &&
          other.inMonth == inMonth &&
          other.weekday == weekday &&
          other.isoWeek == isoWeek &&
          other.isoWeekYear == isoWeekYear;

  @override
  int get hashCode => Object.hash(
        dayIndex,
        year,
        month,
        day,
        inMonth,
        weekday,
        isoWeek,
        isoWeekYear,
      );

  @override
  String toString() =>
      'GridCell(dayIndex: $dayIndex, year: $year, month: $month, day: $day, '
      'inMonth: $inMonth, weekday: $weekday, isoWeek: $isoWeek, '
      'isoWeekYear: $isoWeekYear)';
}

/// Diagnostics produced while normalising inputs and clamping the grid.
class MonthGridDiagnostics {
  final bool weekStartsClamped;
  final bool yearClamped;
  final bool monthClamped;
  final bool minRowsFallback;
  final bool maxRowsFallback;
  final bool minRowsCollapsedToMax;
  final bool truncated;

  const MonthGridDiagnostics({
    required this.weekStartsClamped,
    required this.yearClamped,
    required this.monthClamped,
    required this.minRowsFallback,
    required this.maxRowsFallback,
    required this.minRowsCollapsedToMax,
    required this.truncated,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MonthGridDiagnostics &&
          other.weekStartsClamped == weekStartsClamped &&
          other.yearClamped == yearClamped &&
          other.monthClamped == monthClamped &&
          other.minRowsFallback == minRowsFallback &&
          other.maxRowsFallback == maxRowsFallback &&
          other.minRowsCollapsedToMax == minRowsCollapsedToMax &&
          other.truncated == truncated;

  @override
  int get hashCode => Object.hash(
        weekStartsClamped,
        yearClamped,
        monthClamped,
        minRowsFallback,
        maxRowsFallback,
        minRowsCollapsedToMax,
        truncated,
      );

  @override
  String toString() =>
      'MonthGridDiagnostics(weekStartsClamped: $weekStartsClamped, '
      'yearClamped: $yearClamped, monthClamped: $monthClamped, '
      'minRowsFallback: $minRowsFallback, maxRowsFallback: $maxRowsFallback, '
      'minRowsCollapsedToMax: $minRowsCollapsedToMax, truncated: $truncated)';
}

bool _cellsEqual(List<GridCell> a, List<GridCell> b) {
  if (a.length != b.length) {
    return false;
  }
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

bool _weeksEqual(List<List<GridCell>> a, List<List<GridCell>> b) {
  if (a.length != b.length) {
    return false;
  }
  for (int i = 0; i < a.length; i++) {
    if (!_cellsEqual(a[i], b[i])) {
      return false;
    }
  }
  return true;
}

bool _intsEqual(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

/// Immutable output of [buildMonthGrid].
class MonthGrid {
  final int year;
  final int month;
  final int weekStartsOn;
  final int lead;
  final int rows;
  final List<GridCell> cells;
  final List<List<GridCell>> weeks;
  final List<int> weekNumbers;
  final List<int> weekYears;
  final MonthGridDiagnostics diagnostics;

  const MonthGrid({
    required this.year,
    required this.month,
    required this.weekStartsOn,
    required this.lead,
    required this.rows,
    required this.cells,
    required this.weeks,
    required this.weekNumbers,
    required this.weekYears,
    required this.diagnostics,
  });

  bool get truncated => diagnostics.truncated;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MonthGrid &&
          other.year == year &&
          other.month == month &&
          other.weekStartsOn == weekStartsOn &&
          other.lead == lead &&
          other.rows == rows &&
          _cellsEqual(other.cells, cells) &&
          _weeksEqual(other.weeks, weeks) &&
          _intsEqual(other.weekNumbers, weekNumbers) &&
          _intsEqual(other.weekYears, weekYears) &&
          other.diagnostics == diagnostics;

  @override
  int get hashCode => Object.hash(
        year,
        month,
        weekStartsOn,
        lead,
        rows,
        cells.length,
        weeks.length,
        diagnostics,
      );

  @override
  String toString() =>
      'MonthGrid(year: $year, month: $month, weekStartsOn: $weekStartsOn, '
      'lead: $lead, rows: $rows, weekNumbers: $weekNumbers, '
      'weekYears: $weekYears, diagnostics: $diagnostics, '
      'cells: $cells, weeks: $weeks)';
}

/// Build a 7-column by N-row month grid without any time-zone arithmetic.
///
/// Every argument is nullable: null and invalid values fall back to defaults,
/// and this function never throws for integer inputs.
MonthGrid buildMonthGrid({
  int? year,
  int? month,
  int? weekStartsOn,
  int? minRows,
  int? maxRows,
}) {
  int resolvedYear = year ?? 1970;
  bool yearClamped = false;
  if (resolvedYear < 1) {
    resolvedYear = 1;
    yearClamped = true;
  } else if (resolvedYear > 9999) {
    resolvedYear = 9999;
    yearClamped = true;
  }

  int resolvedMonth = month ?? 1;
  bool monthClamped = false;
  if (resolvedMonth < 1) {
    resolvedMonth = 1;
    monthClamped = true;
  } else if (resolvedMonth > 12) {
    resolvedMonth = 12;
    monthClamped = true;
  }

  int resolvedWeekStartsOn = weekStartsOn ?? 1;
  bool weekStartsClamped = false;
  if (resolvedWeekStartsOn < 1 || resolvedWeekStartsOn > 7) {
    resolvedWeekStartsOn = 1;
    weekStartsClamped = true;
  }

  int resolvedMinRows = minRows ?? 4;
  bool minRowsFallback = false;
  if (resolvedMinRows < 1 || resolvedMinRows > 42) {
    resolvedMinRows = 4;
    minRowsFallback = true;
  }

  int resolvedMaxRows = maxRows ?? 6;
  bool maxRowsFallback = false;
  if (resolvedMaxRows < 1 || resolvedMaxRows > 42) {
    resolvedMaxRows = 6;
    maxRowsFallback = true;
  }

  bool minRowsCollapsedToMax = false;
  if (resolvedMinRows > resolvedMaxRows) {
    resolvedMinRows = resolvedMaxRows;
    minRowsCollapsedToMax = true;
  }

  final int firstDayIndex = civilToDayIndex(resolvedYear, resolvedMonth, 1);
  final int monthLength = daysInMonth(resolvedYear, resolvedMonth);
  final int lead = floorMod(
    weekdayOfDayIndex(firstDayIndex) - resolvedWeekStartsOn,
    7,
  );

  final int naturalRows = floorDiv(lead + monthLength + 6, 7);
  int rows = naturalRows;
  if (rows < resolvedMinRows) {
    rows = resolvedMinRows;
  }
  if (rows > resolvedMaxRows) {
    rows = resolvedMaxRows;
  }
  final bool truncated = lead + monthLength > rows * 7;

  final List<GridCell> cells = List<GridCell>.generate(rows * 7, (int index) {
    final int dayIndex = firstDayIndex - lead + index;
    final CivilDate civil = dayIndexToCivil(dayIndex);
    final IsoWeekStamp iso = isoWeekOfDayIndex(dayIndex);
    return GridCell(
      dayIndex: dayIndex,
      year: civil.year,
      month: civil.month,
      day: civil.day,
      inMonth: civil.year == resolvedYear && civil.month == resolvedMonth,
      weekday: weekdayOfDayIndex(dayIndex),
      isoWeek: iso.isoWeek,
      isoWeekYear: iso.isoWeekYear,
    );
  });

  final int thursdayOffset = floorMod(4 - resolvedWeekStartsOn, 7);
  final List<List<GridCell>> weeks = List<List<GridCell>>.generate(
    rows,
    (int row) => List<GridCell>.unmodifiable(
      cells.sublist(row * 7, row * 7 + 7),
    ),
  );
  final List<int> weekNumbers = List<int>.generate(
    rows,
    (int row) => cells[row * 7 + thursdayOffset].isoWeek,
  );
  final List<int> weekYears = List<int>.generate(
    rows,
    (int row) => cells[row * 7 + thursdayOffset].isoWeekYear,
  );

  assert(weeks.length == rows);
  for (final List<GridCell> week in weeks) {
    assert(week.length == 7);
  }
  assert(cells.length == rows * 7);
  for (int row = 0; row < rows; row++) {
    assert(weekNumbers[row] == weeks[row][thursdayOffset].isoWeek);
    assert(weekYears[row] == weeks[row][thursdayOffset].isoWeekYear);
  }

  return MonthGrid(
    year: resolvedYear,
    month: resolvedMonth,
    weekStartsOn: resolvedWeekStartsOn,
    lead: lead,
    rows: rows,
    cells: List<GridCell>.unmodifiable(cells),
    weeks: List<List<GridCell>>.unmodifiable(weeks),
    weekNumbers: List<int>.unmodifiable(weekNumbers),
    weekYears: List<int>.unmodifiable(weekYears),
    diagnostics: MonthGridDiagnostics(
      weekStartsClamped: weekStartsClamped,
      yearClamped: yearClamped,
      monthClamped: monthClamped,
      minRowsFallback: minRowsFallback,
      maxRowsFallback: maxRowsFallback,
      minRowsCollapsedToMax: minRowsCollapsedToMax,
      truncated: truncated,
    ),
  );
}

/// Positional convenience wrapper around [buildMonthGrid].
MonthGrid generateMonthGrid(
  int? year,
  int? month, {
  int? weekStartsOn,
  int? minRows,
  int? maxRows,
}) {
  return buildMonthGrid(
    year: year,
    month: month,
    weekStartsOn: weekStartsOn,
    minRows: minRows,
    maxRows: maxRows,
  );
}
