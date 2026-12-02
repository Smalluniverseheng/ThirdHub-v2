// file: lib/core/state/view_anchor.dart

/// 列表恢复的锚点：第一可见项的 key + 它在视口内的相对偏移。
///
/// 刻意不依赖任何包（连 dart:convert 都不需要）：本文件要能在纯 Dart 下跑。
class ViewAnchor {
  const ViewAnchor({
    required this.itemKey,
    required this.index,
    required this.offsetInViewport,
    required this.itemCountAtSave,
    required this.filterSignature,
    required this.savedAtMs,
  });

  /// 锚点项的业务 key（图片 id / 消息 id）。列表项没有稳定 key 时为 null。
  final String? itemKey;

  /// 保存时刻锚点项的索引。key 失效时用它做比例回退。
  final int index;

  /// 锚点项顶部相对视口顶部的像素偏移，通常 <= 0（项被滚出视口一部分时为负）。
  final double offsetInViewport;

  /// 保存时刻的列表长度，比例回退的分母。
  final int itemCountAtSave;

  /// 筛选 + 排序的签名。签名变了列表语义就变了，不能硬恢复。
  final String? filterSignature;

  /// 保存时刻（毫秒）。由注入的 clock 写入，不在库内部读系统时间。
  final int savedAtMs;

  /// copyWith 里区分「没传」和「显式传 null」的哨兵。
  static const Object _unset = Object();

  ViewAnchor copyWith({
    Object? itemKey = _unset,
    int? index,
    double? offsetInViewport,
    int? itemCountAtSave,
    Object? filterSignature = _unset,
    int? savedAtMs,
  }) {
    return ViewAnchor(
      itemKey: identical(itemKey, _unset) ? this.itemKey : itemKey as String?,
      index: index ?? this.index,
      offsetInViewport: offsetInViewport ?? this.offsetInViewport,
      itemCountAtSave: itemCountAtSave ?? this.itemCountAtSave,
      filterSignature:
          identical(filterSignature, _unset) ? this.filterSignature : filterSignature as String?,
      savedAtMs: savedAtMs ?? this.savedAtMs,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'itemKey': itemKey,
      'index': index,
      'offsetInViewport': offsetInViewport,
      'itemCountAtSave': itemCountAtSave,
      'filterSignature': filterSignature,
      'savedAtMs': savedAtMs,
    };
  }

  /// 容错解析：任何字段缺失 / 类型不对 / 越界取值，一律返回 null，绝不抛。
  /// 旧版本写下的数据不能把新版本 App 弄崩，这是这条链路唯一的红线。
  static ViewAnchor? tryParse(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    final Object? index = raw['index'];
    final Object? count = raw['itemCountAtSave'];
    final Object? offset = raw['offsetInViewport'];
    final Object? savedAt = raw['savedAtMs'];
    if (index is! int || count is! int || offset is! num || savedAt is! int) {
      return null;
    }
    final Object? key = raw['itemKey'];
    final Object? filter = raw['filterSignature'];
    if (key != null && key is! String) {
      return null;
    }
    if (filter != null && filter is! String) {
      return null;
    }
    if (index < 0 || count < 0) {
      return null;
    }
    final double off = offset.toDouble();
    // NaN / Infinity 进了 scrollController 会直接把布局算崩，这里挡掉。
    if (off.isNaN || off.isInfinite) {
      return null;
    }
    return ViewAnchor(
      itemKey: key as String?,
      index: index,
      offsetInViewport: off,
      itemCountAtSave: count,
      filterSignature: filter as String?,
      savedAtMs: savedAt,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is ViewAnchor &&
        other.itemKey == itemKey &&
        other.index == index &&
        other.offsetInViewport == offsetInViewport &&
        other.itemCountAtSave == itemCountAtSave &&
        other.filterSignature == filterSignature &&
        other.savedAtMs == savedAtMs;
  }

  @override
  int get hashCode => Object.hash(
        itemKey,
        index,
        offsetInViewport,
        itemCountAtSave,
        filterSignature,
        savedAtMs,
      );

  @override
  String toString() {
    return 'ViewAnchor(key: $itemKey, index: $index, offset: $offsetInViewport, '
        'count: $itemCountAtSave, filter: $filterSignature, savedAt: $savedAtMs)';
  }
}

/// 当前列表的轻量索引项：只有 index + key，不持有完整业务对象。
class AnchoredList {
  const AnchoredList({required this.index, required this.key});

  final int index;
  final String key;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is AnchoredList && other.index == index && other.key == key;
  }

  @override
  int get hashCode => Object.hash(index, key);

  @override
  String toString() => 'AnchoredList(index: $index, key: $key)';
}

/// 把「保存的锚点」翻译成「当前列表里的落点」。三级回退：
/// 1) key 精确命中  2) 按比例换算的索引  3) 调用方再退到原 offset 钳制。
class AnchorResolver {
  AnchorResolver({required List<AnchoredList> items})
      : _indexByKey = <String, int>{},
        _length = items.length {
    for (final AnchoredList item in items) {
      // 同一 key 重复出现时保留首次位置：首现通常才是用户看到的那一条。
      _indexByKey.putIfAbsent(item.key, () => item.index);
    }
  }

  final Map<String, int> _indexByKey;
  final int _length;

  int get length => _length;

  /// O(1)。返回 null 表示这个 key 在当前列表里已经不存在（被删 / 被筛掉）。
  int? resolveKey(String key) => _indexByKey[key];

  /// 内容长度变了时的落点。
  ///
  /// 用比例法而不是直接钳制「保存的 index」：用户在第 1200/1200 张，前面插了 300 条新图，
  /// 直接钳制会停在 1199（其实是列表 1/5 处），比例法会落在 ~1500，视觉上仍在原相对位置。
  /// 取舍：比例法在「前插」场景会有一点漂移（用户感知为轻微偏移），比整体跳到错段落更好；
  /// 因此只在 key 失效时使用，key 命中时永远相信 key。
  int resolveNearest(int savedIndex, int savedItemCount) {
    final int current = _length;
    if (current <= 0) {
      return 0;
    }
    if (savedItemCount <= 0) {
      return _clampIndex(savedIndex, current);
    }
    final double ratio = savedIndex / savedItemCount;
    final int target = (ratio * current).round();
    return _clampIndex(target, current);
  }

  static int _clampIndex(int value, int length) {
    if (value < 0) {
      return 0;
    }
    if (value > length - 1) {
      return length - 1;
    }
    return value;
  }

  /// 容错解析，语义与 [ViewAnchor.tryParse] 一致：不合格就 null，不抛。
  static ViewAnchor? parse(Map<String, Object?>? raw) => ViewAnchor.tryParse(raw);

  /// 仅用于调试 / 单测快照，不参与持久化。
  Map<String, Object?> toJson() {
    return <String, Object?>{
      'count': _length,
      'entries': _indexByKey.entries
          .map((MapEntry<String, int> e) => <String, Object?>{'key': e.key, 'index': e.value})
          .toList(),
    };
  }
}
