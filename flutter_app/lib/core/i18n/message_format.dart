// file: lib/core/i18n/message_format.dart

/// 一次格式化的结果。永不抛异常：任何失败都降级为字段值。
class FormatResult {
  const FormatResult({
    required this.text,
    required this.usedLocale,
    required this.reason,
    required this.missingArgs,
    required this.droppedArgs,
  });

  /// 最终字符串（失败也有值，至少等于 key 本身）。
  final String text;

  /// 实际命中的语言（回退后的）；完全未命中时为 ''。
  final String usedLocale;

  /// 'ok' | 'fallback' | 'missing-key' | 'bad-arg' | 'bad-input'
  final String reason;

  /// 未被替换、原样保留的占位符名（升序去重）。
  final List<String> missingArgs;

  /// 消息里没有对应占位符的多余参数名（升序去重）。
  final List<String> droppedArgs;
}

/// 复数类别（CLDR 的 6 类，用不到的语言按 zero/one/other 降级）。
enum PluralCategory { zero, one, two, few, many, other }

/// 单次格式化过程的上下文（跨递归共享统计信息）。
class _FormatContext {
  _FormatContext({required this.args, required this.usedLocale});

  final Map<String, Object?> args;
  final String usedLocale;
  final Set<String> missing = <String>{};
  final Set<String> referenced = <String>{};
  bool badArg = false;
  bool badInput = false;
}

/// 国际化消息格式化器：选键 → 分支选择 → 单趟占位符替换 → 数字格式。
class MessageFormatter {
  const MessageFormatter({
    required this.catalog,
    required this.fallbackChain,
  });

  /// locale -> (key -> 模板)
  final Map<String, Map<String, String>> catalog;

  /// 回退链，例如 ['zh-Hans', 'zh', 'en']。
  final List<String> fallbackChain;

  static final RegExp _nameRe = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  // ---------------------------------------------------------------- format

  /// 主入口。永不抛异常。
  FormatResult format(
    String key,
    Map<String, Object?> args, {
    required String locale,
  }) {
    if (key.isEmpty) {
      return FormatResult(
        text: key,
        usedLocale: '',
        reason: 'bad-input',
        missingArgs: const <String>[],
        droppedArgs: _sorted(args.keys),
      );
    }
    final String? hit = _resolve(key, locale);
    if (hit == null) {
      return FormatResult(
        text: key,
        usedLocale: '',
        reason: 'missing-key',
        missingArgs: const <String>[],
        droppedArgs: _sorted(args.keys),
      );
    }
    final _FormatContext ctx =
        _FormatContext(args: args, usedLocale: hit);
    final String text = _process(catalog[hit]![key]!, ctx, null);
    final List<String> missing = ctx.missing.toList()..sort();
    final List<String> dropped = args.keys
        .where((String k) => !ctx.referenced.contains(k))
        .toList()
      ..sort();
    final String reason;
    if (ctx.badInput) {
      reason = 'bad-input';
    } else if (ctx.badArg) {
      reason = 'bad-arg';
    } else if (_norm(hit) != _norm(locale)) {
      reason = 'fallback';
    } else {
      reason = 'ok';
    }
    return FormatResult(
      text: text,
      usedLocale: hit,
      reason: reason,
      missingArgs: missing,
      droppedArgs: dropped,
    );
  }

  /// 选键：请求语言逐段剥 → fallbackChain 逐段剥 → 'en' → 字典序第一个含键的
  /// locale。返回 catalog 里的原始 locale 键，未命中返回 null。
  String? _resolve(String key, String locale) {
    final Map<String, String> byNorm = <String, String>{};
    for (final String k in catalog.keys) {
      byNorm.putIfAbsent(_norm(k), () => k);
    }
    final List<String> candidates = <String>[];
    void addStrips(String loc) {
      String cur = _norm(loc);
      while (cur.isNotEmpty) {
        candidates.add(cur);
        final int idx = cur.lastIndexOf('-');
        if (idx < 0) break;
        cur = cur.substring(0, idx);
      }
    }

    addStrips(locale);
    for (final String fb in fallbackChain) {
      addStrips(fb);
    }
    candidates.add('en');
    for (final String cand in candidates) {
      final String? orig = byNorm[cand];
      if (orig != null && catalog[orig]!.containsKey(key)) return orig;
    }
    final List<String> sortedLocales = catalog.keys.toList()..sort();
    for (final String loc in sortedLocales) {
      if (catalog[loc]!.containsKey(key)) return loc;
    }
    return null;
  }

  // ---------------------------------------------------------- plural rules

  /// 复数类别判定（CLDR 子集）。判定一律用绝对值。
  PluralCategory pluralOf(String locale, double count) {
    final String lang = _lang(locale);
    final double n = count.abs();
    final bool isInt = n == n.truncateToDouble();
    final int i = isInt ? n.toInt() : 0;
    final int mod10 = i % 10;
    final int mod100 = i % 100;
    switch (lang) {
      case 'zh':
      case 'ja':
      case 'ko':
      case 'th':
      case 'vi':
        return PluralCategory.other;
      case 'ru':
      case 'uk':
        if (!isInt) return PluralCategory.other;
        if (mod10 == 1 && mod100 != 11) return PluralCategory.one;
        if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) {
          return PluralCategory.few;
        }
        if (mod10 == 0 ||
            (mod10 >= 5 && mod10 <= 9) ||
            (mod100 >= 11 && mod100 <= 14)) {
          return PluralCategory.many;
        }
        return PluralCategory.other;
      case 'ar':
        if (!isInt) return PluralCategory.other;
        if (i == 0) return PluralCategory.zero;
        if (i == 1) return PluralCategory.one;
        if (i == 2) return PluralCategory.two;
        if (mod100 >= 3 && mod100 <= 10) return PluralCategory.few;
        if (mod100 >= 11 && mod100 <= 99) return PluralCategory.many;
        return PluralCategory.other;
      case 'fr':
        return (n == 0 || n == 1) ? PluralCategory.one : PluralCategory.other;
      default:
        // en/de/es/it/nl 及其它语言的兜底：1 → one，其余 other。
        return n == 1 ? PluralCategory.one : PluralCategory.other;
    }
  }

  // -------------------------------------------------------- number format

  /// 按语言的千位/小数分隔符格式。非有限值返回 'NaN' / 'Infinity' /
  /// '-Infinity'，不抛。
  String formatNumber(String locale, double value, {int? fractionDigits}) {
    if (value.isNaN) return 'NaN';
    if (value.isInfinite) return value > 0 ? 'Infinity' : '-Infinity';

    final String lang = _lang(locale);
    String group = ',';
    String point = '.';
    if (lang == 'de' || lang == 'es' || lang == 'it' || lang == 'nl') {
      group = '.';
      point = ',';
    } else if (lang == 'fr') {
      group = '\u202F';
      point = ',';
    } else if (lang == 'ru' || lang == 'uk') {
      group = '\u00A0';
      point = ',';
    }

    final String raw;
    if (value.abs() >= 1e21) {
      // toStringAsFixed 对超大值会抛，退化为普通字符串，不保证分组。
      raw = value.toString();
    } else if (fractionDigits == null) {
      raw = _trimZeros(value.toStringAsFixed(3));
    } else {
      raw = value.toStringAsFixed(fractionDigits.clamp(0, 20));
    }

    final bool neg = raw.startsWith('-');
    final String body = neg ? raw.substring(1) : raw;
    final int dot = body.indexOf('.');
    final String intPart = dot < 0 ? body : body.substring(0, dot);
    final String fracPart = dot < 0 ? '' : body.substring(dot + 1);
    final StringBuffer sb = StringBuffer();
    if (neg) sb.write('-');
    sb.write(_groupThousands(intPart, group));
    if (fracPart.isNotEmpty) {
      sb.write(point);
      sb.write(fracPart);
    }
    return sb.toString();
  }

  static String _trimZeros(String s) {
    String out = s;
    if (out.contains('.')) {
      while (out.endsWith('0')) {
        out = out.substring(0, out.length - 1);
      }
      if (out.endsWith('.')) {
        out = out.substring(0, out.length - 1);
      }
    }
    return out;
  }

  static String _groupThousands(String digits, String sep) {
    if (digits.length <= 3) return digits;
    final StringBuffer buf = StringBuffer();
    final int first = digits.length % 3;
    if (first > 0) buf.write(digits.substring(0, first));
    for (int i = first; i < digits.length; i += 3) {
      if (buf.isNotEmpty) buf.write(sep);
      buf.write(digits.substring(i, i + 3));
    }
    return buf.toString();
  }

  // --------------------------------------------------------- template scan

  /// 单趟扫描模板。`pound` 非空时表示当前处于 plural 分支内，`#` 替换为
  /// 该值；否则 `#` 是普通字符。替换进去的值绝不二次展开。
  String _process(String template, _FormatContext ctx, String? pound) {
    final StringBuffer buf = StringBuffer();
    int i = 0;
    while (i < template.length) {
      final String ch = template[i];
      if (ch == '{') {
        final int end = _matchBrace(template, i);
        if (end < 0) {
          // 未闭合的 '{'：剩余片段原样输出，记 bad-arg，其余已处理部分保留。
          ctx.badArg = true;
          buf.write(template.substring(i));
          break;
        }
        final String inner = template.substring(i + 1, end);
        buf.write(_eval(inner, template.substring(i, end + 1), ctx, pound));
        i = end + 1;
      } else if (ch == '#' && pound != null) {
        buf.write(pound);
        i++;
      } else {
        buf.write(ch);
        i++;
      }
    }
    return buf.toString();
  }

  /// 求值一个 `{...}` 表达式；失败一律返回 `raw`（原样保留）。
  String _eval(String inner, String raw, _FormatContext ctx, String? pound) {
    if (inner.isEmpty) {
      ctx.badArg = true;
      return raw;
    }
    // 简单占位符 {name}
    if (_nameRe.hasMatch(inner)) {
      ctx.referenced.add(inner);
      if (!ctx.args.containsKey(inner) || ctx.args[inner] == null) {
        ctx.missing.add(inner);
        ctx.badArg = true;
        return raw;
      }
      return _stringify(ctx.args[inner]!);
    }
    // 带类型表达式 {arg, plural|select, ...}
    final int c1 = inner.indexOf(',');
    if (c1 < 0) {
      ctx.badArg = true;
      return raw;
    }
    final String argName = inner.substring(0, c1).trim();
    final String rest = inner.substring(c1 + 1);
    final int c2 = rest.indexOf(',');
    if (c2 < 0) {
      ctx.badArg = true;
      return raw;
    }
    final String type = rest.substring(0, c2).trim();
    final String branchSpec = rest.substring(c2 + 1);
    if (!_nameRe.hasMatch(argName) || (type != 'plural' && type != 'select')) {
      ctx.badArg = true;
      return raw;
    }
    final Map<String, String>? branches = _parseBranches(branchSpec);
    if (branches == null || branches.isEmpty) {
      ctx.badArg = true;
      return raw;
    }
    ctx.referenced.add(argName);
    if (!ctx.args.containsKey(argName) || ctx.args[argName] == null) {
      ctx.missing.add(argName);
      ctx.badArg = true;
      return raw;
    }
    final Object value = ctx.args[argName]!;

    if (type == 'plural') {
      if (value is! num) {
        ctx.badInput = true;
        return raw;
      }
      final double count = value.toDouble();
      String? sel;
      if (count.isFinite &&
          count == count.roundToDouble() &&
          count.abs() < 1e15) {
        final String exact = '=${count.round()}';
        if (branches.containsKey(exact)) sel = exact;
      }
      sel ??= pluralOf(ctx.usedLocale, count).name;
      if (!branches.containsKey(sel)) sel = 'other';
      if (!branches.containsKey(sel)) {
        ctx.missing.add(argName);
        ctx.badArg = true;
        return raw;
      }
      final String numText = formatNumber(ctx.usedLocale, count);
      return _process(branches[sel]!, ctx, numText);
    }

    // select：按字符串精确比较（区分大小写）。
    final String sv = _stringify(value);
    String sel = branches.containsKey(sv) ? sv : 'other';
    if (!branches.containsKey(sel)) {
      ctx.missing.add(argName);
      ctx.badArg = true;
      return raw;
    }
    return _process(branches[sel]!, ctx, pound);
  }

  /// 解析分支表 `one{...} =0{...} other{...}`；语法错误返回 null。
  static Map<String, String>? _parseBranches(String s) {
    final Map<String, String> out = <String, String>{};
    int i = 0;
    while (true) {
      while (i < s.length && _isWs(s[i])) {
        i++;
      }
      if (i >= s.length) break;
      final int start = i;
      while (i < s.length && s[i] != '{' && !_isWs(s[i])) {
        i++;
      }
      final String selector = s.substring(start, i);
      while (i < s.length && _isWs(s[i])) {
        i++;
      }
      if (selector.isEmpty || i >= s.length || s[i] != '{') return null;
      if (!_isSelector(selector)) return null;
      final int end = _matchBrace(s, i);
      if (end < 0) return null;
      out[selector] = s.substring(i + 1, end);
      i = end + 1;
    }
    return out;
  }

  /// 找到与 s[open]（必须是 '{'）匹配的 '}' 下标，未闭合返回 -1。
  static int _matchBrace(String s, int open) {
    int depth = 0;
    for (int i = open; i < s.length; i++) {
      final String c = s[i];
      if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }

  // -------------------------------------------------------------- helpers

  static bool _isWs(String c) =>
      c == ' ' || c == '\t' || c == '\n' || c == '\r';

  static bool _isSelector(String s) {
    if (s.startsWith('=')) {
      return s.length > 1 && int.tryParse(s.substring(1)) != null;
    }
    return _nameRe.hasMatch(s);
  }

  static String _stringify(Object v) => v is String ? v : v.toString();

  /// '_' 与 '-' 等价。
  static String _norm(String locale) => locale.replaceAll('_', '-');

  /// 取语言子标签（zh-Hans-CN → zh）。
  static String _lang(String locale) =>
      _norm(locale).split('-').first.toLowerCase();

  static List<String> _sorted(Iterable<String> it) =>
      it.toList()..sort();
}
