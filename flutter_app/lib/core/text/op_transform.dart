// file: lib/core/text/op_transform.dart
/// 单行纯文本的操作变换层（operational transform）：insert / delete 两种操作，
/// 提供 [apply]（重放）、[transform]（并发变换）、[compose]（串行合并）。
///
/// 设计约束（与验收口径一一对应）：
/// * 纯 Dart，不依赖 Flutter / `dart:io` / `dart:math`；
/// * 所有下标都是 UTF-16 code unit 下标，与 `String.substring` 完全一致；
/// * 每个操作携带 [TextOp.baseLength]（生成它时文本的长度），这是对齐两端的唯一依据；
/// * 非法输入在工厂处拒绝（返回 `null`，不抛异常），不做静默修正，
///   见 [TextOp.insert] / [TextOp.delete] 的文档；
/// * 所有函数都是纯函数：同输入两次调用，返回值与诊断计数逐位相等。
///
/// 本文件里"坑"的落点：
/// * 坑一（裸下标重放）由 [transform] 负责改写下标；
/// * 坑二（删除范围被插入撑开）由 [transform] 的 insert×delete 分支负责加长/收缩；
/// * 坑三（compose 顺序反了）由 [compose] 的 `b.baseLength` 校验直接拒绝；
/// * 坑四（变换后越界）由 [apply] 的 clamp + stale 判定兜住，永不抛；
/// * 坑五（重发同一条操作被当成冲突）由 [transform] 的"完全相同删除 → 双侧 noop"保证幂等。
library;

/// 操作类型。
enum TextOpKind {
  /// 在 [TextOp.at] 处插入 [TextOp.text]。
  insert,

  /// 删除左闭右开区间 `[TextOp.from, TextOp.to)`。
  delete,

  /// 空操作，只承载 [TextOp.baseLength]，`deltaLength == 0`。
  noop,
}

/// 不可变文本操作值对象。
///
/// 构造函数整体私有：外部只能通过 [TextOp.insert] / [TextOp.delete] /
/// [TextOp.noop] 三个校验入口创建，非法下标在构造期即被拒绝（返回 `null`）。
class TextOp {
  const TextOp._({
    required this.kind,
    required this.baseLength,
    this.at = 0,
    this.text = '',
    this.from = 0,
    this.to = 0,
  });

  /// 操作类型。
  final TextOpKind kind;

  /// 生成该操作时文本的 UTF-16 长度。
  final int baseLength;

  /// [TextOpKind.insert] 的插入点（UTF-16 下标）。
  final int at;

  /// [TextOpKind.insert] 要插入的内容。
  final String text;

  /// [TextOpKind.delete] 的起点（含）。
  final int from;

  /// [TextOpKind.delete] 的终点（不含）。
  final int to;

  /// 构造一条 insert 操作。
  ///
  /// 拒绝条件（返回 `null`，不抛异常）：
  /// `baseLength < 0`、`at < 0`、`at > baseLength`、`text.isEmpty`。
  static TextOp? insert(int at, String text, int baseLength) {
    if (baseLength < 0) return null;
    if (at < 0 || at > baseLength) return null;
    if (text.isEmpty) return null;
    return TextOp._(
      kind: TextOpKind.insert,
      baseLength: baseLength,
      at: at,
      text: text,
    );
  }

  /// 构造一条 delete 操作。
  ///
  /// 拒绝条件（返回 `null`，不抛异常）：
  /// `baseLength < 0`、`from < 0`、`to > baseLength`、`to <= from`
  /// （空区间不是合法 delete，需要空操作请用 [TextOp.noop]）。
  static TextOp? delete(int from, int to, int baseLength) {
    if (baseLength < 0) return null;
    if (from < 0 || to > baseLength) return null;
    if (to <= from) return null;
    return TextOp._(
      kind: TextOpKind.delete,
      baseLength: baseLength,
      from: from,
      to: to,
    );
  }

  /// 构造一条 noop，仅用于"变换后降级"的内部语义。
  static TextOp noop(int baseLength) => TextOp._(
        kind: TextOpKind.noop,
        baseLength: baseLength < 0 ? 0 : baseLength,
      );

  /// 不做任何校验的 insert 构造入口。
  ///
  /// 只为验证 [apply] 的"越界一律夹到 `[0, text.length]` 再切"这条防御分支而存在；
  /// 业务代码必须走 [TextOp.insert]，否则 [transform] / [compose] 的前提不成立。
  static TextOp unsafeInsert(int at, String text, int baseLength) => TextOp._(
        kind: TextOpKind.insert,
        baseLength: baseLength,
        at: at,
        text: text,
      );

  /// 不做任何校验的 delete 构造入口，用途同 [TextOp.unsafeInsert]。
  static TextOp unsafeDelete(int from, int to, int baseLength) => TextOp._(
        kind: TextOpKind.delete,
        baseLength: baseLength,
        from: from,
        to: to,
      );

  /// 是否为插入。
  bool get isInsert => kind == TextOpKind.insert;

  /// 是否为删除。
  bool get isDelete => kind == TextOpKind.delete;

  /// 是否为空操作。
  bool get isNoop => kind == TextOpKind.noop;

  /// 净长度变化：insert 为 `+text.length`，delete 为 `-(to - from)`，noop 为 0。
  int get deltaLength {
    switch (kind) {
      case TextOpKind.insert:
        return text.length;
      case TextOpKind.delete:
        return -(to - from);
      case TextOpKind.noop:
        return 0;
    }
  }

  /// 该操作生效后的文本长度（`baseLength + deltaLength`）。
  int get resultLength => baseLength + deltaLength;

  /// 改成作用在另一份文本长度上的同一操作（只换 `baseLength`）。
  TextOp copyWithBase(int newBaseLength) => TextOp._(
        kind: kind,
        baseLength: newBaseLength < 0 ? 0 : newBaseLength,
        at: at,
        text: text,
        from: from,
        to: to,
      );

  @override
  bool operator ==(Object other) =>
      other is TextOp &&
      other.kind == kind &&
      other.baseLength == baseLength &&
      other.at == at &&
      other.text == text &&
      other.from == from &&
      other.to == to;

  @override
  int get hashCode => Object.hash(kind, baseLength, at, text, from, to);

  @override
  String toString() {
    switch (kind) {
      case TextOpKind.insert:
        return 'TextOp.insert(at: $at, len: ${text.length}, base: $baseLength)';
      case TextOpKind.delete:
        return 'TextOp.delete([$from, $to), base: $baseLength)';
      case TextOpKind.noop:
        return 'TextOp.noop(base: $baseLength)';
    }
  }
}

/// 诊断计数（只增语义不变：计数不影响任何返回值）。
class OpDiagnostics {
  const OpDiagnostics({
    this.stale = 0,
    this.clamped = 0,
    this.noopCount = 0,
    this.droppedSurrogates = 0,
  });

  /// 全零诊断。
  static const OpDiagnostics none = OpDiagnostics();

  /// 因 `baseLength` 与文本长度不符而被判过期的次数（0 或 1）。
  final int stale;

  /// 下标被夹到 `[0, text.length]` 的次数。
  final int clamped;

  /// 降级为 noop 的操作条数。
  final int noopCount;

  /// 因落在代理对中间而回退/前进、从而避免劈开码点的次数。
  final int droppedSurrogates;

  /// 是否没有任何诊断事件。
  bool get isEmpty =>
      stale == 0 &&
      clamped == 0 &&
      noopCount == 0 &&
      droppedSurrogates == 0;

  /// 合并两份诊断。
  OpDiagnostics merge(OpDiagnostics other) => OpDiagnostics(
        stale: stale + other.stale,
        clamped: clamped + other.clamped,
        noopCount: noopCount + other.noopCount,
        droppedSurrogates: droppedSurrogates + other.droppedSurrogates,
      );

  @override
  bool operator ==(Object other) =>
      other is OpDiagnostics &&
      other.stale == stale &&
      other.clamped == clamped &&
      other.noopCount == noopCount &&
      other.droppedSurrogates == droppedSurrogates;

  @override
  int get hashCode => Object.hash(stale, clamped, noopCount, droppedSurrogates);

  @override
  String toString() => 'OpDiagnostics(stale: $stale, clamped: $clamped, '
      'noop: $noopCount, droppedSurrogates: $droppedSurrogates)';
}

/// [applyWithDiagnostics] 的返回值。
class TextApplyResult {
  const TextApplyResult({required this.text, required this.diag});

  /// 重放后的文本。
  final String text;

  /// 本次重放的诊断计数。
  final OpDiagnostics diag;

  /// 操作是否因 `baseLength` 不符被判过期（此时 [text] 与输入逐位相同）。
  bool get stale => diag.stale > 0;

  @override
  String toString() => 'TextApplyResult(len: ${text.length}, stale: $stale, $diag)';
}

/// [transform] 的返回值。
class TransformResult {
  const TransformResult({
    required this.aAfterB,
    required this.bAfterA,
    this.diag = OpDiagnostics.none,
  });

  /// 在 b 已经生效的文本上重放 a。
  final TextOp aAfterB;

  /// 在 a 已经生效的文本上重放 b。
  final TextOp bAfterA;

  /// 本次变换的诊断计数。
  final OpDiagnostics diag;

  @override
  String toString() => 'TransformResult(aAfterB: $aAfterB, bAfterA: $bAfterA, $diag)';
}

/// 把下标朝码点边界吸附：`[0, text.length]` 内的位置本身合法，
/// 当它正切在代理对中间时回退一位（用于插入点、删除起点）。
int _snapBackward(String text, int index) => _splitsPair(text, index) ? index - 1 : index;

/// 同上，但向前进位一位（用于删除终点：多切一个码点，而不是留下孤立高位代理）。
int _snapForward(String text, int index) => _splitsPair(text, index) ? index + 1 : index;

/// `index` 是否把 `text` 的某个代理对劈成两半。
bool _splitsPair(String text, int index) {
  if (index <= 0 || index >= text.length) return false;
  final hi = text.codeUnitAt(index - 1);
  final lo = text.codeUnitAt(index);
  return _isHighSurrogate(hi) && _isLowSurrogate(lo);
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

/// 可变的诊断累加器；对外只暴露不可变的 [OpDiagnostics]。
class _Counter {
  int stale = 0;
  int clamped = 0;
  int noopCount = 0;
  int droppedSurrogates = 0;

  OpDiagnostics snapshot() => OpDiagnostics(
        stale: stale,
        clamped: clamped,
        noopCount: noopCount,
        droppedSurrogates: droppedSurrogates,
      );
}

TextOp _mkInsert(int at, String text, int baseLength) => TextOp._(
      kind: TextOpKind.insert,
      baseLength: baseLength,
      at: at,
      text: text,
    );

TextOp _mkDelete(int from, int to, int baseLength) => TextOp._(
      kind: TextOpKind.delete,
      baseLength: baseLength,
      from: from,
      to: to,
    );

TextOp _mkNoop(int baseLength) =>
    TextOp._(kind: TextOpKind.noop, baseLength: baseLength < 0 ? 0 : baseLength);

/// 按基准文本把操作的下标吸附到码点边界，并把越界下标夹回合法范围。
///
/// 公开给调用方在"拿到文本后再规范化一次"时使用；[transform] 传入 `baseText`
/// 时内部也会走同一条路径。
TextOp alignToCodePoints(TextOp op, String text) =>
    _alignOp(op, text, _Counter());

TextOp _alignOp(TextOp op, String text, _Counter counter) {
  switch (op.kind) {
    case TextOpKind.noop:
      return op;
    case TextOpKind.insert:
      var at = op.at;
      if (at < 0) {
        at = 0;
        counter.clamped++;
      }
      if (at > text.length) {
        at = text.length;
        counter.clamped++;
      }
      final snapped = _snapBackward(text, at);
      if (snapped != at) counter.droppedSurrogates++;
      return _mkInsert(snapped, op.text, op.baseLength);
    case TextOpKind.delete:
      var from = op.from;
      var to = op.to;
      if (from < 0) {
        from = 0;
        counter.clamped++;
      }
      if (from > text.length) {
        from = text.length;
        counter.clamped++;
      }
      if (to < 0) {
        to = 0;
        counter.clamped++;
      }
      if (to > text.length) {
        to = text.length;
        counter.clamped++;
      }
      // from 回退、to 前进：两端都朝"少切一个码点"的方向收，宁可少删不留孤立代理。
      final snappedFrom = _snapBackward(text, from);
      if (snappedFrom != from) {
        from = snappedFrom;
        counter.droppedSurrogates++;
      }
      final snappedTo = _snapForward(text, to);
      if (snappedTo != to) {
        to = snappedTo;
        counter.droppedSurrogates++;
      }
      if (from >= to) {
        counter.noopCount++;
        return _mkNoop(op.baseLength);
      }
      return _mkDelete(from, to, op.baseLength);
  }
}

/// 重放：把 [op] 作用到 [text] 上，返回新文本，永不抛异常。
///
/// * `op.baseLength != text.length` → 判定过期，原样返回 [text]；
/// * 下标越界 → 夹到 `[0, text.length]`；
/// * `delete` 的 `from >= to` → noop；
/// * 落点切在代理对中间 → 吸附到码点边界。
String apply(String text, TextOp op) => applyWithDiagnostics(text, op).text;

/// 与 [apply] 同一套语义，但把诊断计数一并返回。
///
/// 计数只做观测：同一组 `(text, op)` 连续调用两次，[TextApplyResult.text]
/// 与 [TextApplyResult.diag] 逐位相等，且不依赖任何缓存。
TextApplyResult applyWithDiagnostics(String text, TextOp op) {
  final counter = _Counter();
  if (op.baseLength != text.length) {
    counter.stale++;
    return TextApplyResult(text: text, diag: counter.snapshot());
  }
  switch (op.kind) {
    case TextOpKind.noop:
      counter.noopCount++;
      return TextApplyResult(text: text, diag: counter.snapshot());
    case TextOpKind.insert:
      final aligned = _alignOp(op, text, counter);
      if (aligned.isNoop) {
        return TextApplyResult(text: text, diag: counter.snapshot());
      }
      final at = aligned.at;
      return TextApplyResult(
        text: text.substring(0, at) + aligned.text + text.substring(at),
        diag: counter.snapshot(),
      );
    case TextOpKind.delete:
      final aligned = _alignOp(op, text, counter);
      if (aligned.isNoop) {
        return TextApplyResult(text: text, diag: counter.snapshot());
      }
      return TextApplyResult(
        text: text.substring(0, aligned.from) + text.substring(aligned.to),
        diag: counter.snapshot(),
      );
  }
}

/// 并发变换：返回 `(aAfterB, bAfterA)`。
///
/// 语义是"在 b 已经生效的文本上重放 a" 与 "在 a 已经生效的文本上重放 b"，
/// 两侧输出的 `baseLength` 都已更新为对方生效后的文本长度。
///
/// [baseText] 传入共同基准文本时，两条操作会先按它做码点边界吸附（规则 2）；
/// 不传则视调用方已经对齐。下标约定见 [transform] 各分支注释。
///
/// 收敛判据（唯一正确性判据）：
/// `apply(apply(T, a), bAfterA) == apply(apply(T, b), aAfterB)`。
TransformResult transform(TextOp a, TextOp b, {String? baseText}) {
  final counter = _Counter();
  var x = a;
  var y = b;
  if (baseText != null) {
    x = _alignOp(x, baseText, counter);
    y = _alignOp(y, baseText, counter);
  }

  final lenAfterB = y.resultLength;
  final lenAfterA = x.resultLength;
  final TextOp aAfterB;
  final TextOp bAfterA;

  if (x.isNoop) {
    counter.noopCount++;
    aAfterB = _mkNoop(lenAfterB);
    bAfterA = y.copyWithBase(lenAfterA);
  } else if (y.isNoop) {
    counter.noopCount++;
    aAfterB = x.copyWithBase(lenAfterB);
    bAfterA = _mkNoop(lenAfterA);
  } else if (x.isInsert && y.isInsert) {
    if (x.at <= y.at) {
      // 同点插入：a 在前（tie 约定），a 不动、b 右移 a 的长度。
      aAfterB = _mkInsert(x.at, x.text, lenAfterB);
      bAfterA = _mkInsert(y.at + x.text.length, y.text, lenAfterA);
    } else {
      aAfterB = _mkInsert(x.at + y.text.length, x.text, lenAfterB);
      bAfterA = _mkInsert(y.at, y.text, lenAfterA);
    }
  } else if (x.isInsert && y.isDelete) {
    final pair = _insertAgainstDelete(x, y, counter);
    aAfterB = pair.insertAfterDelete;
    bAfterA = pair.deleteAfterInsert;
  } else if (x.isDelete && y.isInsert) {
    final pair = _insertAgainstDelete(y, x, counter);
    aAfterB = pair.deleteAfterInsert;
    bAfterA = pair.insertAfterDelete;
  } else {
    // delete × delete
    if (x.from == y.from && x.to == y.to) {
      // 坑五：重发的同一条操作必须幂等 —— 两侧都降级为 noop。
      counter.noopCount += 2;
      aAfterB = _mkNoop(lenAfterB);
      bAfterA = _mkNoop(lenAfterA);
    } else {
      final residualA = _deleteResidual(x.from, x.to, y.from, y.to);
      final residualB = _deleteResidual(y.from, y.to, x.from, x.to);
      if (residualA == null) counter.noopCount++;
      if (residualB == null) counter.noopCount++;
      aAfterB = residualA == null
          ? _mkNoop(lenAfterB)
          : _mkDelete(residualA.$1, residualA.$2, lenAfterB);
      bAfterA = residualB == null
          ? _mkNoop(lenAfterA)
          : _mkDelete(residualB.$1, residualB.$2, lenAfterA);
    }
  }

  return TransformResult(
    aAfterB: aAfterB,
    bAfterA: bAfterA,
    diag: counter.snapshot(),
  );
}

/// delete × delete：把自己区间里"还没被 [other] 删掉"的那一段算出来。
///
/// 返回 `null` 表示自己被完全覆盖（降级 noop）。返回区间坐标已经是
/// "对方生效之后"的坐标系。
(int, int)? _deleteResidual(int a1, int a2, int b1, int b2) {
  final removed = b2 - b1;
  if (a2 <= b1) {
    // a 完全在 b 之前：b 的删除发生在 a 之后，下标不变。
    return (a1, a2);
  }
  if (a1 >= b2) {
    // a 完全在 b 之后：整体左移 b 的长度。
    return (a1 - removed, a2 - removed);
  }
  if (a1 < b1) {
    // a 的头部露出 b 之外；若 a 还整个包住 b，尾部在 b 坐标系里左移后与头部拼接成一段。
    final newTo = a2 <= b2 ? b1 : a2 - removed;
    return newTo > a1 ? (a1, newTo) : null;
  }
  if (a1 == b1) {
    if (a2 <= b2) return null; // a ⊆ b
    return (b1, a2 - removed); // b 是 a 的真前缀
  }
  // b1 < a1 < b2
  if (a2 <= b2) return null; // a ⊆ b
  // b 的头部与 a 的头部重叠：a 的尾部左移后贴到 b1。
  return (b1, a2 - removed);
}

class _InsertDeletePair {
  const _InsertDeletePair(this.insertAfterDelete, this.deleteAfterInsert);

  final TextOp insertAfterDelete;
  final TextOp deleteAfterInsert;
}

/// insert × delete 的全部四种相对位置。
///
/// `insAfterDel.baseLength = del.resultLength`，`delAfterIns.baseLength = ins.resultLength`。
_InsertDeletePair _insertAgainstDelete(
  TextOp ins,
  TextOp del,
  _Counter counter,
) {
  final from = del.from;
  final to = del.to;
  final removed = to - from;
  final insLen = ins.text.length;
  final delResult = del.resultLength;
  final insResult = ins.resultLength;

  if (ins.at <= from) {
    // 插入在删除区之前（含恰在起点，tie 约定为"插入在前"）：
    // 插入侧下标不动；删除侧在插入方文本上整体右移 insLen —— 否则会删到插入内容。
    return _InsertDeletePair(
      _mkInsert(ins.at, ins.text, delResult),
      _mkDelete(from + insLen, to + insLen, insResult),
    );
  }
  if (ins.at >= to) {
    // 插入在删除区之后（含恰好 = to）：插入左移，删除不动。
    final shifted = ins.at - removed;
    return _InsertDeletePair(
      _mkInsert(shifted, ins.text, delResult),
      _mkDelete(from, to, insResult),
    );
  }
  // from < at < to：插入点落在被删掉的区间内部，插入内容随之消失，
  // 删除必须加长 insLen（坑二：否则少删一截）。插入侧降级为 noop，
  // 这样两条重放路径才等长 —— 若保留"夹到 from"，两端文本就会分叉。
  counter.noopCount++;
  return _InsertDeletePair(
    _mkNoop(delResult),
    _mkDelete(from, to + insLen, insResult),
  );
}

/// 串行合并：`b` 是在 `a` 生效后的文本上生成的，返回"先 a 后 b"的等价单条操作。
///
/// 前置校验 `b.baseLength == a.baseLength + a.deltaLength`，不成立直接返回 `null`
/// （坑三：顺序反了会被这一条当场拦下，而不是给出一个只对后半段正确的结果）。
///
/// 单区间模型下很多组合无法用一条 insert / delete 表达（例如"在 p 处删一段、
/// 又在另一处插一段"），这些都返回 `null`，不返回近似结果。
TextOp? compose(TextOp a, TextOp b) {
  if (b.baseLength != a.baseLength + a.deltaLength) return null;
  if (a.isNoop) return b.copyWithBase(a.baseLength);
  if (b.isNoop) return a;

  if (a.isInsert && b.isInsert) {
    final insetEnd = a.at + a.text.length;
    if (b.at == a.at) {
      // b 插在 a 插入内容之前。
      return _mkInsert(a.at, b.text + a.text, a.baseLength);
    }
    if (b.at == insetEnd) {
      // b 接在 a 插入内容之后。
      return _mkInsert(a.at, a.text + b.text, a.baseLength);
    }
    return null;
  }

  if (a.isInsert && b.isDelete) {
    final insetStart = a.at;
    final insetEnd = a.at + a.text.length;
    final insideInserted = b.from >= insetStart && b.to <= insetEnd;
    if (!insideInserted) return null;
    final kept = a.text.substring(0, b.from - insetStart) +
        a.text.substring(b.to - insetStart);
    if (kept.isEmpty) return null;
    return _mkInsert(a.at, kept, a.baseLength);
  }

  if (a.isDelete && b.isDelete) {
    final aLen = a.to - a.from;
    final int bBaseFrom;
    final int bBaseTo;
    if (b.to <= a.from) {
      bBaseFrom = b.from;
      bBaseTo = b.to;
    } else if (b.from >= a.from) {
      bBaseFrom = b.from + aLen;
      bBaseTo = b.to + aLen;
    } else {
      return null;
    }
    if (bBaseTo == a.from) {
      // 紧贴在 a 之前的删除，向后合并。
      return _mkDelete(bBaseFrom, a.to, a.baseLength);
    }
    if (bBaseFrom == a.to) {
      // 紧贴在 a 之后的删除，向前合并。
      return _mkDelete(a.from, bBaseTo, a.baseLength);
    }
    return null;
  }

  // delete 后 insert：一条操作表达不了"删一段 + 插一段"。
  return null;
}
