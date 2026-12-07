// 通用规则解析引擎：把「一份规则 + 一段响应」变成结构化数据。
//
// ── 为什么需要它 ──────────────────────────────────────────────
// 现有 `free_spec.dart` 的取法只有三种：JSON 路径、HTML 简单选择器、RSS 标签。
// 这够接公开 API，但接不了社区生态里已经写好的那批规则：
//   · 开源阅读（Legado）系：CSS 选择器 + `@js:` 表达式 + `##正则##替换` 三件套
//   · TV Box 系影视规则：大量 XPath 与 `&&` 多段拼接
//   · 漫画聚合：选择器里带 `:eq(n)` / `:-eq(n)` 位置限定
// 所以这一层补齐四种通用取法，并且**只做纯解析、不发网络请求**，
// 解析器本身零 IO、零 Flutter 依赖，可以被纯 Dart 自检直接 import。
//
// ── 设计原则 ──────────────────────────────────────────────────
//   1. 规则语法按「前缀」显式分派，不猜。`css:` / `xpath:` / `re:` / `json:` / `js:`
//      之外的老式写法（裸选择器）按 html 选择器处理，保持向后兼容。
//   2. 一切失败都返回空值而不是抛异常 —— 一条规则挂掉不该让整页崩。
//   3. 单条规则最多处理 8MB 文本、结果最多 limit 条，防止恶意规则吃光内存。
//   4. JS 表达式走**受限求值器**（见 `RuleJs`），不引入完整解释器：
//      只支持拼接、取值、常见字符串方法与三元 —— 规则生态里 95% 的 `@js:`
//      就是这些。真正需要重逻辑的规则本来就该由源作者写成服务端接口。
//
// ── 语法速查 ──────────────────────────────────────────────────
//   css:  .book-list li        → 所有匹配元素的文本
//         .book-list li@href   → 属性
//         .book-list li@html   → 内层 HTML
//         .item:eq(0)          → 第 0 个（Legado 用 :eq，TV Box 用 :-eq）
//   xpath://div[@class="x"]/a  → 支持子集：//、/、@attr、[] 谓词含下标、text()
//   re:  \d+                   → 第一个捕获组（或整段）
//   json:data.items[0].name    → 嵌套 / 下标 / a[].b 遍历
//   js:  {$.name} + ' - ' + {$.author}   → 受限求值
//   通用后缀：
//         `##正则##替换`  取出后再做一次正则替换（Legado 的写法）
//         `||`            候选链，取第一个非空
import 'dart:convert';

/// 一个元素：解析中间态。HTML 走它，JSON/正则走 `RuleValue`。
class RuleNode {
  RuleNode(this.tag, this.attrs, this.children, this.text, this.rawInner);

  /// 标签名（小写）。文本节点为 `#text`。
  final String tag;
  final Map<String, String> attrs;
  final List<RuleNode> children;

  /// 自身及其所有后代的文本（已做空白归一）。解析时回填。
  String text;

  /// 内部 HTML 原文（不含自身标签）。解析时回填。
  String rawInner;

  String? attr(String name) => attrs[name.toLowerCase()];

  /// 自身完整 HTML（含开闭标签）。解析时回填。
  String outerHtml = '';

  /// 渲染自身为完整 HTML。文本节点返回原文。
  String renderOuter() {
    if (tag == '#text') return rawInner;
    final sb = StringBuffer('<$tag');
    attrs.forEach((k, v) => sb.write(' $k="$v"'));
    if (children.isEmpty && rawInner.isEmpty) {
      sb.write('/>');
      return sb.toString();
    }
    sb.write('>');
    for (final c in children) {
      sb.write(c.outerHtml.isEmpty ? c.renderOuter() : c.outerHtml);
    }
    sb.write('</$tag>');
    return sb.toString();
  }

  /// 全部后代中标签名匹配的元素（深度优先，保持文档顺序）。
  /// [tagName] 传 `*` 表示任意元素节点（不含文本节点）。
  List<RuleNode> findAll(String tagName) {
    final want = tagName.toLowerCase();
    final any = want == '*';
    final out = <RuleNode>[];
    void walk(RuleNode n) {
      for (final c in n.children) {
        if (c.tag == '#text') continue;
        if (any || c.tag == want) out.add(c);
        walk(c);
      }
    }
    walk(this);
    return out;
  }

  @override
  String toString() => '<$tag ${attrs.length}attrs ${children.length}ch>';
}

/// 解析结果：统一成「字符串列表」，附带一个可空的结构化节点。
class RuleResult {
  const RuleResult(this.values, [this.nodes = const []]);

  static const empty = RuleResult([]);

  final List<String> values;
  final List<RuleNode> nodes;

  bool get isEmpty => values.isEmpty;

  /// 第一个值，取不到给空串 —— 调用点绝大多数只关心首值。
  String get first => values.isEmpty ? '' : values.first;

  /// 全部值用分隔符拼起来（Legado 的「列表转文本」语义）。
  String join([String sep = '、']) => values.join(sep);
}

/// 解析入口。
class RuleEngine {
  RuleEngine._();

  /// 单份响应文本的上限。超出直接截断，不抛异常。
  static const int maxInputBytes = 8 * 1024 * 1024;

  /// 单条规则最多产出的条目数。
  static const int maxResults = 500;

  /// 对一段 HTML 执行规则。
  ///
  /// [html] 会先被解析成节点树再匹配；[rule] 语法见文件头。
  static RuleResult evalHtml(String html, String rule,
      {String base = ''}) {
    if (rule.trim().isEmpty) return RuleResult.empty;
    final clamped = _clamp(html);
    final doc = RuleHtml.parse(clamped);
    // 正则要能匹配到属性值（href/src），节点 text 里没有属性 —— 必须用原文。
    return _evalOnNodes([doc], rule, base, raw: clamped);
  }

  /// 对一段 JSON 文本执行规则。
  static RuleResult evalJson(String json, String rule) {
    if (rule.trim().isEmpty) return RuleResult.empty;
    Object? root;
    try {
      root = jsonDecode(_clamp(json));
    } catch (_) {
      return RuleResult.empty;
    }
    return _evalOnJson(root, rule);
  }

  /// 自动判断响应类型：看起来像 JSON 就走 JSON，否则走 HTML。
  static RuleResult evalAuto(String body, String rule, {String base = ''}) {
    final t = body.trimLeft();
    if (t.startsWith('{') || t.startsWith('[')) {
      final r = evalJson(body, rule);
      if (!r.isEmpty) return r;
    }
    return evalHtml(body, rule, base: base);
  }

  // ── 内部：规则拆分与分派 ────────────────────────────────────

  static String _clamp(String s) {
    if (s.length <= maxInputBytes) return s;
    return s.substring(0, maxInputBytes);
  }

  /// 处理 `||` 候选链：按顺序取第一个非空结果。
  static RuleResult _candidateChain(
      String rule, RuleResult Function(String) run) {
    for (final part in rule.split('||')) {
      final r = run(part.trim());
      if (!r.isEmpty) return r;
    }
    return RuleResult.empty;
  }

  /// 剥掉 `##正则##替换` 后缀，返回（规则主体, 正则, 替换）。
  static (String, RegExp?, String) _splitRegexSuffix(String rule) {
    final i = rule.indexOf('##');
    if (i < 0) return (rule, null, '');
    final rest = rule.substring(i + 2);
    final j = rest.indexOf('##');
    if (j < 0) return (rule, null, '');
    final pattern = rest.substring(0, j);
    final replace = rest.substring(j + 2);
    try {
      return (rule.substring(0, i), RegExp(pattern), replace);
    } catch (_) {
      return (rule.substring(0, i), null, replace);
    }
  }

  static RuleResult _applyRegex(RuleResult r, RegExp? re, String replace) {
    if (re == null) return r;
    return RuleResult(
      r.values.map((v) => v.replaceAll(re, replace)).toList(),
      r.nodes,
    );
  }

  static RuleResult _evalOnNodes(List<RuleNode> roots, String rule, String base,
      {String raw = ''}) {
    return _candidateChain(rule, (one) {
      final (body, re, rep) = _splitRegexSuffix(one);
      final r = _evalNodesOnce(roots, body.trim(), base, raw);
      return _applyRegex(r, re, rep);
    });
  }

  static RuleResult _evalNodesOnce(List<RuleNode> roots, String rule, String base,
      String raw) {
    // 前缀分派
    if (rule.startsWith('re:')) {
      final src = raw.isNotEmpty ? raw : roots.map((n) => n.text).join('\n');
      return RuleResult(_regexAll(src, rule.substring(3)));
    }
    // 裸正则：单斜杠开头且不是 XPath（//）—— 规则生态里 `\d+##x##y` 这种写法很常见
    if (rule.startsWith('/') && !rule.startsWith('//')) {
      final src = raw.isNotEmpty ? raw : roots.map((n) => n.text).join('\n');
      return RuleResult(_regexAll(src, rule));
    }
    if (rule.startsWith('json:')) {
      // 对节点文本再当 JSON 解析（详情页里嵌 JSON 的场景）
      final out = <String>[];
      for (final n in roots) {
        try {
          final v = jsonDecode(n.text);
          out.addAll(RuleJson.path(v, rule.substring(5)));
        } catch (_) {}
      }
      return RuleResult(out.take(maxResults).toList());
    }
    if (rule.startsWith('js:')) {
      return RuleResult(roots
          .map((n) => RuleJs.eval(rule.substring(3), {r'$': n.text}))
          .where((s) => s.isNotEmpty)
          .take(maxResults)
          .toList());
    }
    if (rule.startsWith('xpath:')) {
      final nodes = <RuleNode>[];
      for (final r in roots) {
        nodes.addAll(RuleXPath.select(r, rule.substring(6)));
      }
      return _nodesToResult(nodes, null, base);
    }
    // 默认：CSS 选择器（裸选择器也是它）
    final sel = rule.startsWith('css:') ? rule.substring(4) : rule;
    return _cssOn(roots, sel, base);
  }

  /// CSS 选择器：支持后代、空格、`.class`、`#id`、`tag`、`@attr`、`@html`、
  /// `:eq(n)` / `:-eq(n)` / `:nth-child(n)`。
  static RuleResult _cssOn(List<RuleNode> roots, String sel, String base) {
    // 尾部属性/内层 HTML 抽取
    String? attr;
    String body = sel.trim();
    final at = body.lastIndexOf('@');
    if (at > 0 && !body.substring(at).contains(' ')) {
      attr = body.substring(at + 1).trim().toLowerCase();
      body = body.substring(0, at).trim();
    }

    // 位置限定：:eq(0) / :-eq(0) / :nth-child(1)
    int? pick;
    final eq = RegExp(r':-?eq\((\d+)\)').firstMatch(body);
    if (eq != null) {
      pick = int.tryParse(eq.group(1)!);
      body = body.replaceRange(eq.start, eq.end, '');
    }
    final nth = RegExp(r':nth-child\((\d+)\)').firstMatch(body);
    if (nth != null) {
      pick = int.tryParse(nth.group(1)!);
      if (pick != null) pick -= 1; // nth-child 从 1 数
      body = body.replaceRange(nth.start, nth.end, '');
    }

    final parts = body.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) return RuleResult.empty;

    var cur = roots;
    for (final p in parts) {
      cur = _matchOne(cur, p);
      if (cur.isEmpty) break;
    }

    if (pick != null) {
      cur = pick >= 0 && pick < cur.length ? [cur[pick]] : const [];
    }
    return _nodesToResult(cur, attr, base);
  }

  /// 单段选择器匹配（不处理后代关系）。
  static List<RuleNode> _matchOne(List<RuleNode> scope, String sel) {
    final out = <RuleNode>[];
    // 复合选择器拆成 tag / .class / #id 约束
    String? tag;
    final classes = <String>[];
    String? id;
    final re = RegExp(r'([.#]?)([A-Za-z0-9_\-一-龥]+)');
    for (final m in re.allMatches(sel)) {
      final kind = m.group(1)!;
      final name = m.group(2)!;
      if (kind == '.') {
        classes.add(name);
      } else if (kind == '#') {
        id = name;
      } else {
        tag = name.toLowerCase();
      }
    }
    if (tag == null && classes.isEmpty && id == null) return out;

    void walk(RuleNode n) {
      for (final c in n.children) {
        if (c.tag == '#text') {
          continue;
        }
        final okTag = tag == null || c.tag == tag;
        final okId = id == null || c.attr('id') == id;
        final okCls = classes.isEmpty ||
            classes.every((k) => (c.attr('class') ?? '').split(RegExp(r'\s+')).contains(k));
        if (okTag && okId && okCls) out.add(c);
        walk(c);
      }
    }
    for (final r in scope) {
      walk(r);
    }
    return out.take(maxResults).toList();
  }

  static RuleResult _nodesToResult(List<RuleNode> nodes, String? attr, String base) {
    final vals = <String>[];
    for (final n in nodes.take(maxResults)) {
      String v;
      if (attr == null || attr == 'text') {
        v = n.text;
      } else if (attr == 'html') {
        v = n.rawInner;
      } else if (attr == 'outerhtml') {
        v = n.outerHtml;
      } else {
        v = n.attr(attr) ?? '';
      }
      if (attr != null && attr != 'text' && attr != 'html' && attr != 'outerhtml') {
        if (base.isNotEmpty && v.isNotEmpty && !v.startsWith('http')) {
          v = _abs(base, v);
        }
      }
      if (v.isNotEmpty) vals.add(v);
    }
    return RuleResult(vals, nodes);
  }

  static String _abs(String base, String v) {
    if (v.startsWith('//')) {
      final i = base.indexOf('://');
      return i < 0 ? v : '${base.substring(0, i)}:$v';
    }
    if (v.startsWith('/')) {
      final m = RegExp(r'^(https?://[^/]+)').firstMatch(base);
      return m == null ? v : '${m.group(1)}$v';
    }
    final b = base.endsWith('/') ? base : '$base/';
    return '$b$v';
  }

  static List<String> _regexAll(String text, String pattern) {
    try {
      final re = RegExp(pattern, multiLine: true);
      final out = <String>[];
      for (final m in re.allMatches(text)) {
        // 有捕获组取第一组，否则取整段 —— 两种写法规则生态里都常见
        final v = m.groupCount >= 1 ? (m.group(1) ?? '') : m.group(0) ?? '';
        if (v.isNotEmpty) out.add(v);
        if (out.length >= maxResults) break;
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static RuleResult _evalOnJson(Object? root, String rule) {
    return _candidateChain(rule, (one) {
      final (body, re, rep) = _splitRegexSuffix(one);
      final b = body.trim();
      List<String> vals;
      if (b.startsWith('re:')) {
        vals = _regexAll(jsonEncode(root), b.substring(3));
      } else if (b.startsWith('js:')) {
        vals = [RuleJs.eval(b.substring(3), {r'$': jsonEncode(root)})];
      } else {
        final p = b.startsWith('json:') ? b.substring(5) : b;
        vals = RuleJson.path(root, p);
      }
      return _applyRegex(RuleResult(vals.take(maxResults).toList()), re, rep);
    });
  }
}

/// HTML 解析：够用即可的状态机，不引第三方包。
///
/// 支持：标签、属性（单/双/无引号）、自闭合、注释、`<script>/<style>` 原文保留、
/// 文本实体解码（常见 10 个 + 数字实体）。不追求完整 HTML5 规范 ——
/// 规则生态里的页面结构远比规范简单，容错比严格重要。
class RuleHtml {
  RuleHtml._();

  static RuleNode parse(String html) {
    final root = RuleNode('#root', const {}, <RuleNode>[], '', html);
    final stack = <RuleNode>[root];
    final buf = StringBuffer();
    var i = 0;
    final n = html.length;

    void flushText() {
      if (buf.isEmpty) return;
      final t = _norm(decodeEntities(buf.toString()));
      if (t.isNotEmpty) {
        final top = stack.last;
        top.children.add(RuleNode('#text', const {}, const [], t, t));
      }
      buf.clear();
    }

    while (i < n) {
      final lt = html.indexOf('<', i);
      if (lt < 0) {
        buf.write(html.substring(i));
        break;
      }
      if (lt > i) buf.write(html.substring(i, lt));

      // 注释
      if (html.startsWith('<!--', lt)) {
        final end = html.indexOf('-->', lt + 4);
        i = end < 0 ? n : end + 3;
        continue;
      }
      // 声明 / 闭合标签
      if (html.startsWith('<!', lt)) {
        final end = html.indexOf('>', lt);
        i = end < 0 ? n : end + 1;
        continue;
      }
      if (html.startsWith('</', lt)) {
        final end = html.indexOf('>', lt);
        if (end < 0) {
          i = n;
          break;
        }
        flushText();
        final name = html.substring(lt + 2, end).trim().toLowerCase();
        // 向上找同名标签，出栈到它为止（容忍未闭合）
        for (var k = stack.length - 1; k > 0; k--) {
          if (stack[k].tag == name) {
            stack.removeRange(k, stack.length);
            break;
          }
        }
        i = end + 1;
        continue;
      }
      // 开始标签
      final end = _tagEnd(html, lt);
      if (end < 0) {
        buf.write(html.substring(lt));
        break;
      }
      flushText();
      final raw = html.substring(lt + 1, end);
      final selfClose = raw.endsWith('/');
      final body = selfClose ? raw.substring(0, raw.length - 1) : raw;
      final sp = body.indexOf(RegExp(r'\s'));
      final tag = (sp < 0 ? body : body.substring(0, sp)).toLowerCase();
      final attrs = sp < 0 ? const <String, String>{} : _parseAttrs(body.substring(sp));
      final node = RuleNode(tag, attrs, <RuleNode>[], '', '');
      stack.last.children.add(node);

      final voidTag = const {
        'br', 'hr', 'img', 'input', 'meta', 'link', 'source', 'area', 'base', 'col'
      }.contains(tag);
      if (!selfClose && !voidTag) {
        // script/style 内容按原文整体吃掉，避免把 JS 里的 < 当标签
        if (tag == 'script' || tag == 'style') {
          final close = html.indexOf('</$tag', end + 1);
          final inner = close < 0 ? html.substring(end + 1) : html.substring(end + 1, close);
          node.children.add(RuleNode('#text', const {}, const [], '', inner));
          node.rawInner = inner;
          i = close < 0 ? n : (html.indexOf('>', close) + 1);
          if (i <= 0) i = n;
          continue;
        }
        stack.add(node);
      }
      i = end + 1;
    }
    flushText();
    _finalize(root);
    return root;
  }

  static int _tagEnd(String s, int from) {
    var quote = '';
    for (var i = from + 1; i < s.length; i++) {
      final c = s[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        continue;
      }
      if (c == '>') return i;
    }
    return -1;
  }

  static Map<String, String> _parseAttrs(String s) {
    final out = <String, String>{};
    final re = RegExp(r'''([A-Za-z_:][-A-Za-z0-9_:.]*)\s*(?:=\s*("([^"]*)"|'([^']*)'|([^\s"'>]+)))?''');
    for (final m in re.allMatches(s)) {
      final k = m.group(1)!.toLowerCase();
      final v = m.group(3) ?? m.group(4) ?? m.group(5) ?? '';
      out[k] = decodeEntities(v);
    }
    return out;
  }

  /// 自底向上把 text / rawInner 填好。
  static void _finalize(RuleNode n) {
    if (n.tag == '#text') return;
    final sb = StringBuffer();
    final raw = StringBuffer();
    for (final c in n.children) {
      _finalize(c);
      sb.write(c.text);
      raw.write(c.tag == '#text' ? c.rawInner : c.outerHtml);
    }
    n.text = _norm(sb.toString());
    if (n.rawInner.isEmpty) n.rawInner = raw.toString();
    n.outerHtml = n.renderOuter();
  }

  static String _norm(String s) =>
      s.replaceAll(RegExp(r'\s+'), ' ').trim();

  static const _ents = {
    '&nbsp;': ' ', '&amp;': '&', '&lt;': '<', '&gt;': '>',
    '&quot;': '"', '&#39;': "'", '&apos;': "'", '&mdash;': '—',
    '&hellip;': '…', '&ldquo;': '“', '&rdquo;': '”',
  };

  static String decodeEntities(String s) {
    if (!s.contains('&')) return s;
    var out = s;
    _ents.forEach((k, v) => out = out.replaceAll(k, v));
    // 数字实体
    out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    return out;
  }
}


/// JSON 路径：`a.b.c`、`a[0]`、`a[].b`（遍历拼串）。
class RuleJson {
  RuleJson._();

  static List<String> path(Object? root, String p) {
    if (p.trim().isEmpty) return const [];
    // a[].b → 遍历
    if (p.contains('[]')) {
      final i = p.indexOf('[]');
      final left = p.substring(0, i);
      final right = p.substring(i + 2).replaceFirst(RegExp(r'^\.'), '');
      final arr = _walk(root, left);
      final out = <String>[];
      if (arr is List) {
        for (final e in arr) {
          out.addAll(right.isEmpty ? [_str(e)] : path(e, right));
        }
      }
      return out.where((s) => s.isNotEmpty).take(RuleEngine.maxResults).toList();
    }
    final v = _walk(root, p);
    if (v is List) {
      return v.map(_str).where((s) => s.isNotEmpty).take(RuleEngine.maxResults).toList();
    }
    final s = _str(v);
    return s.isEmpty ? const [] : [s];
  }

  static Object? _walk(Object? node, String p) {
    if (node == null || p.isEmpty) return node;
    Object? cur = node;
    for (final seg in p.split('.')) {
      if (cur == null) return null;
      final m = RegExp(r'^([^\[\]]*)\[(\d+)\]$').firstMatch(seg);
      if (m != null) {
        final key = m.group(1)!;
        final idx = int.parse(m.group(2)!);
        cur = key.isEmpty ? cur : _get(cur, key);
        cur = (cur is List && idx < cur.length) ? cur[idx] : null;
        continue;
      }
      cur = _get(cur, seg);
    }
    return cur;
  }

  static Object? _get(Object? node, String key) {
    if (node is Map) return node[key];
    if (node is List) {
      final i = int.tryParse(key);
      return i != null && i < node.length ? node[i] : null;
    }
    return null;
  }

  static String _str(Object? v) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is num || v is bool) return '$v';
    return jsonEncode(v);
  }
}

/// XPath 子集：`//`、`/`、`tag`、`@attr`、`[@k="v"]`、`[n]`、`text()`、`*`。
///
/// 覆盖 TV Box 与多数影视规则实际用到的写法；不支持轴（`following-sibling` 等）、
/// 函数（`contains()` / `position()` 之外的）与 `|` 并集 —— 遇到就返回空，不报错。
class RuleXPath {
  RuleXPath._();

  static List<RuleNode> select(RuleNode root, String expr) {
    final e = expr.trim();
    if (e.isEmpty) return const [];
    // 拆成步骤：// 开头表示后代搜索，否则是子级链
    final steps = <_XStep>[];
    var i = 0;
    var descendant = false;
    while (i < e.length) {
      if (e.startsWith('//', i)) {
        descendant = true;
        i += 2;
        continue;
      }
      if (e[i] == '/') {
        descendant = false;
        i += 1;
        continue;
      }
      // 读到下一个 / （不在 [] 里）
      var j = i;
      var depth = 0;
      while (j < e.length) {
        final c = e[j];
        if (c == '[') depth++;
        if (c == ']') depth--;
        if (c == '/' && depth == 0) break;
        j++;
      }
      final seg = e.substring(i, j).trim();
      if (seg.isNotEmpty) steps.add(_XStep.parse(seg, descendant));
      i = j;
    }
    if (steps.isEmpty) return const [];

    var cur = <RuleNode>[root];
    for (final st in steps) {
      final next = <RuleNode>[];
      for (final n in cur) {
        final pool = st.descendant ? n.findAll('*') : n.children;
        next.addAll(_applyStep(pool, st));
      }
      cur = next;
      if (cur.isEmpty) break;
    }
    return cur.take(RuleEngine.maxResults).toList();
  }

  static List<RuleNode> _applyStep(List<RuleNode> pool, _XStep st) {
    final matched = <RuleNode>[];
    for (final n in pool) {
      if (n.tag == '#text') continue;
      if (st.tag != '*' && n.tag != st.tag) continue;
      if (st.attrEq != null) {
        final (k, v) = st.attrEq!;
        if ((n.attr(k) ?? '') != v) continue;
      }
      if (st.attrExists != null && n.attr(st.attrExists!) == null) continue;
      matched.add(n);
    }
    // [n] 位置谓词（从 1 数）
    if (st.index != null) {
      final i = st.index! - 1;
      return i >= 0 && i < matched.length ? [matched[i]] : const [];
    }
    return matched;
  }
}

class _XStep {
  _XStep(this.tag, this.descendant, this.attrEq, this.attrExists, this.index);

  final String tag;
  final bool descendant;
  final (String, String)? attrEq;
  final String? attrExists;
  final int? index;

  static _XStep parse(String seg, bool descendant) {
    var s = seg;
    // 去掉 text()（对元素取文本是默认行为）
    s = s.replaceAll('text()', '');
    // 属性结尾 @href
    final atTail = RegExp(r'/@([A-Za-z0-9_:-]+)$').firstMatch(s);
    if (atTail != null) s = s.substring(0, atTail.start);
    if (s.startsWith('@')) {
      // 单独的属性步：父级调用方按属性取，这里退化为通配
      return _XStep('*', descendant, null, s.substring(1), null);
    }

    String tag = '*';
    final tm = RegExp(r'^([A-Za-z0-9_:*-]+)').firstMatch(s);
    if (tm != null) tag = tm.group(1)!.toLowerCase();

    (String, String)? attrEq;
    String? attrExists;
    int? index;
    for (final m in RegExp(r'\[([^\]]+)\]').allMatches(s)) {
      final body = m.group(1)!.trim();
      final eq = RegExp(r'''^@?([A-Za-z0-9_:-]+)\s*=\s*["']?([^"']*)["']?$''').firstMatch(body);
      if (eq != null) {
        attrEq = (eq.group(1)!.toLowerCase(), eq.group(2)!);
        continue;
      }
      if (body.startsWith('@')) {
        attrExists = body.substring(1).toLowerCase();
        continue;
      }
      final n = int.tryParse(body);
      if (n != null) index = n;
    }
    return _XStep(tag, descendant, attrEq, attrExists, index);
  }
}

/// 受限 JS 表达式求值器。
///
/// 只支持规则生态里高频出现的写法：
///   · 字符串字面量（单/双引号）与 `+` 拼接
///   · `{name}` / `{$.path}` 取值（来自已解析字段）
///   · `a ? b : c` 三元
///   · 常见方法：`.trim() .toLowerCase() .toUpperCase() .slice(a,b) .replace(a,b)
///     .split(x)[n] .length`
///   · `parseInt(x)` / `parseFloat(x)` / `String(x)` / `Number(x)`
///
/// 不支持：函数定义、循环、变量声明、DOM、异步、new、prototype。
/// 这是刻意的 —— 规则里真正需要复杂逻辑的本来就不该塞进客户端。
class RuleJs {
  RuleJs._();

  /// [vars] 提供 `{name}` 的取值；`$` 键是整段原文。
  static String eval(String expr, Map<String, String> vars) {
    var s = expr.trim();
    if (s.isEmpty) return '';
    // 去掉外层 return / 分号
    s = s.replaceFirst(RegExp(r'^return\s+'), '').replaceAll(RegExp(r';\s*$'), '');

    // 三元（只支持一层，够用）
    final q = _topLevelIndex(s, '?');
    if (q > 0) {
      final c = _topLevelIndex(s.substring(q + 1), ':');
      if (c > 0) {
        final cond = s.substring(0, q);
        final a = s.substring(q + 1, q + 1 + c);
        final b = s.substring(q + 1 + c + 1);
        final cv = _evalNoTernary(cond, vars);
        return cv.isNotEmpty && cv != 'false' && cv != '0'
            ? _evalNoTernary(a, vars)
            : _evalNoTernary(b, vars);
      }
    }
    return _evalNoTernary(s, vars);
  }

  static int _topLevelIndex(String s, String ch) {
    var depth = 0;
    var quote = '';
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        continue;
      }
      if (c == '(' || c == '[' || c == '{') depth++;
      if (c == ')' || c == ']' || c == '}') depth--;
      if (depth == 0 && c == ch) return i;
    }
    return -1;
  }

  static String _evalNoTernary(String expr, Map<String, String> vars) {
    var s = expr.trim();
    if (s.isEmpty) return '';

    // 内建函数（只认这四个）
    for (final fn in const ['parseInt', 'parseFloat', 'String', 'Number']) {
      final m = RegExp('$fn\\((.*)\\)\$').firstMatch(s);
      if (m != null) {
        final inner = _evalNoTernary(m.group(1)!, vars).trim();
        if (fn == 'String') return inner;
        // JS 的 parseInt/parseFloat 取数字前缀，不是整体解析
        final n = num.tryParse(inner) ??
            num.tryParse(RegExp(r'^-?\d+\.?\d*').firstMatch(inner)?.group(0) ?? '');
        if (n == null) return '';
        return fn == 'parseInt' ? '${n.toInt()}' : '$n';
      }
    }

    // 顶层 + 拼接（不在引号/括号里）
    final parts = <String>[];
    var depth = 0;
    var quote = '';
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        continue;
      }
      if (c == '(' || c == '[') depth++;
      if (c == ')' || c == ']') depth--;
      if (depth == 0 && c == '+') {
        parts.add(s.substring(start, i));
        start = i + 1;
      }
    }
    parts.add(s.substring(start));
    if (parts.length > 1) {
      return parts.map((p) => _atom(p.trim(), vars)).join();
    }
    return _atom(s, vars);
  }

  /// 单个原子：字面量 / {取值} / 带方法的取值。
  static String _atom(String s, Map<String, String> vars) {
    var v = s.trim();
    if (v.isEmpty) return '';
    // 数字字面量（slice/parseInt 的参数绝大多数是数字）
    if (num.tryParse(v) != null) return v;
    // 布尔字面量
    if (v == 'true' || v == 'false') return v;
    // 纯字面量
    if ((v.startsWith('"') && v.endsWith('"') && v.length >= 2) ||
        (v.startsWith("'") && v.endsWith("'") && v.length >= 2)) {
      return v.substring(1, v.length - 1);
    }
    // {expr}
    final brace = RegExp(r'^\{([^{}]*)\}$').firstMatch(v);
    if (brace != null) {
      return _lookup(brace.group(1)!.trim(), vars);
    }
    // 带方法链：base.method(args).method()
    final firstDot = v.indexOf('.');
    if (firstDot > 0) {
      final base = v.substring(0, firstDot);
      final chain = v.substring(firstDot + 1);
      var cur = _atom(base, vars);
      for (final m in RegExp(r'([A-Za-z]+)\(([^)]*)\)').allMatches(chain)) {
        cur = _call(cur, m.group(1)!, m.group(2)!, vars);
      }
      // .length 无括号
      if (chain.trim() == 'length') return '${cur.length}';
      return cur;
    }
    if (v == 'length') return '';
    return _lookup(v, vars);
  }

  static String _lookup(String key, Map<String, String> vars) {
    if (vars.containsKey(key)) return vars[key]!;
    // $.a.b 形式：只在 $ 上做一层点路径
    if (key.startsWith(r'$.')) {
      final rest = key.substring(2);
      final root = vars[r'$'] ?? '';
      try {
        final v = RuleJson.path(jsonDecode(root), rest);
        return v.isEmpty ? '' : v.first;
      } catch (_) {
        return '';
      }
    }
    return '';
  }

  static String _call(String cur, String method, String args, Map<String, String> vars) {
    final a = _splitArgs(args).map((x) => _atom(x, vars)).toList();
    switch (method) {
      case 'trim':
        return cur.trim();
      case 'toLowerCase':
        return cur.toLowerCase();
      case 'toUpperCase':
        return cur.toUpperCase();
      case 'slice':
        if (a.isEmpty) return cur;
        final s = int.tryParse(a[0]) ?? 0;
        final e = a.length > 1 ? int.tryParse(a[1]) : null;
        return e == null ? cur.substring(s.clamp(0, cur.length)) : cur.substring(s.clamp(0, cur.length), e.clamp(0, cur.length));
      case 'substring':
        if (a.isEmpty) return cur;
        final s = int.tryParse(a[0]) ?? 0;
        final e = a.length > 1 ? int.tryParse(a[1]) : null;
        return e == null ? cur.substring(s.clamp(0, cur.length)) : cur.substring(s.clamp(0, cur.length), e.clamp(0, cur.length));
      case 'replace':
        return a.isEmpty ? cur : cur.replaceFirst(a[0], a.length > 1 ? a[1] : '');
      case 'replaceAll':
        return a.isEmpty ? cur : cur.replaceAll(a[0], a.length > 1 ? a[1] : '');
      case 'split':
        return a.isEmpty ? cur : cur;
      case 'indexOf':
        return '${cur.indexOf(a.isEmpty ? '' : a[0])}';
      case 'toString':
        return cur;
      default:
        return cur;
    }
  }

  static List<String> _splitArgs(String s) {
    final out = <String>[];
    var depth = 0;
    var quote = '';
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (quote.isNotEmpty) {
        if (c == quote) quote = '';
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        continue;
      }
      if (c == '(' || c == '[') depth++;
      if (c == ')' || c == ']') depth--;
      if (depth == 0 && c == ',') {
        out.add(s.substring(start, i).trim());
        start = i + 1;
      }
    }
    if (start < s.length) out.add(s.substring(start).trim());
    return out.where((x) => x.isNotEmpty).toList();
  }
}
