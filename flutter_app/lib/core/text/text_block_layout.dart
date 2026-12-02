/// 一个可参与锚定的文本块：字符区间 + 在当前字号下的高度。
class TextBlock {
  const TextBlock({
    required this.charStart, // 含
    required this.charEnd, // 不含；必须 > charStart
    required this.height, // px，>0
  });

  final int charStart;
  final int charEnd;
  final double height;

  @override
  String toString() => 'TextBlock([$charStart,$charEnd) h=$height)';
}

/// 一整套块的当前布局（含累计 top）。
class BlockLayout {
  BlockLayout._(this.blocks, this.tops, this.contentHeight);

  /// 从块列表构建；要求块按 charStart 升序且首尾相接。
  /// 脏块（charStart >= charEnd）直接丢弃，否则字符区间会断链、映射出洞。
  factory BlockLayout.fromBlocks(List<TextBlock> blocks) {
    final kept = <TextBlock>[];
    final tops = <double>[];
    var acc = 0.0;
    for (final b in blocks) {
      if (b.charStart >= b.charEnd) {
        continue;
      }
      final h = _heightOrZero(b.height);
      kept.add(TextBlock(charStart: b.charStart, charEnd: b.charEnd, height: h));
      tops.add(acc);
      acc += h;
    }
    return BlockLayout._(
      List<TextBlock>.unmodifiable(kept),
      List<double>.unmodifiable(tops),
      acc.isFinite ? acc : 0.0,
    );
  }

  /// 不可变，保持入参顺序（脏块已剔除）。
  final List<TextBlock> blocks;

  /// 不可变，与 blocks 等长，tops[0] 恒 0。
  final List<double> tops;

  /// 所有块高度之和（不含额外 gap）。
  final double contentHeight;

  int get blockCount => blocks.length;

  /// 非有限或 <=0 一律归零：零高块保留（不能丢），但不占高。
  static double _heightOrZero(double h) {
    if (!h.isFinite) {
      return 0.0;
    }
    if (h <= 0.0) {
      return 0.0;
    }
    return h;
  }

  /// 像素 offset 落在第几个块：tops[i] <= offset < tops[i+1]，越界夹到首/末块。
  /// 零高块连成一片时向后跳到第一个有高度的块，避免锚点落在看不见的地方。
  int blockIndexAt(double offset) {
    final n = blocks.length;
    if (n == 0) {
      return 0;
    }
    var i = _rawIndexAt(offset);
    while (i < n - 1 && !(blocks[i].height > 0.0)) {
      i++;
    }
    return i;
  }

  /// 不做零高跳过的原始定位：最后一个满足 tops[i] <= offset 的下标。
  /// 用「最后一个」而非「第一个」是为了让并列 top 的零高块自然让位给后面的实块。
  int _rawIndexAt(double offset) {
    final n = blocks.length;
    // 写法覆盖 NaN：非 (offset > 0) 都归 0。
    if (!(offset > 0.0)) {
      return 0;
    }
    if (offset >= contentHeight) {
      return n - 1;
    }
    var lo = 0;
    var hi = n - 1;
    var ans = 0;
    while (lo <= hi) {
      final mid = lo + ((hi - lo) >> 1);
      if (tops[mid] <= offset) {
        ans = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return ans;
  }

  /// 该 offset 在块内的比例 [0,1]；块高为 0 返回 0。
  double fractionInBlock(double offset) {
    final n = blocks.length;
    if (n == 0) {
      return 0.0;
    }
    final i = blockIndexAt(offset);
    final h = blocks[i].height;
    if (!(h > 0.0)) {
      return 0.0;
    }
    final raw = (offset - tops[i]) / h;
    if (!raw.isFinite) {
      return 0.0;
    }
    if (raw <= 0.0) {
      return 0.0;
    }
    if (raw >= 1.0) {
      return 1.0;
    }
    return raw;
  }
}
