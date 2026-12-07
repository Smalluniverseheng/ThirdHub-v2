// 规则导入器自检：三种格式 + 边界。
// 纯 Dart 运行：dart run tool/rule_importer_selfcheck.dart
import 'dart:convert';

import '../lib/core/rule/rule_importer.dart';

int _pass = 0;
int _fail = 0;

void ok(String name, bool cond, [String got = '']) {
  if (cond) {
    _pass++;
  } else {
    _fail++;
    print('  FAIL $name${got.isEmpty ? '' : '  got=[$got]'}');
  }
}

void eq(String name, String want, String got) => ok(name, want == got, got);

Future<void> main() async {
  print('— 开源阅读（Legado）—');
  const legado = '''
{
  "bookSourceUrl": "https://example.com",
  "bookSourceName": "示例书源",
  "bookSourceType": "0",
  "bookSourceComment": "测试用",
  "header": "{\\"User-Agent\\":\\"Mozilla/5.0\\"}",
  "searchUrl": "https://example.com/search?q={{key}}&page={{page}}",
  "ruleSearch": {
    "list": ".result-list li",
    "name": ".title@text",
    "author": ".author@text",
    "coverUrl": "img@src",
    "bookUrl": "a@href",
    "intro": ".intro@text"
  },
  "ruleBookInfo": { "name": "h1@text", "author": ".author@text", "coverUrl": ".cover@src" },
  "ruleToc": { "chapterList": ".chapter-list li", "chapterName": "a@text", "chapterUrl": "a@href" },
  "ruleContent": { "content": "#content@html" }
}''';
  final r1 = RuleImporter.import(legado);
  ok('legado 识别成功', r1.ok, r1.summary);
  if (r1.ok) {
    final r = r1.rules.first;
    eq('名称', '示例书源', r.name);
    eq('归类为小说', 'novel', r.kind.name);
    eq('列表规则', '.result-list li', r.searchList);
    eq('标题字段', '.title@text', r.fields['title'] ?? '');
    eq('封面字段', 'img@src', r.fields['cover'] ?? '');
    eq('章节列表', '.chapter-list li', r.chapterList);
    eq('正文规则', '#content@html', r.contentRule);
    eq('UA 头解析', 'Mozilla/5.0', r.headers['User-Agent'] ?? '');
    ok('保留出处', r.originNote.contains('开源阅读'));
    ok('id 带前缀', r.id.startsWith('legado:'));
  }

  print('— Legado 漫画源（type=2）—');
  const manga = '''
{"bookSourceUrl":"https://m.example.com","bookSourceName":"漫源","bookSourceType":"2",
 "ruleSearch":{"list":".comic-list .item","name":".name@text","coverUrl":"img@data-src"}}''';
  final r2 = RuleImporter.import(manga);
  ok('漫画源识别', r2.ok, r2.summary);
  if (r2.ok) eq('归类为漫画', 'comic', r2.rules.first.kind.name);

  print('— Legado 音频源（type=1）—');
  const audio = '''
{"bookSourceUrl":"https://a.example.com","bookSourceName":"音源","bookSourceType":"1",
 "ruleSearch":{"list":".song","name":".name@text"}}''';
  final r3 = RuleImporter.import(audio);
  ok('音频源识别', r3.ok, r3.summary);
  if (r3.ok) eq('归类为音乐', 'music', r3.rules.first.kind.name);

  print('— TV Box 整包 —');
  const tvbox = '''
{"sites":[
  {"key":"csp_x","name":"示例影视","type":0,"api":"https://v.example.com/api.php/provide/vod","des":"测试"},
  {"key":"csp_y","name":"解析类","type":1,"api":"https://y.example.com/"},
  {"key":"csp_z","name":"APP类","type":3,"api":"https://z.example.com/"},
  {"key":"bad","name":"缺api","type":0}
]}''';
  final r4 = RuleImporter.import(tvbox);
  ok('整包导入', r4.rules.length == 1, '导入 ${r4.rules.length} 条');
  ok('拒绝解析类/APP类', r4.errors.length == 3, '错误 ${r4.errors.length} 条');
  if (r4.rules.isNotEmpty) {
    final r = r4.rules.first;
    eq('归类为影视', 'video', r.kind.name);
    ok('搜索 URL 带关键词占位', r.searchUrl.contains('{{key}}'));
    ok('搜索 URL 带页码占位', r.searchUrl.contains('{{page}}'));
    eq('标题字段', 'json:vod_name', r.fields['title'] ?? '');
  }

  print('— 本机原生格式 —');
  const native = '''
{"id":"my-src","name":"我的规则","kind":"comic","base":"https://c.example.com",
 "search":{"url":"https://c.example.com/s?k={{key}}","list":".list .item",
          "fields":{"title":".t@text","cover":"img@src","id":"a@href"}}}''';
  final r5 = RuleImporter.import(native);
  ok('原生格式识别', r5.ok, r5.summary);
  if (r5.ok) {
    final r = r5.rules.first;
    eq('id 原样保留', 'my-src', r.id);
    eq('字段数', '3', '${r.fields.length}');
  }

  print('— 数组混装 —');
  final mixed = jsonEncode([
    jsonDecode(legado),
    jsonDecode(native),
    {'garbage': true},
  ]);
  final r6 = RuleImporter.import(mixed);
  ok('混装导 2 条', r6.rules.length == 2, '导入 ${r6.rules.length} 条');
  ok('坏条目记错误', r6.errors.length == 1, '错误 ${r6.errors.length} 条');

  print('— 边界与失败 —');
  ok('空内容', !RuleImporter.import('').ok);
  ok('非法 JSON', !RuleImporter.import('{not json').ok);
  ok('顶层是字符串', !RuleImporter.import('"hello"').ok);
  ok('未知格式明确失败', !RuleImporter.import('{"foo":"bar"}').ok);
  final emptyLegado = RuleImporter.import(
      '{"bookSourceUrl":"https://x.com","ruleSearch":{"list":"","name":""}}');
  ok('无有效规则字段时不硬凑', !emptyLegado.ok, emptyLegado.summary);
  ok('缺 bookSourceUrl', !RuleImporter.import('{"ruleSearch":{"list":".a"}}').ok);

  print('— 序列化往返 —');
  if (r1.ok) {
    final j = jsonEncode(r1.rules.first.toJson());
    final back = RuleImporter.import(j);
    ok('导出后可再导入', back.ok, back.summary);
    if (back.ok) {
      eq('往返后列表规则不变', '.result-list li', back.rules.first.searchList);
      eq('往返后 kind 不变', 'novel', back.rules.first.kind.name);
    }
  }

  print('— 搜索执行（注入 fetch，不真联网）—');
  if (r1.ok) {
    final rule = r1.rules.first;
    const fakeBody = '''
<ul class="result-list">
  <li><a href="/b/1"><span class="title">三体</span></a><span class="author">刘慈欣</span><img src="/c/1.jpg"></li>
  <li><a href="/b/2"><span class="title">活着</span></a><span class="author">余华</span><img src="/c/2.jpg"></li>
</ul>''';
    String seenUrl = '';
    final rows = await rule.runSearch('三体', fetch: (url, headers) async {
      seenUrl = url;
      return fakeBody;
    });
    eq('搜索 URL 关键词已替换', 'https://example.com/search?q=三体&page=1', seenUrl);
    ok('解析出 2 条', rows.length == 2, '得到 ${rows.length} 条');
    if (rows.isNotEmpty) {
      eq('第一条标题', '三体', rows[0]['title'] ?? '');
      eq('第一条作者', '刘慈欣', rows[0]['author'] ?? '');
    }
  }

  print('');
  print(_fail == 0 ? 'PASS $_pass/$_pass' : 'FAIL $_fail 个（共 ${_pass + _fail}）');
  if (_fail > 0) throw StateError('rule_importer_selfcheck 失败 $_fail 项');
}
