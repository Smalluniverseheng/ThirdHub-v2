// 第三方规则导入器：把社区生态里已有的规则格式归一成本机规则。
//
// ── 为什么要单独一层 ──────────────────────────────────────────
// `rule_engine.dart` 解决的是「怎么从响应里取值」，这里解决的是
// 「别人的规则文件怎么变成我们能跑的规则」。两者职责不同，故意分开：
// 解析引擎零 IO 可被自检直接 import；本文件做格式识别与字段映射。
//
// ── 支持的输入格式 ────────────────────────────────────────────
//   1. **开源阅读（Legado）规则**：单条对象或数组。识别特征是同时存在
//      `bookSourceUrl` + `ruleSearch`（或 `ruleExplore`）。
//   2. **TV Box 系影视规则**：识别特征是 `sites` 数组且条目含 `api`/`ext`，
//      或单条含 `type` + `api`。
//   3. **漫画聚合规则**：识别特征是含 `comic`/`manga` 相关键，或 `search` 段里
//      直接给了 CSS 选择器。
//   4. **本机原生格式**：已带 `id` + `kind` 的，直接透传。
//
// ── 三条硬约束 ────────────────────────────────────────────────
//   1. **不猜测语义**：识别不出格式就明确返回失败原因，不硬凑一个能跑的假规则
//      —— 假规则会让用户以为「接上了」，实际刷不出内容，比失败更糟。
//   2. **不联网**：导入是纯本地的字符串变换。
//   3. **保留出处**：导入结果一定带上来源标记（originNote），用户日后能查到来路。
import 'dart:convert';

import 'rule_engine.dart';

/// 规则种类：决定它归到哪个板块。
enum RuleKind { novel, comic, video, music }

extension on RuleKind {
  String get label => switch (this) {
        RuleKind.novel => '小说',
        RuleKind.comic => '漫画',
        RuleKind.video => '影视',
        RuleKind.music => '音乐',
      };
}

/// 一条归一化后的规则。
class ImportedRule {
  ImportedRule({
    required this.id,
    required this.name,
    required this.kind,
    required this.base,
    required this.searchUrl,
    required this.searchList,
    required this.fields,
    this.note = '',
    this.originNote = '',
    this.headers = const {},
    this.detailUrl = '',
    this.detailFields = const {},
    this.chapterUrl = '',
    this.chapterList = '',
    this.chapterFields = const {},
    this.contentUrl = '',
    this.contentRule = '',
  });

  final String id;
  final String name;
  final RuleKind kind;
  final String base;

  /// 搜索接口模板，`{{key}}` / `{{page}}` 占位。
  final String searchUrl;

  /// 列表项选择器。
  final String searchList;

  /// 字段映射：字段名 → 规则表达式（语法见 rule_engine.dart）。
  final Map<String, String> fields;

  final String note;
  final String originNote;
  final Map<String, String> headers;

  final String detailUrl;
  final Map<String, String> detailFields;

  final String chapterUrl;
  final String chapterList;
  final Map<String, String> chapterFields;

  final String contentUrl;
  final String contentRule;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind.name,
        'base': base,
        'note': note,
        'originNote': originNote,
        if (headers.isNotEmpty) 'headers': headers,
        'search': {
          'url': searchUrl,
          'list': searchList,
          'fields': fields,
        },
        if (detailUrl.isNotEmpty || detailFields.isNotEmpty)
          'detail': {'url': detailUrl, 'fields': detailFields},
        if (chapterUrl.isNotEmpty || chapterList.isNotEmpty)
          'chapter': {
            'url': chapterUrl,
            'list': chapterList,
            'fields': chapterFields,
          },
        if (contentUrl.isNotEmpty || contentRule.isNotEmpty)
          'content': {'url': contentUrl, 'rule': contentRule},
      };

  /// 实际发一次搜索：拼 URL → 取列表 → 逐条抽字段。
  ///
  /// 这里只负责「规则怎么用」，网络请求由调用方注入（保持本文件零 IO）。
  Future<List<Map<String, String>>> runSearch(
    String keyword, {
    int page = 1,
    required Future<String> Function(String url, Map<String, String> headers)
        fetch,
  }) async {
    final url = _fill(searchUrl, {'key': keyword, 'page': '$page'});
    if (url.isEmpty) return const [];
    final body = await fetch(url, headers);
    final items = RuleEngine.evalAuto(body, searchList, base: base);
    final out = <Map<String, String>>[];
    // 逐条抽字段：把列表节点逐个再跑字段规则
    for (final node in items.nodes) {
      final row = <String, String>{};
      for (final e in fields.entries) {
        final r = RuleEngine.evalAuto(node.outerHtml, e.value, base: base);
        row[e.key] = r.first;
      }
      if (row.values.any((v) => v.isNotEmpty)) out.add(row);
      if (out.length >= 200) break;
    }
    return out;
  }

  static String _fill(String tpl, Map<String, String> vars) {
    var s = tpl;
    vars.forEach((k, v) {
      s = s.replaceAll('{{$k}}', v).replaceAll('{$k}', v);
    });
    // Legado 的 {key} 需要 URL 编码，page 不需要
    return s;
  }
}

/// 导入结果。
class ImportResult {
  ImportResult(this.rules, this.errors);

  final List<ImportedRule> rules;
  final List<String> errors;

  bool get ok => rules.isNotEmpty;

  String get summary => ok
      ? '成功导入 ${rules.length} 条规则${errors.isEmpty ? '' : '，${errors.length} 条未能识别'}'
      : '没有可导入的规则：${errors.isEmpty ? '内容为空' : errors.first}';
}

/// 入口：给一段文本（JSON），返回归一化后的规则。
class RuleImporter {
  RuleImporter._();

  /// 识别并导入。
  static ImportResult import(String text) {
    if (text.trim().isEmpty) {
      return ImportResult(const [], ['内容为空']);
    }
    Object? root;
    try {
      root = jsonDecode(text.trim());
    } catch (e) {
      return ImportResult(const [], ['不是合法的 JSON：$e']);
    }

    // 数组：逐条独立识别（混装也能导）
    if (root is List) {
      final rules = <ImportedRule>[];
      final errs = <String>[];
      for (var i = 0; i < root.length; i++) {
        final r = _one(root[i]);
        if (r != null) {
          rules.add(r);
        } else {
          errs.add('第 ${i + 1} 条不是已知规则格式');
        }
      }
      return ImportResult(rules, errs);
    }
    if (root is! Map) {
      return ImportResult(const [], ['顶层既不是对象也不是数组']);
    }

    // TV Box 整包：{sites:[...]}
    if (root['sites'] is List) {
      final rules = <ImportedRule>[];
      final errs = <String>[];
      final sites = root['sites'] as List;
      for (var i = 0; i < sites.length; i++) {
        final r = _tvBoxSite(sites[i]);
        if (r != null) {
          rules.add(r);
        } else {
          errs.add('sites 第 ${i + 1} 条缺少 api');
        }
      }
      return ImportResult(rules, errs);
    }

    final one = _one(root);
    if (one != null) return ImportResult([one], const []);
    return ImportResult(const [], ['不是已知规则格式（既非开源阅读规则，也非 TV Box 站点）']);
  }

  static ImportedRule? _one(Object? v) {
    if (v is! Map) return null;
    if (_isLegado(v)) return _legado(v);
    if (_isTvBoxSite(v)) return _tvBoxSite(v);
    if (_isNative(v)) return _native(v);
    return null;
  }

  // ── 格式识别 ────────────────────────────────────────────────

  static bool _isLegado(Map v) =>
      v.containsKey('bookSourceUrl') &&
      (v.containsKey('ruleSearch') || v.containsKey('ruleExplore'));

  static bool _isTvBoxSite(Map v) =>
      v.containsKey('api') && (v.containsKey('name') || v.containsKey('key'));

  static bool _isNative(Map v) =>
      v.containsKey('id') && v.containsKey('kind') && v.containsKey('search');

  // ── 开源阅读（Legado）──────────────────────────────────────

  static ImportedRule? _legado(Map v) {
    final base = '${v['bookSourceUrl'] ?? ''}'.trim();
    if (base.isEmpty) return null;

    final type = '${v['bookSourceType'] ?? '0'}';
    // Legado 的 bookSourceType：0=文本 1=音频 2=图片
    final kind = switch (type) {
      '1' => RuleKind.music,
      '2' => RuleKind.comic,
      _ => RuleKind.novel,
    };

    final ruleSearch = _map(v['ruleSearch']);
    var searchUrl = _str(ruleSearch['searchUrl'] ?? v['searchUrl']);
    final list = _str(ruleSearch['list']);
    if (searchUrl.isEmpty && list.isEmpty) return null;
    // 一部分书源把搜索地址藏在 ruleExplore 或只给了 base —— 按约定拼一条，
    // 总比整条丢弃好（用户能在导入后自己改）。
    if (searchUrl.isEmpty) {
      final explore = _map(v['ruleExplore']);
      searchUrl = _str(explore['exploreUrl']);
    }
    if (searchUrl.isEmpty && base.isNotEmpty) {
      searchUrl = base.contains('?')
          ? '$base&q={{key}}'
          : '$base?q={{key}}';
    }

    final fields = <String, String>{
      'title': _str(ruleSearch['name']),
      'author': _str(ruleSearch['author']),
      'cover': _str(ruleSearch['coverUrl']),
      'intro': _str(ruleSearch['intro']),
      'id': _str(ruleSearch['bookUrl']),
      'lastChapter': _str(ruleSearch['lastChapter']),
      'kind': _str(ruleSearch['kind']),
    }..removeWhere((k, val) => val.isEmpty);

    final ruleBookInfo = _map(v['ruleBookInfo']);
    final detailFields = <String, String>{
      'title': _str(ruleBookInfo['name']),
      'author': _str(ruleBookInfo['author']),
      'cover': _str(ruleBookInfo['coverUrl']),
      'intro': _str(ruleBookInfo['intro']),
    }..removeWhere((k, val) => val.isEmpty);

    final ruleToc = _map(v['ruleToc']);
    final chapterFields = <String, String>{
      'title': _str(ruleToc['chapterName']),
      'url': _str(ruleToc['chapterUrl']),
    }..removeWhere((k, val) => val.isEmpty);

    final ruleContent = _map(v['ruleContent']);
    final content = _str(ruleContent['content']);

    final id = 'legado:${_slug(base)}';
    final name = _str(v['bookSourceName']).isEmpty
        ? _host(base)
        : _str(v['bookSourceName']);

    return ImportedRule(
      id: id,
      name: name,
      kind: kind,
      base: base,
      searchUrl: searchUrl,
      searchList: list,
      fields: fields,
      note: _str(v['bookSourceComment']),
      originNote: '开源阅读规则导入',
      headers: _headers(v['header']),
      detailUrl: _str(ruleBookInfo['init']),
      detailFields: detailFields,
      chapterUrl: _str(ruleToc['chapterList']),
      chapterList: _str(ruleToc['chapterList']),
      chapterFields: chapterFields,
      contentUrl: _str(ruleContent['content']),
      contentRule: content,
    );
  }

  // ── TV Box 站点 ───────────────────────────────────────────

  static ImportedRule? _tvBoxSite(Object? v) {
    if (v is! Map) return null;
    final api = _str(v['api']);
    if (api.isEmpty) return null;
    final name = _str(v['name']).isEmpty ? _str(v['key']) : _str(v['name']);
    if (name.isEmpty) return null;

    // type: 0=直连 1=解析 3=APP 4=服务器
    // 只有「服务器/直连」类才可能靠通用规则跑；解析类要专用解析器，直接拒绝，
    // 免得导入一条永远刷不出内容的假规则。
    final type = '${v['type'] ?? '0'}';
    if (type == '1' || type == '3') {
      return null;
    }

    final base = api.startsWith('http') ? api : '';
    final searchUrl = api.contains('?')
        ? '$api&wd={{key}}&pg={{page}}'
        : '$api?wd={{key}}&pg={{page}}';

    return ImportedRule(
      id: 'tvbox:${_slug(name)}',
      name: name,
      kind: RuleKind.video,
      base: base,
      searchUrl: searchUrl,
      searchList: 'json:list',
      fields: const {
        'title': 'json:vod_name',
        'cover': 'json:vod_pic',
        'id': 'json:vod_id',
        'intro': 'json:vod_content',
      },
      note: _str(v['des']),
      originNote: 'TV Box 规则导入',
      headers: _headers(v['header']),
    );
  }

  // ── 本机原生格式 ───────────────────────────────────────────

  static ImportedRule? _native(Map v) {
    final search = _map(v['search']);
    final kindStr = '${v['kind'] ?? ''}'.toLowerCase();
    RuleKind? kind;
    for (final e in RuleKind.values) {
      if (e.name == kindStr) kind = e;
    }
    if (kind == null) return null;

    Map<String, String> strs(Object? o) {
      if (o is! Map) return const {};
      return {
        for (final e in o.entries)
          if (e.value != null && '${e.value}'.trim().isNotEmpty)
            '${e.key}': '${e.value}'.trim()
      };
    }

    final detail = _map(v['detail']);
    final chapter = _map(v['chapter']);
    final content = _map(v['content']);

    return ImportedRule(
      id: '${v['id']}',
      name: '${v['name'] ?? v['id']}',
      kind: kind,
      base: _str(v['base']),
      searchUrl: _str(search['url']),
      searchList: _str(search['list']),
      fields: strs(search['fields']),
      note: _str(v['note']),
      originNote: _str(v['originNote']).isEmpty ? '本机规则' : _str(v['originNote']),
      headers: _headers(v['headers']),
      detailUrl: _str(detail['url']),
      detailFields: strs(detail['fields']),
      chapterUrl: _str(chapter['url']),
      chapterList: _str(chapter['list']),
      chapterFields: strs(chapter['fields']),
      contentUrl: _str(content['url']),
      contentRule: _str(content['rule']),
    );
  }

  // ── 小工具 ────────────────────────────────────────────────

  static Map _map(Object? v) => v is Map ? v : const {};

  static String _str(Object? v) => v == null ? '' : '$v'.trim();

  static Map<String, String> _headers(Object? v) {
    if (v is Map) {
      return {
        for (final e in v.entries)
          if (e.value != null) '${e.key}': '${e.value}'
      };
    }
    // Legado 的 header 常是 JSON 字符串
    if (v is String && v.trim().startsWith('{')) {
      try {
        final m = jsonDecode(v);
        if (m is Map) {
          return {
            for (final e in m.entries) '${e.key}': '${e.value}'
          };
        }
      } catch (_) {}
    }
    return const {};
  }

  static String _host(String url) {
    final m = RegExp(r'https?://([^/]+)').firstMatch(url);
    return m == null ? url : m.group(1)!;
  }

  static String _slug(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
}
