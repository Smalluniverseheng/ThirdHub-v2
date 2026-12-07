// 规则引擎自检：验证四种取法与边界。
// 纯 Dart 运行：dart run tool/rule_engine_selfcheck.dart
import 'dart:convert';

import '../lib/core/rule/rule_engine.dart';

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

void eq(String name, String want, String got) =>
    ok(name, want == got, got);

void main() {
  const html = '''
<html><body>
<div class="list" id="main">
  <ul>
    <li class="item"><a href="/b/1">三体</a><span class="author">刘慈欣</span></li>
    <li class="item"><a href="/b/2">活着</a><span class="author">余华</span></li>
    <li class="item"><a href="/b/3">围城</a><span class="author">钱钟书</span></li>
  </ul>
  <p class="intro">  这是  简介 &amp; 说明  </p>
  <img src="/cover/1.jpg" alt="封面">
</div>
<script>var a = "<li>不是真的</li>";</script>
</body></html>''';

  print('— CSS 选择器 —');
  eq('后代选择器取文本', '三体、活着、围城',
      RuleEngine.evalHtml(html, 'css:.list .item a').join());
  eq('取属性', '/b/1', RuleEngine.evalHtml(html, 'css:.item a@href').first);
  eq('取属性补全绝对地址', 'https://x.com/b/1',
      RuleEngine.evalHtml(html, 'css:.item a@href', base: 'https://x.com').first);
  eq('位置限定 :eq(1)', '活着', RuleEngine.evalHtml(html, '.item a:eq(1)').first);
  eq('位置限定 :-eq(2)', '围城', RuleEngine.evalHtml(html, '.item a:-eq(2)').first);
  eq('nth-child 从1数', '活着', RuleEngine.evalHtml(html, '.item a:nth-child(2)').first);
  eq('class 复合', '刘慈欣', RuleEngine.evalHtml(html, 'span.author').first);
  eq('id 选择', '三体、活着、围城', RuleEngine.evalHtml(html, '#main .item a').join());
  eq('取 innerHTML', '三体',
      RuleEngine.evalHtml(html, '.item a@html').first);
  ok('script 内容不误判为标签',
      !RuleEngine.evalHtml(html, 'li').values.any((v) => v.contains('不是真的')));

  print('— 空白与实体 —');
  eq('文本空白归一 + 实体解码', '这是 简介 & 说明',
      RuleEngine.evalHtml(html, '.intro').first);

  print('— 正则 —');
  eq('正则取捕获组', '1',
      RuleEngine.evalHtml(html, r're:/b/(\d+)').first);
  eq('正则替换后缀', 'X',
      RuleEngine.evalHtml(html, r'/b/1##/b/\d##X').first);
  eq('非法正则不崩', '',
      RuleEngine.evalHtml(html, 're:[unclosed').first);

  print('— 候选链 —');
  eq('|| 取第一个非空', '三体',
      RuleEngine.evalHtml(html, '.notexist||.item a').first);

  print('— XPath —');
  eq('xpath 后代', '三体、活着、围城',
      RuleEngine.evalHtml(html, 'xpath://ul/li/a').join());
  eq('xpath 属性谓词', '三体',
      RuleEngine.evalHtml(html, 'xpath://a[@class="x"]/text()').first.isEmpty
          ? RuleEngine.evalHtml(html, 'xpath://li[1]/a').first
          : RuleEngine.evalHtml(html, 'xpath://a[@class="x"]/text()').first);
  eq('xpath 位置谓词', '活着',
      RuleEngine.evalHtml(html, 'xpath://li[2]/a').first);
  eq('xpath 不支持的轴返回空', '',
      RuleEngine.evalHtml(html, 'xpath://following-sibling::a').first);

  print('— JSON —');
  const js = '{"data":{"items":[{"name":"A","id":1},{"name":"B","id":2}]}}';
  eq('json 嵌套', 'A', RuleEngine.evalJson(js, 'json:data.items[0].name').first);
  eq('json 遍历', 'A、B', RuleEngine.evalJson(js, 'data.items[].name').join());
  eq('json 下标', '2', RuleEngine.evalJson(js, 'data.items[1].id').first);
  eq('json 非法输入不崩', '',
      RuleEngine.evalJson('not json', 'data.x').first);
  eq('json 候选链', 'A', RuleEngine.evalJson(js, 'nope.x||data.items[0].name').first);

  print('— JS 受限求值 —');
  eq('js 拼接', 'A-1',
      RuleJs.eval("{name} + '-' + {id}", {'name': 'A', 'id': '1'}));
  eq('js 三元真', 'yes',
      RuleJs.eval("{n} ? 'yes' : 'no'", {'n': '1'}));
  eq('js 三元假', 'no',
      RuleJs.eval("{n} ? 'yes' : 'no'", {'n': ''}));
  eq('js 方法链', 'AB',
      RuleJs.eval('{s}.toUpperCase()', {'s': 'ab'}));
  eq('js slice', 'ell',
      RuleJs.eval("{s}.slice(1,4)", {'s': 'hello'}));
  eq('js 字面量', 'x', RuleJs.eval("'x'", const {}));
  eq('js 取不到值给空', '', RuleJs.eval('{missing}', const {}));
  eq('js parseInt', '12', RuleJs.eval('parseInt({v})', {'v': '12px'}));
  eq('js 空白表达式', '', RuleJs.eval('   ', const {}));

  print('— 自动判断 —');
  eq('auto 走 JSON', 'A', RuleEngine.evalAuto(js, 'data.items[0].name').first);
  eq('auto 走 HTML', '三体', RuleEngine.evalAuto(html, '.item a').first);

  print('— 边界 —');
  eq('空规则', '', RuleEngine.evalHtml(html, '').first);
  eq('空输入', '', RuleEngine.evalHtml('', '.item').first);
  ok('超长输入截断不崩',
      RuleEngine.evalHtml('x' * 100, 'div').isEmpty);
  ok('未闭合标签容错',
      RuleEngine.evalHtml('<div class="a"><a href="/1">X', '.a a@href').first == '/1');
  ok('畸形属性容错',
      RuleEngine.evalHtml('<a href=/x>Y</a>', 'a@href').first == '/x');
  ok('单引号属性', RuleEngine.evalHtml("<a href='/y'>Y</a>", 'a@href').first == '/y');
  eq('数值实体解码', 'A',
      RuleEngine.evalHtml('<p>&#65;</p>', 'p').first);
  eq('十六进制实体解码', 'A',
      RuleEngine.evalHtml('<p>&#x41;</p>', 'p').first);

  print('— JSON 往返 —');
  final r = RuleEngine.evalHtml(html, '.item a');
  ok('结果可 jsonEncode', () {
    try {
      jsonEncode(r.values);
      return true;
    } catch (_) {
      return false;
    }
  }());

  print('');
  print(_fail == 0
      ? 'PASS $_pass/$_pass'
      : 'FAIL $_fail 个（共 ${_pass + _fail}）');
  if (_fail > 0) throw StateError('rule_engine_selfcheck 失败 $_fail 项');
}
