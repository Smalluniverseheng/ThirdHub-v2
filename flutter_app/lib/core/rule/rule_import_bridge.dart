// 第三方规则 → 内置源的桥接层。
//
// ── 为什么单独一层 ──────────────────────────────────────────
// `rule_importer.dart` 把开源阅读/TV Box/漫画规则归一成 ImportedRule，
// `free_source_manage_page.dart` 只会用 FreeSourceBundle.parse() 安装内置格式。
// 这层把前者转成后者能吃的东西，让两个入口（文件/粘贴板）自动支持所有格式。
//
// 关键设计：
//   1. **先试内置格式，失败再试第三方** —— 老用户导入内置包的行为零变化。
//   2. 第三方规则一律标记为 SourceOrigin.user + thirdPartyRule 授权，
//      合规口径和「允许运行我导入的源」开关完全一致。
//   3. 明确回报识别结果与失败原因 —— 不把跑不通的规则假装成已接入。
import 'dart:convert';

import '../free/free_bundle.dart';
import '../free/free_models.dart';
import '../free/free_spec.dart';
import 'rule_importer.dart';

class RuleImportBridge {
  RuleImportBridge._();

  /// 统一的导入入口结果。
  static BridgeResult parse(String raw) {
    // ① 先试内置格式（原有行为，保证零回归）
    final native = FreeSourceBundle.parse(raw, origin: SourceOrigin.user);
    if (native.bundle != null) {
      return BridgeResult(native, null);
    }

    // ② 再试第三方规则
    final imported = RuleImporter.import(raw);
    if (imported.rules.isEmpty) {
      // 两种格式都不认：把内置格式的原始错误给用户（更贴近他手里的文件）
      return BridgeResult(native, imported.errors);
    }

    // ③ 转成内置包
    final sources = <Map<String, dynamic>>[];
    for (final r in imported.rules) {
      sources.add(_toSpec(r));
    }
    final wrapped = jsonEncode({
      'schema': 1,
      'name': '导入的规则',
      'sources': sources,
    });
    final converted = FreeSourceBundle.parse(wrapped, origin: SourceOrigin.user);
    return BridgeResult(converted, imported.errors);
  }

  static Map<String, dynamic> _toSpec(ImportedRule r) {
    // ★ kind 映射：ImportedRule 用 novel，内置 FreeKind 用 book —— 不同名！
    //   不映射会直接被 FreeSourceSpec.parse 判为「缺 kind」整条丢弃。
    final kindName = switch (r.kind) {
      RuleKind.novel => 'book',
      RuleKind.comic => 'comic',
      RuleKind.video => 'video',
      RuleKind.music => 'music',
    };
    // ★ 内置 FreeAction.parse 读的是 path，不是 url —— 写错会被整条丢弃。
    final search = <String, dynamic>{
      'path': r.searchUrl,
      'list': r.searchList,
      'fields': r.fields,
      'fetch': _guessFetch(r.searchList),
    };
    if (r.headers.isNotEmpty) search['headers'] = r.headers;

    final out = <String, dynamic>{
      'id': _safeId(r.id),
      'name': r.name,
      'kind': kindName,
      // 第三方规则一律按最严授权处理
      'license': LicenseKind.thirdPartyRule.name,
      'attribution': r.originNote,
      'termsUrl': '',
      'note': r.note.isEmpty ? r.originNote : '${r.note} · ${r.originNote}',
      'base': r.base,
      'origin': SourceOrigin.user.name,
      'originNote': r.originNote,
      'search': search,
    };

    if (r.detailUrl.isNotEmpty || r.detailFields.isNotEmpty) {
      out['detail'] = {
        if (r.detailUrl.isNotEmpty) 'path': r.detailUrl,
        'fetch': _guessFetch(r.detailFields.values.isNotEmpty
            ? r.detailFields.values.first
            : ''),
        'map': r.detailFields,
      };
    }
    return out;
  }

  /// 把第三方规则的 id 净化成内置源接受的格式：`^[a-z0-9_]{2,32}$`。
  /// 规则生态里常见 `legado:域名`、`tvbox:中文名`、`my-comic` 这类 id，
  /// 直接透传会被 FreeSourceSpec.validate 整条拒绝。
  static String _safeId(String raw) {
    var s = raw.toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (s.length < 2) s = 'r_${s.isEmpty ? 'x' : s}';
    if (s.length > 32) s = s.substring(0, 32);
    return s;
  }

  /// 根据规则表达式猜取法（给内置执行器用）。
  /// 规则引擎本身支持自动判断，这里是为了让内置执行器少走一次探测。
  static String _guessFetch(String expr) {
    final e = expr.trim();
    if (e.startsWith('json:') || e.startsWith('data.') || e.startsWith(r'$')) {
      return 'json';
    }
    if (e.startsWith('//') || e.startsWith('xpath:')) return 'html';
    if (e.startsWith('re:')) return 'html';
    // 默认 html —— 第三方规则绝大多数是选择器
    return 'html';
  }
}

class BridgeResult {
  const BridgeResult(this.parsed, this.extraErrors);

  final BundleParse parsed;
  final List<String>? extraErrors;

  bool get ok => parsed.bundle != null;

  /// 给 UI 的一句话反馈。
  String describe(String nativeFail) {
    if (!ok) return nativeFail;
    final n = parsed.bundle!.count;
    final extra = extraErrors == null || extraErrors!.isEmpty
        ? ''
        : '（${extraErrors!.length} 条未能识别）';
    return '已识别 $n 条规则$extra';
  }
}
