// file: lib/core/text/blocks_sliver_list.dart

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderObject;

import 'paragraph_block.dart';
import 'selection_range.dart';

/// 宿主可用它读取某块对应的渲染对象做调试。
typedef BlockRenderObjectVisitor = void Function(
  int blockIndex,
  RenderObject renderObject,
);

/// 只构建可见块的懒渲染列表；选区外的块不注册选择能力。
class TextBlockSliver extends StatelessWidget {
  const TextBlockSliver({
    super.key,
    required this.blocks,
    required this.selection,
    required this.style,
    required this.textScaler,
  });

  final List<TextBlock> blocks;
  final GlobalRange selection;
  final TextStyle style;
  final TextScaler textScaler;

  @override
  Widget build(BuildContext context) {
    return SliverList.builder(
      itemCount: blocks.length,
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: true,
      findChildIndexCallback: _findChildIndex,
      itemBuilder: (BuildContext context, int index) {
        final TextBlock block = blocks[index];
        final (int localStart, _) =
            SelectionMath.toBlockLocal(block, selection);
        return _BlockTile(
          key: ValueKey<int>(block.index),
          block: block,
          style: style,
          textScaler: textScaler,
          selectionEnabled: localStart != -1,
        );
      },
    );
  }

  int? _findChildIndex(Key key) {
    if (key is! ValueKey<int>) return null;
    final int wanted = key.value;
    if (wanted >= 0 && wanted < blocks.length && blocks[wanted].index == wanted) {
      return wanted;
    }
    for (int i = 0; i < blocks.length; i += 1) {
      if (blocks[i].index == wanted) return i;
    }
    return null;
  }

  /// 二分查找 charOffset 所在块；空列表返回 -1，越界钳到首/末块。
  static int findBlockForOffset(int charOffset, List<TextBlock> blocks) {
    if (blocks.isEmpty) return -1;
    if (charOffset < blocks.first.charOffset) return 0;
    int lo = 0;
    int hi = blocks.length - 1;
    while (lo < hi) {
      final int mid = lo + ((hi - lo + 1) >> 1);
      if (blocks[mid].charOffset <= charOffset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }
}

class _BlockTile extends StatefulWidget {
  const _BlockTile({
    super.key,
    required this.block,
    required this.style,
    required this.textScaler,
    required this.selectionEnabled,
  });

  final TextBlock block;
  final TextStyle style;
  final TextScaler textScaler;
  final bool selectionEnabled;

  @override
  State<_BlockTile> createState() => _BlockTileState();
}

class _BlockTileState extends State<_BlockTile> {
  TextSpan? _cachedSpan;
  TextStyle? _cachedStyle;
  String? _cachedText;

  /// TextStyle 有值相等语义：字号未变时复用同一 TextSpan，避免重排。
  TextSpan _span() {
    final TextSpan? cached = _cachedSpan;
    if (cached != null &&
        _cachedStyle == widget.style &&
        _cachedText == widget.block.text) {
      return cached;
    }
    final TextSpan created = TextSpan(
      text: widget.block.text,
      style: widget.style,
    );
    _cachedSpan = created;
    _cachedStyle = widget.style;
    _cachedText = widget.block.text;
    return created;
  }

  @override
  Widget build(BuildContext context) {
    final SelectableText selectable = SelectableText.rich(
      _span(),
      textScaler: widget.textScaler,
    );
    if (widget.selectionEnabled) return selectable;
    return SelectionContainer.disabled(child: selectable);
  }
}
