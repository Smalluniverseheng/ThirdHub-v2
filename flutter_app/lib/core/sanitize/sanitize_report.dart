// file: lib/core/sanitize/sanitize_report.dart
import 'sanitizer.dart';

/// 把多条 SanitizeOutcome 汇总成「这条数据能不能用」。
/// 唯一可变处是显式累加器 add；判读接口均为无副作用查询。
class SanitizeReport {
  final Map<String, SanitizeKind> _kinds = <String, SanitizeKind>{};
  final List<String> _order = <String>[];

  void add(String field, SanitizeKind kind) {
    // 日志字段可能自带换行，入栈时就压成空格，保证 toDebugString 单行。
    final safeField = field.replaceAll('\n', ' ').replaceAll('\r', ' ');
    final previous = _kinds[safeField];
    if (previous == null) {
      // 重复字段保留第一次的加入顺序与初始 kind。
      _order.add(safeField);
      _kinds[safeField] = kind;
    } else {
      // 按严重度只升级不降级：后来更严重才覆盖，后来的 ok 不抹掉历史降级。
      _kinds[safeField] = worstOf(<SanitizeKind>[previous, kind]);
    }
  }

  bool get isClean {
    for (final k in _kinds.values) {
      if (k != SanitizeKind.ok) return false;
    }
    return true;
  }

  /// 记录级严重度：越界数值改变了语义，比文本被截断更该拦截，
  /// 故此处 outOfRange 排在 tooLong 之前；字段级升级仍用 sanitizer.dart 的 worstOf。
  int _recordSeverity(SanitizeKind k) {
    switch (k) {
      case SanitizeKind.ok:
        return 0;
      case SanitizeKind.missing:
        return 1;
      case SanitizeKind.wrongType:
        return 2;
      case SanitizeKind.notFinite:
        return 3;
      case SanitizeKind.tooLong:
        return 4;
      case SanitizeKind.negative:
        return 5;
      case SanitizeKind.emptyPool:
        return 6;
      case SanitizeKind.outOfRange:
        return 7;
    }
  }

  SanitizeKind get worst {
    var result = SanitizeKind.ok;
    for (final k in _kinds.values) {
      if (_recordSeverity(k) > _recordSeverity(result)) result = k;
    }
    return result;
  }

  List<String> get dirtyFields {
    final result = <String>[];
    for (final field in _order) {
      if (_kinds[field] != SanitizeKind.ok) result.add(field);
    }
    return result;
  }

  String toDebugString() {
    if (isClean) return 'clean';
    // 枚举 toString() 形如 SanitizeKind.outOfRange，取最后一段与示例的 camelCase 对齐。
    final worstName = worst.toString().split('.').last;
    return 'dirty(worst=$worstName; fields=${dirtyFields.join(',')})';
  }
}
