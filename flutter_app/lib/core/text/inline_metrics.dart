// file: lib/core/text/inline_metrics.dart
//
// 行内混排基线与行高求解（纯逻辑，不依赖 Flutter / dart:io）。
//
// 核心公式：
//   lineAscent  = max(strut.ascent, 各元素 ascent)
//   lineDescent = max(strut.descent, 各元素 descent)
//   height      = ceil(lineAscent) + ceil(lineDescent)  // 必须先分别 ceil 再相加
//   baseline    = ceil(lineAscent)
//
// 内联图片底边贴基线（ascent 贡献 = height, descent 贡献 = 0），不是垂直居中。

import 'dart:math' as math;

/// 行内元素类型。
enum InlineKind {
  /// 有 ascent/descent 的文本。
  text,

  /// 同 text，但没给 ascent 时按 height*0.78 估。
  emoji,

  /// 底边贴基线的内联图片。
  image,

  /// 同 image，但可用 baselineOffset 自定义底边与基线的偏移。
  widget,
}

/// 待排布的行内元素。
class InlineItem {
  const InlineItem({
    required this.key,
    required this.kind,
    required this.width,
    required this.height,
    this.ascent,
    this.descent,
    this.baselineOffset,
  });

  final String key;
  final InlineKind kind;
  final double width;
  final double height;

  /// 仅 text/emoji/widget 有意义。
  final double? ascent;
  final double? descent;

  /// 仅 widget：底边距基线的偏移（正 = 底边在基线下方）。
  final double? baselineOffset;
}

/// 行距（strut）样式：保证行里一个元素都没有时也有最小占位。
class StrutStyle {
  const StrutStyle({
    this.fontSize = 14.0,
    this.ascent = 12.0,
    this.descent = 4.0,
    this.heightMultiplier = 0.0,
    this.forceStrutHeight = false,
  });

  final double fontSize;
  final double ascent;
  final double descent;

  /// 0 = 不生效；>0 时最小行高 = fontSize * 它。
  final double heightMultiplier;

  /// true → 行高恒等于 strut，超高内容被裁。
  final bool forceStrutHeight;
}

/// 已落位的行内元素。
class PlacedItem {
  const PlacedItem({
    required this.key,
    required this.dx,
    required this.dy,
    required this.width,
    required this.height,
    required this.ascent,
    required this.descent,
    required this.estimated,
  });

  final String key;

  /// 行内水平位置（左边缘）。
  final double dx;

  /// 行顶到该元素顶边的距离 = baseline - item.ascent（可为负，交给裁剪/外扩处理）。
  final double dy;
  final double width;
  final double height;

  /// 该元素对行的 ascent 贡献。
  final double ascent;

  /// 该元素对行的 descent 贡献。
  final double descent;

  /// ascent/descent 是估算出来的。
  final bool estimated;
}

/// 单行的求解结果。
class LineBox {
  const LineBox({
    required this.ascent,
    required this.descent,
    required this.height,
    required this.baseline,
    required this.placed,
    required this.overflow,
    required this.clipped,
    required this.strutApplied,
    required this.badItems,
    required this.estimatedItems,
  });

  /// 已 ceil。
  final double ascent;

  /// 已 ceil。
  final double descent;

  /// = ascent + descent（整数）。
  final double height;

  /// = ascent。
  final double baseline;
  final List<PlacedItem> placed;

  /// 本行有元素超出 maxWidth。
  final bool overflow;

  /// forceStrutHeight 裁掉了内容。
  final bool clipped;
  final bool strutApplied;
  final int badItems;
  final int estimatedItems;

  int get itemCount => placed.length;

  /// 最后一个元素的右边缘（空行为 0）。
  double get width => placed.isEmpty ? 0.0 : placed.last.dx + placed.last.width;
}

/// 整段（多行）排布结果。
class InlineLayoutResult {
  const InlineLayoutResult({
    required this.lines,
    required this.totalHeight,
    required this.overflow,
    required this.degraded,
  });

  final List<LineBox> lines;
  final double totalHeight;
  final bool overflow;

  /// badItems + estimatedItems 的汇总。
  final int degraded;
}

/// 内部：净化 + 解析后的元素度量。
class _ResolvedItem {
  _ResolvedItem({
    required this.item,
    required this.width,
    required this.height,
    required this.ascent,
    required this.descent,
    required this.estimated,
    required this.bad,
  });

  final InlineItem item;
  final double width;
  final double height;
  final double ascent;
  final double descent;
  final bool estimated;
  final bool bad;
}

/// 行内混排求解器。
class InlineBaselineSolver {
  const InlineBaselineSolver({
    this.strut = const StrutStyle(),
    this.letterSpacing = 0.0,
  });

  final StrutStyle strut;
  final double letterSpacing;

  static bool _usable(double v) => v.isFinite && v >= 0;

  /// 净化尺寸与解析 ascent/descent。
  /// 规则 1/3/4/5/6 全部在这里完成，不抛异常。
  _ResolvedItem _resolve(InlineItem item) {
    var bad = false;
    var estimated = false;

    // 规则 1：尺寸净化。
    var width = item.width;
    var height = item.height;
    if (!_usable(width) || !_usable(height)) {
      width = 0.0;
      height = 0.0;
      bad = true;
    }

    double ascent;
    double descent;

    if (bad) {
      // 坏元素按 0x0 参与，不再走类型分支。
      ascent = 0.0;
      descent = 0.0;
    } else {
      switch (item.kind) {
        case InlineKind.text:
        case InlineKind.emoji:
          // emoji 估算比例 0.78/0.22，text 为 0.8/0.2（规则 3/4）。
          final up = item.kind == InlineKind.emoji ? 0.78 : 0.8;
          var a = item.ascent;
          var d = item.descent;
          if (a == null || !a.isFinite || d == null || !d.isFinite) {
            a = height * up;
            d = height * (1.0 - up);
            estimated = true;
          }
          // 负的 ascent/descent 按 0 处理并计 badItems（规则 3）。
          if (a < 0 || d < 0) {
            a = a < 0 ? 0.0 : a;
            d = d < 0 ? 0.0 : d;
            bad = true;
          }
          ascent = a;
          descent = d;
        case InlineKind.image:
          // 规则 5：底边贴基线，不是 height/2 垂直居中。
          ascent = height;
          descent = 0.0;
        case InlineKind.widget:
          // 规则 6：baselineOffset 夹到 [0, height]，b < 0 记 badItems。
          final b = item.baselineOffset;
          if (b == null || !b.isFinite) {
            ascent = height;
            descent = 0.0;
          } else {
            var cb = b;
            if (cb < 0) {
              cb = 0.0;
              bad = true;
            } else if (cb > height) {
              cb = height;
            }
            ascent = height - cb;
            descent = cb;
          }
      }
    }

    return _ResolvedItem(
      item: item,
      width: width,
      height: height,
      ascent: ascent,
      descent: descent,
      estimated: estimated,
      bad: bad,
    );
  }

  /// 只求一行（不折行；调用方自己切好）。
  LineBox solveLine(List<InlineItem> items, double maxWidth) {
    var badItems = 0;
    var estimatedItems = 0;

    // 规则 7：ascent/descent 分别聚合，不是 max(height)。
    var lineAscent = strut.ascent;
    var lineDescent = strut.descent;
    final resolved = <_ResolvedItem>[];
    for (final item in items) {
      final r = _resolve(item);
      resolved.add(r);
      if (r.bad) badItems += 1;
      if (r.estimated) estimatedItems += 1;
      lineAscent = math.max(lineAscent, r.ascent);
      lineDescent = math.max(lineDescent, r.descent);
    }

    // 规则 9：强约束行高恒等于 strut，超高内容记 clipped。
    var clipped = false;
    if (strut.forceStrutHeight) {
      for (final r in resolved) {
        if (r.ascent > strut.ascent) {
          clipped = true;
          break;
        }
      }
      lineAscent = strut.ascent;
      lineDescent = strut.descent;
    }

    // 规则 8：高度倍数，差额全部加到 descent，基线不许漂移。
    var strutApplied = false;
    if (strut.heightMultiplier > 0 && strut.heightMultiplier.isFinite) {
      final minHeight = strut.fontSize * strut.heightMultiplier;
      final ceiled = _ceil(lineAscent) + _ceil(lineDescent);
      if (ceiled < minHeight) {
        lineDescent += minHeight - ceiled;
        strutApplied = true;
      }
    }

    // 规则 10：先分别 ceil 再相加，baseline 才不会落在半像素。
    final ascent = _ceil(lineAscent);
    final descent = _ceil(lineDescent);
    final height = ascent + descent;
    final baseline = ascent;

    // 规则 11/12：水平累加、字距只在元素之间加；dy = baseline - item.ascent。
    final placed = <PlacedItem>[];
    var dx = 0.0;
    for (var i = 0; i < resolved.length; i++) {
      final r = resolved[i];
      if (i > 0) dx += letterSpacing;
      placed.add(PlacedItem(
        key: r.item.key,
        dx: dx,
        dy: baseline - r.ascent,
        width: r.width,
        height: r.height,
        ascent: r.ascent,
        descent: r.descent,
        estimated: r.estimated,
      ));
      dx += r.width;
    }

    // 规则 13/15：溢出判定；maxWidth 非法时有内容即溢出。
    final lineWidth = placed.isEmpty ? 0.0 : dx;
    final widthLimitOk = maxWidth.isFinite && maxWidth > 0;
    final overflow =
        placed.isNotEmpty && (!widthLimitOk || lineWidth > maxWidth);

    return LineBox(
      ascent: ascent,
      descent: descent,
      height: height,
      baseline: baseline,
      placed: placed,
      overflow: overflow,
      clipped: clipped,
      strutApplied: strutApplied,
      badItems: badItems,
      estimatedItems: estimatedItems,
    );
  }

  /// 贪心折行，直到放完。
  InlineLayoutResult solve(List<InlineItem> items, double maxWidth) {
    // 规则 15：maxWidth 非法 → 只能一行一项，全部溢出。
    final onePerLine = !maxWidth.isFinite || maxWidth <= 0;

    final lines = <LineBox>[];
    var index = 0;
    while (index < items.length) {
      final lineItems = <InlineItem>[];
      var lineWidth = 0.0;
      if (onePerLine) {
        lineItems.add(items[index]);
        index += 1;
      } else {
        while (index < items.length) {
          final item = items[index];
          // 尺寸在这里只用于折行判断；净化在 solveLine 内会再做一次。
          final w =
              (item.width.isFinite && item.width >= 0) ? item.width : 0.0;
          final spacing = lineItems.isEmpty ? 0.0 : letterSpacing;
          if (lineItems.isNotEmpty && lineWidth + spacing + w > maxWidth) {
            break; // 规则 14：断在它之前，该元素进下一行。
          }
          lineItems.add(item);
          lineWidth += spacing + w;
          index += 1;
          // 规则 13：首元素本身就超宽也要强制放这一个，否则死循环。
          if (lineItems.length == 1 && lineWidth > maxWidth) break;
        }
      }
      lines.add(solveLine(lineItems, maxWidth));
    }
    // 空输入也保留一个 strut 行（规则 2 的语义贯穿整段）。
    if (items.isEmpty) {
      lines.add(solveLine(const [], maxWidth));
    }

    // 规则 16：汇总。
    var totalHeight = 0.0;
    var overflow = false;
    var degraded = 0;
    for (final line in lines) {
      totalHeight += line.height;
      overflow = overflow || line.overflow;
      degraded += line.badItems + line.estimatedItems;
    }
    return InlineLayoutResult(
      lines: lines,
      totalHeight: totalHeight,
      overflow: overflow,
      degraded: degraded,
    );
  }

  static double _ceil(double v) => v.ceilToDouble();
}
