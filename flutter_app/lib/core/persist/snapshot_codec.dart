// file: lib/core/persist/snapshot_codec.dart
//
// 列表视图快照的版本化编解码层。纯 Dart：只依赖 dart:core / dart:collection / dart:convert。
//
// ======================= 关键取舍 =======================
// 规则 A（未知字段保留）与规则 B（坏数据丢弃）同时约束"同一份输入"，必须先划清作用域，
// 否则两条规则互斥、必然打架。这里的分界是"已知短名 vs 未知键"：
//   * 已知短名 v/list/af/aik/fvi/fsig/x 上的非法值 → 规范化成安全默认（等于丢弃原值）；
//   * 未知键 → 原样进 extras 并在重新 encode 时写回（向前兼容的唯一手段）。
//   若对未知键也做"校验后丢弃"，老版本客户端写进去的字段会被新版本静默清空，
//   "回到原地"能力就在跨版本时断掉 —— 因此未知键一律保留，绝不校验。
//
// 规则 C（af 千分比）与规则 D（af 比例）是对同一个量的两种互斥量纲，只能靠版本号区分：
//   v1: af ∈ [0,1000] 的千分比整数；v2+: af ∈ [0,1] 的比例。
//   等价点：375‰ == 0.375（375/1000），表示同一滚动位置。互斥点：同一个数值不能两种解释。
//   代价（写在明处）：缺版本号时按 v1（千分比）解，所以"没有 v 字段、af 却已经是比例"的数据
//   会被读成 1/1000。这是 assumed-v1 的已知代价，换来的是"老数据全都能读"。
//
// 规则 E（超长截断）vs 规则 F（整条丢弃）：选截断。保留前缀仍可用于 key 前缀匹配/去重；
//   整条丢弃会让 listKey 变空，isUsable 直接 false，用户彻底回不到原地。
// =======================================================

import 'dart:collection';
import 'dart:convert';

/// 已知短名：写出时使用的键，也是 extras 的排除表。
/// 作用域说明：extras 里出现同名键一律丢弃，避免"未知字段"反向覆盖已知字段语义。
const Set<String> _knownKeys = <String>{'v', 'list', 'af', 'aik', 'fvi', 'fsig', 'x'};

/// 单个字符串字段上限（按 UTF-16 code unit 计）。256 足够装下 UUID / 复合业务 key，
/// 又能挡住脏数据里几 MB 的垃圾串把 SharedPreferences 撑爆。
const int _maxFieldChars = 256;

/// 原始 JSON 串上限。超过直接判脏：对超大串做 jsonDecode 没有收益，只有内存风险。
const int _maxRawChars = 65536;

/// 迁移备忘里的指纹上限（与 normalizeFilterSignature 保持一致）。
const int _maxFilterChars = 128;

/// 解码结果。ok 与 snapshot != null 严格同义，不额外维护状态位。
class DecodeOutcome {
  final ViewSnapshot? snapshot;
  final String reason;

  const DecodeOutcome({this.snapshot, required this.reason});

  /// 失败构造：snapshot 恒为 null。
  const DecodeOutcome.fail(this.reason) : snapshot = null;

  bool get ok => snapshot != null;

  @override
  String toString() => 'DecodeOutcome(ok=$ok, reason=$reason)';
}

/// 列表视图的持久化快照。字段只增不改；语义变更必须走版本号 + 迁移。
class ViewSnapshot {
  /// 当前写入版本。读入它只做两件事：判断要不要迁移、判断是不是未来数据。
  static const int kSnapshotVersion = 3;

  final int version;
  final String listKey;
  final double anchorFraction;
  final String anchorItemKey;
  final int firstVisibleIndex;
  final String filterSignature;

  /// 未知/未来字段。值统一字符串化（见 _stringifyExtra），保证重新 encode 时还在。
  final Map<String, String> extras;

  ViewSnapshot({
    this.version = kSnapshotVersion,
    this.listKey = '',
    this.anchorFraction = 0.0,
    this.anchorItemKey = '',
    this.firstVisibleIndex = 0,
    this.filterSignature = '',
    Map<String, String>? extras,
  }) : extras = Map<String, String>.unmodifiable(extras ?? const <String, String>{});

  /// 只覆盖传入的字段，其余沿用。这里不做规范化（规范化只发生在编解码边界，
  /// 否则 copyWith 会因为"悄悄改了值"让调用方的增量更新语义失真）。
  ViewSnapshot copyWith({
    int? version,
    String? listKey,
    double? anchorFraction,
    String? anchorItemKey,
    int? firstVisibleIndex,
    String? filterSignature,
    Map<String, String>? extras,
  }) {
    return ViewSnapshot(
      version: version ?? this.version,
      listKey: listKey ?? this.listKey,
      anchorFraction: anchorFraction ?? this.anchorFraction,
      anchorItemKey: anchorItemKey ?? this.anchorItemKey,
      firstVisibleIndex: firstVisibleIndex ?? this.firstVisibleIndex,
      filterSignature: filterSignature ?? this.filterSignature,
      extras: extras ?? this.extras,
    );
  }

  /// 能不能拿来恢复位置：必须知道是哪个列表，且至少有一个"位置证据"。
  bool get isUsable {
    if (listKey.isEmpty) return false;
    return anchorFraction > 0.0 || firstVisibleIndex > 0;
  }

  /// 一行摘要，供日志使用。所有换行/回车都被压成空格，保证日志单行可 grep。
  String toDebugString() {
    final buffer = StringBuffer()
      ..write('v=')
      ..write(version)
      ..write(' list=')
      ..write(_oneLine(listKey))
      ..write(' af=')
      ..write(anchorFraction.toStringAsFixed(3))
      ..write(' fvi=')
      ..write(firstVisibleIndex)
      ..write(' fsig=')
      ..write(_oneLine(filterSignature))
      ..write(' aik=')
      ..write(_oneLine(anchorItemKey))
      ..write(' x=')
      ..write(extras.length);
    return buffer.toString();
  }

  @override
  String toString() => toDebugString();

  // ---- 兼容入口：encode/decode 的正式实现放在 SnapshotCodec，
  // 这里保留同名实例方法，方便 "ViewSnapshot().decode(raw)" 这种老写法照旧编译。
  String encode(ViewSnapshot s) => const SnapshotCodec().encode(s);

  DecodeOutcome decode(String? raw) => const SnapshotCodec().decode(raw);

  static String _oneLine(String raw) {
    if (raw.isEmpty) return '';
    return raw.replaceAll('\r', ' ').replaceAll('\n', ' ');
  }
}

/// 编解码器。无状态，可 const 复用。
class SnapshotCodec {
  const SnapshotCodec();

  /// 紧凑 JSON，短名字段。写入永远落 [ViewSnapshot.kSnapshotVersion]，
  /// 不沿用 s.version —— 否则解码未来数据后再落盘会把 v99 写回去，污染存储。
  String encode(ViewSnapshot s) {
    final out = <String, Object?>{};
    out['v'] = ViewSnapshot.kSnapshotVersion;
    out['list'] = _fit(s.listKey);
    out['af'] = _fitFraction(s.anchorFraction);
    out['aik'] = _fit(s.anchorItemKey);
    out['fvi'] = s.firstVisibleIndex < 0 ? 0 : s.firstVisibleIndex;
    out['fsig'] = _fit(s.filterSignature);

    // SplayTreeMap 让 extras 的键按字典序输出：同样的输入 → 同样的字符串，
    // 便于快照比对/去重（jsonEncode 保留 Map 的迭代顺序）。
    final extraOut = SplayTreeMap<String, String>();
    s.extras.forEach((String k, String v) {
      if (!_knownKeys.contains(k)) extraOut[k] = v;
    });
    if (extraOut.isNotEmpty) out['x'] = extraOut;

    return jsonEncode(out);
  }

  /// 解码永不抛：任何脏输入都降级成 (snapshot: null / 尽力快照, reason)。
  ///
  /// reason 取值：
  ///   empty        raw 为 null / 空白
  ///   too-long     raw 超过 64KB，判脏
  ///   not-json     非 JSON，或顶层不是对象（数组/标量）
  ///   bad-version  版本号为整数但 < 1
  ///   assumed-v1   版本号缺失 / null / 非整数 / 类型不对 → 按 v1 解（reason 里写明）
  ///   future-vN    N > 当前版本 → 按当前版本尽力解，不抛
  ///   ok           干净的当前版本数据
  DecodeOutcome decode(String? raw) {
    if (raw == null) return const DecodeOutcome.fail('empty');
    final text = raw.trim();
    if (text.isEmpty) return const DecodeOutcome.fail('empty');
    if (text.length > _maxRawChars) return const DecodeOutcome.fail('too-long');

    Object? parsed;
    try {
      parsed = jsonDecode(text);
    } catch (_) {
      // FormatException 以及任何实现层异常都归到 not-json，绝不上抛。
      return const DecodeOutcome.fail('not-json');
    }
    if (parsed is! Map) return const DecodeOutcome.fail('not-json');

    final map = <String, dynamic>{};
    try {
      parsed.forEach((dynamic k, dynamic v) {
        map[k.toString()] = v;
      });
    } catch (_) {
      return const DecodeOutcome.fail('not-json');
    }

    final rawVersion = map['v'];
    int from;
    String note;
    if (rawVersion is int) {
      if (rawVersion < 1) return const DecodeOutcome.fail('bad-version');
      from = rawVersion;
      note = from > ViewSnapshot.kSnapshotVersion
          ? 'future-v$from'
          : 'ok';
    } else if (rawVersion is double &&
        rawVersion.isFinite &&
        rawVersion == rawVersion.truncateToDouble()) {
      // 3.0 这种整值 double 视为 3（JSON 里 3.0 与 3 常被不同序列化器混用）；
      // 2.5 是真·非整数，落到下面的 assumed-v1。
      final asInt = rawVersion.toInt();
      if (asInt < 1) return const DecodeOutcome.fail('bad-version');
      from = asInt;
      note = asInt > ViewSnapshot.kSnapshotVersion ? 'future-v$from' : 'ok';
    } else {
      // 缺失 / null / String('abc'/'0') / bool / 非整数 double → 一律当 v1 尝试。
      // 为什么不是 bad-version：类型损坏与"历史数据没有版本号"在字节层面不可区分，
      // 而 v1 是信息最少的解释，读得出来就比整条丢弃有用；用 assumed-v1 让调用方可观测。
      from = 1;
      note = 'assumed-v1';
    }

    try {
      final snapshot = _migrate(map, from);
      return DecodeOutcome(snapshot: snapshot, reason: note);
    } catch (_) {
      // 兜底：迁移/取值链上任何没预料到的异常都在这里收口，保证"解码永不抛"这条硬约束。
      return const DecodeOutcome.fail('bad-structure');
    }
  }

  /// 迁移链：只按 from 触发一次，所以不会对已迁移数据二次 /1000（幂等的来源）。
  /// from >= 当前版本（含未来数据）时直接按当前版式取值，不做任何改写。
  ViewSnapshot _migrate(Map<String, dynamic> m, int from) {
    var current = Map<String, dynamic>.from(m);
    var stage = from;
    if (stage < 2) {
      current = _migrateV1ToV2(current);
      stage = 2;
    }
    if (stage < 3) {
      current = _migrateV2ToV3(current);
      stage = 3;
    }
    return _fromMap(current);
  }

  /// v1 → v2：补 fsig；af 千分比 → 比例。
  /// 补 fsig='' 的含义是"这份老数据没有筛选指纹"，恢复位置时不与当前筛选做等价性判断
  /// （宁可恢复也不要不恢复：老数据本来就没有这个信息）。
  Map<String, dynamic> _migrateV1ToV2(Map<String, dynamic> m) {
    final out = Map<String, dynamic>.from(m);
    if (out['fsig'] == null) out['fsig'] = '';
    if (out['af'] != null) {
      // 375 / 1000.0 = 0.375。用 _asDouble 而不是强转，是为了让 '375' 这种字符串也能救回来。
      out['af'] = _asDouble(out['af']) / 1000.0;
    }
    return out;
  }

  /// v2 → v3：补 x（未知字段容器）；补 fvi 兜底（v2 没有 fvi，按 -1 读入再钳到 0）。
  /// 为什么是 -1 再钳而不是直接 0：-1 在迁移中间态里表达"未知"，钳制统一收在 _fromMap，
  /// 这样 v2 里显式写了 fvi: -7 的脏数据也走同一条规范化路径。
  Map<String, dynamic> _migrateV2ToV3(Map<String, dynamic> m) {
    final out = Map<String, dynamic>.from(m);
    if (out['x'] is! Map) out['x'] = <String, dynamic>{};
    final fvi = out.containsKey('fvi') ? _asInt(out['fvi']) : -1;
    out['fvi'] = fvi < 0 ? 0 : fvi;
    return out;
  }

  /// 迁移后的统一取值 + 规范化。所有钳制只在这里做一次，避免多处规则漂移。
  ViewSnapshot _fromMap(Map<String, dynamic> m) {
    final extras = SplayTreeMap<String, String>();

    // 先收 x 容器（encode 写出去的未知字段都在这里），再收顶层未知键。
    // 顶层未知键覆盖 x 里的同名键：它出现得更"显式"，且手写/新版本数据通常放顶层。
    final rawExtras = m['x'];
    if (rawExtras is Map) {
      rawExtras.forEach((dynamic k, dynamic v) {
        extras[k.toString()] = _stringifyExtra(v);
      });
    }
    m.forEach((String k, dynamic v) {
      if (!_knownKeys.contains(k)) extras[k] = _stringifyExtra(v);
    });

    final rawIndex = _asInt(m['fvi']);
    return ViewSnapshot(
      version: ViewSnapshot.kSnapshotVersion,
      listKey: _fit(_asString(m['list'])),
      anchorFraction: _fitFraction(_asDouble(m['af'])),
      anchorItemKey: _fit(_asString(m['aik'])),
      firstVisibleIndex: rawIndex < 0 ? 0 : rawIndex,
      filterSignature: _fit(_asString(m['fsig'])),
      extras: extras,
    );
  }

  /// 比例钳制到 [0,1]。NaN/±Infinity 一律归 0：
  /// NaN 参与比较恒为 false，若放行会污染下游 "af > 0" 这类判断（isUsable 永远 false 且无提示）。
  static double _fitFraction(double v) {
    if (v.isNaN || v.isInfinite) return 0.0;
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
  }

  /// 超长截断。按 UTF-16 code unit 截，但要避开把代理对劈成两半
  /// （半个代理对再被 jsonEncode 会变成替换字符，key 直接失真）。
  static String _fit(String v, [int max = _maxFieldChars]) {
    if (v.length <= max) return v;
    var cut = max;
    final unit = v.codeUnitAt(cut - 1);
    if (unit >= 0xD800 && unit <= 0xDBFF) cut -= 1;
    return v.substring(0, cut);
  }

  /// 类型不对就当空串（已知字段的"丢弃原值"分支）。
  static String _asString(Object? v) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is num || v is bool) return v.toString();
    return '';
  }

  /// 宽容数值：字符串数字也认（'0.375'、'NaN'、'Infinity' 都能被 double.tryParse 处理，
  /// 其中 NaN/Infinity 交给 _fitFraction 归 0）。
  static double _asDouble(Object? v) {
    if (v == null) return 0.0;
    if (v is double) return v;
    if (v is num) return v.toDouble();
    if (v is String) {
      final parsed = double.tryParse(v.trim());
      return parsed ?? 0.0;
    }
    return 0.0;
  }

  /// 宽容整数。double 走范围保护：超出 ±2^53 的 double 转 int 在 VM/Web 上语义不一致，
  /// 直接归 0（这种值一定是脏数据，不该让它决定滚动位置）。
  static int _asInt(Object? v) {
    if (v == null) return 0;
    if (v is int) return v;
    if (v is double) {
      if (!v.isFinite) return 0;
      if (v.abs() > 9007199254740992.0) return 0;
      return v.toInt();
    }
    if (v is String) {
      final trimmed = v.trim();
      final asInt = int.tryParse(trimmed);
      if (asInt != null) return asInt;
      final asDouble = double.tryParse(trimmed);
      if (asDouble != null && asDouble.isFinite && asDouble.abs() <= 9007199254740992.0) {
        return asDouble.toInt();
      }
      return 0;
    }
    return 0;
  }

  /// extras 的值统一转成 String（契约要求 Map<String,String>）。
  /// 非字符串值用 jsonEncode 保留结构（'{"a":1}'），因此再次 encode 后值仍是合法 JSON 文本，
  /// 代价是数值/对象会被"字符串化"一次 —— 这是 Map<String,String> 这个类型的固有取舍。
  static String _stringifyExtra(Object? v) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is num || v is bool) return v.toString();
    try {
      return jsonEncode(v);
    } catch (_) {
      return v.toString();
    }
  }
}

/// 顶层便捷函数：不想持有实例时用这个（等价于 const SnapshotCodec().encode）。
String encodeSnapshot(ViewSnapshot s) => const SnapshotCodec().encode(s);

/// 顶层便捷函数：等价于 const SnapshotCodec().decode(raw)。
DecodeOutcome decodeSnapshot(String? raw) => const SnapshotCodec().decode(raw);

/// 迁移备忘里用到的指纹上限常量，导出给测试/调用方引用，避免魔法数字散落。
const int kMaxFilterSignatureChars = _maxFilterChars;
