// 规则桥接自检：内置格式零回归 + 第三方格式能转成内置包。
// 纯 Dart 运行：dart run tool/rule_bridge_selfcheck.dart
import 'dart:convert';

import '../lib/core/rule/rule_import_bridge.dart';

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

void main() {
  print('— 内置格式零回归 —');
  const native = '''
{"schema":1,"name":"我的包","sources":[
 {"id":"s1","name":"内置源","kind":"book","base":"https://a.com",
  "license":"publicDomain","search":{"path":"https://a.com/?q={{key}}","list":".a","fields":{"title":".t"}}}
]}''';
  final r1 = RuleImportBridge.parse(native);
  ok('内置包仍能解析', r1.ok, r1.parsed.error ?? '');
  ok('内置包数量 1', r1.parsed.bundle?.count == 1,
      '${r1.parsed.bundle?.count}');
  ok('内置包名保留', r1.parsed.bundle?.sources.first.name == '内置源',
      r1.parsed.bundle?.sources.first.name ?? '');

  print('— 开源阅读规则转换 —');
  const legado = '''
{"bookSourceUrl":"https://example.com","bookSourceName":"示例","bookSourceType":"0",
 "ruleSearch":{"list":".list li","name":".name@text","author":".author@text"}}''';
  final r2 = RuleImportBridge.parse(legado);
  ok('Legado 能转成内置包', r2.ok, r2.parsed.error ?? '');
  if (r2.ok) {
    final s = r2.parsed.bundle!.sources.first;
    ok('id 已净化为合法格式', RegExp(r'^[a-z0-9_]{2,32}$').hasMatch(s.id), s.id);
    ok('授权按最严处理', s.license.name == 'thirdPartyRule', s.license.name);
    ok('来源是用户导入', s.origin.name == 'user', s.origin.name);
    ok('保留出处', s.originNote.contains('开源阅读'), s.originNote);
  }

  print('— TV Box 站点转换 —');
  const tv = '''
{"sites":[{"key":"k1","name":"影视站","type":0,"api":"https://v.com/api.php/provide/vod"}]}''';
  final r3 = RuleImportBridge.parse(tv);
  ok('TV Box 能转', r3.ok, r3.parsed.error ?? '');
  if (r3.ok) {
    final s = r3.parsed.bundle!.sources.first;
    ok('归类为影视', s.kind.name == 'video', s.kind.name);
  }

  print('— 漫画规则转换 —');
  const comic = '''
{"id":"my-comic","name":"漫画站","kind":"comic","base":"https://c.com",
 "search":{"url":"https://c.com/s?k={{key}}","list":".list .item",
          "fields":{"title":".t@text","cover":"img@src"}}}''';
  final r4 = RuleImportBridge.parse(comic);
  ok('漫画规则能转', r4.ok, r4.parsed.error ?? '');
  if (r4.ok) {
    ok('归类为漫画', r4.parsed.bundle!.sources.first.kind.name == 'comic');
  }

  print('— 转换结果可再序列化往返 —');
  if (r2.ok) {
    final b = r2.parsed.bundle!;
    final re = RuleImportBridge.parse(jsonEncode(b.toJson()));
    ok('往返后仍可解析', re.ok, re.parsed.error ?? '');
    if (re.ok) {
      ok('往返后 id 不变',
          re.parsed.bundle!.sources.first.id == b.sources.first.id);
    }
  }

  print('— 失败路径 —');
  final bad = RuleImportBridge.parse('not json at all');
  ok('非法内容不崩', !bad.ok);
  final unknown = RuleImportBridge.parse('{"foo":"bar"}');
  ok('未知格式明确失败', !unknown.ok);
  ok('失败时给原始错误', (unknown.parsed.error ?? '').isNotEmpty);

  print('— 描述文案 —');
  if (r2.ok) {
    final d = r2.describe('内置失败');
    ok('描述含识别条数', d.contains('已识别'), d);
  }

  print('');
  print(_fail == 0 ? 'PASS $_pass/$_pass' : 'FAIL $_fail 个（共 ${_pass + _fail}）');
  if (_fail > 0) throw StateError('rule_bridge_selfcheck 失败 $_fail 项');
}
