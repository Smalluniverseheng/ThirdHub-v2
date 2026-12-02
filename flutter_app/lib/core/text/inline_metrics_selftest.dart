// file: lib/core/text/inline_metrics_selftest.dart
//
// 纯逻辑自检：不依赖 test 框架，可直接在断言开启的环境（或 flutter test 之外
// 的任意 Dart 入口）里调用。返回空列表表示全通过，否则返回失败描述。

import 'inline_metrics.dart';

/// 运行行内度量自检。
List<String> runInlineMetricsSelfCheck() {
  final failures = <String>[];
  void check(bool ok, String message) {
    if (!ok) failures.add(message);
  }

  // 1) text + image 同行：图片底边贴基线，行 ascent 取图片高度。
  const solver = InlineBaselineSolver();
  final mixed = solver.solveLine(const [
    InlineItem(
        key: 't', kind: InlineKind.text, width: 40, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'i', kind: InlineKind.image, width: 26, height: 26),
  ], 500);
  check(mixed.ascent == 26, 'mixed.ascent 应为 26，实际 ${mixed.ascent}');
  check(mixed.descent == 4, 'mixed.descent 应为 4，实际 ${mixed.descent}');
  check(mixed.height == 30, 'mixed.height 应为 30，实际 ${mixed.height}');

  // 2) 防回退：垂直居中（height/2）算法必须得到不同结果。
  final centered = solver.solveLine(const [
    InlineItem(
        key: 't', kind: InlineKind.text, width: 40, height: 14, ascent: 12, descent: 4),
    InlineItem(
        key: 'i', kind: InlineKind.widget, width: 26, height: 26, baselineOffset: 13),
  ], 500);
  check(centered.ascent != mixed.ascent || centered.descent != mixed.descent,
      '垂直居中算法不应与底对齐结果相同');

  // 3) 空行不塌陷：height == ceil(strut.ascent) + ceil(strut.descent)。
  final empty = solver.solveLine(const [], 500);
  check(empty.placed.isEmpty, '空行 placed 应为空');
  check(empty.height == 16, '空行 height 应为 16，实际 ${empty.height}');
  check(empty.ascent == 12 && empty.descent == 4, '空行 ascent/descent 应取 strut');

  // 4) forceStrutHeight：行高恒等于 strut，超高元素 clipped。
  const forced =
      InlineBaselineSolver(strut: StrutStyle(forceStrutHeight: true));
  final clamped = forced.solveLine(const [
    InlineItem(key: 'i', kind: InlineKind.image, width: 30, height: 30),
  ], 500);
  check(clamped.ascent == 12 && clamped.descent == 4,
      'forceStrutHeight 下行高应等于 strut');
  check(clamped.clipped, '超高元素应置 clipped = true');

  // 5) 整像素：小数 ascent/descent 必须先分别 ceil 再相加。
  const fracSolver = InlineBaselineSolver(
      strut: StrutStyle(ascent: 11.3, descent: 3.7));
  final frac = fracSolver.solveLine(const [], 500);
  check(frac.ascent == 12 && frac.descent == 4 && frac.height == 16,
      '小数 strut 应先 ceil 再相加：实际 ${frac.ascent}/${frac.descent}/${frac.height}');
  check(frac.ascent + frac.descent == frac.height,
      'ascent + descent 必须等于 height');

  // 6) 字距只在元素之间加：3 项、letterSpacing 5 → 行宽 = Σwidth + 10。
  const spaced = InlineBaselineSolver(letterSpacing: 5);
  final sp = spaced.solveLine(const [
    InlineItem(key: 'a', kind: InlineKind.text, width: 10, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'b', kind: InlineKind.text, width: 10, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'c', kind: InlineKind.text, width: 10, height: 14, ascent: 12, descent: 4),
  ], 500);
  check(sp.width == 40, '行宽应为 Σwidth + 2*letterSpacing = 40，实际 ${sp.width}');

  // 7) 折行不丢不重排：key 序列与输入一致。
  const wrapSolver = InlineBaselineSolver();
  final wrapped = wrapSolver.solve(const [
    InlineItem(key: 'a', kind: InlineKind.text, width: 60, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'b', kind: InlineKind.text, width: 60, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'c', kind: InlineKind.text, width: 60, height: 14, ascent: 12, descent: 4),
  ], 100);
  final keys = wrapped.lines.expand((l) => l.placed).map((p) => p.key).join(',');
  check(keys == 'a,b,c', '折行后 key 序列应为 a,b,c，实际 $keys');
  check(wrapped.lines.length == 3, '每行放不下两个 60 宽元素，应为 3 行');

  // 8) 首元素超宽强制放一项，不死循环。
  final overflowed = wrapSolver.solve(const [
    InlineItem(key: 'x', kind: InlineKind.text, width: 200, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'y', kind: InlineKind.text, width: 200, height: 14, ascent: 12, descent: 4),
    InlineItem(key: 'z', kind: InlineKind.text, width: 200, height: 14, ascent: 12, descent: 4),
  ], 100);
  check(overflowed.lines.length == 3, '3 个超宽元素应各成一行');
  check(overflowed.lines.every((l) => l.overflow), '超宽行应全部 overflow');

  // 9) heightMultiplier：差额全部加到 descent，ascent 不变。
  const multSolver = InlineBaselineSolver(
      strut: StrutStyle(fontSize: 14, ascent: 12, descent: 4, heightMultiplier: 2.0));
  final mult = multSolver.solveLine(const [
    InlineItem(key: 't', kind: InlineKind.text, width: 20, height: 14, ascent: 12, descent: 4),
  ], 500);
  check(mult.strutApplied, 'minHeight 28 > 16 应置 strutApplied');
  check(mult.ascent == 12 && mult.descent == 16 && mult.height == 28,
      '差额应全加 descent：实际 ${mult.ascent}/${mult.descent}/${mult.height}');

  // 10) 坏元素净化：非有限尺寸不抛异常、按 0 参与并计 badItems。
  final bad = solver.solveLine(const [
    InlineItem(key: 'bad', kind: InlineKind.text, width: double.nan, height: -1),
  ], 500);
  check(bad.badItems == 1 && bad.placed.length == 1 && bad.width == 0,
      '坏元素应按 0 参与并计 badItems');

  return failures;
}
