// file: lib/core/paste/paste_sanitizer.dart
/// TH-151 富文本粘贴净化层：剪贴板 `text/html` + `text/plain` → 结构化块列表 + 诊断。
///
/// 设计约束（全部为硬约束，不是建议）：
/// * 纯 Dart，只用 `dart:core`；不引 Flutter、IO、DOM 相关库。
/// * 单趟字符扫描建"事件流 + 栈机"，**绝不** `replaceAll` 循环剥标签（O(n²) 的根源）。
/// * 任何输入都不抛异常：`null`、`<`、未闭合标签、交错闭合、超深嵌套、非法代理对全部降级。
/// * 输出不可变且确定：同输入两次调用 `blocks` / `stats` 逐字段 `==` 且 `toString()` 一致。
library;

// ---------------------------------------------------------------------------
// 1. 输出模型（全部不可变）
// ---------------------------------------------------------------------------

/// 块类型域。
enum BlockKind {
  paragraph,
  heading1,
  heading2,
  heading3,
  listItem,
  quote,
  codeBlock,
  divider,
}

/// 数据来源 / 降级原因。[reason] 是稳定的字符串口径。
enum PasteSource { html, plain, empty, tooLarge }

/// [PasteSource] 的字符串口径：`html` / `plain` / `empty` / `too-large`。
extension PasteSourceReason on PasteSource {
  String get reason => switch (this) {
    PasteSource.html => 'html',
    PasteSource.plain => 'plain',
    PasteSource.empty => 'empty',
    PasteSource.tooLarge => 'too-large',
  };
}

/// 限额配置。任何非正数在 [normalized] 里回落到本表默认值，
/// 保证「传 0 或负数」不会除零、不会死循环、不会把所有内容判超限。
class PasteLimits {
  const PasteLimits({
    this.maxInputChars = 200000,
    this.maxBlocks = 5000,
    this.maxDepth = 64,
    this.maxRunsPerBlock = 200,
    this.maxListDepth = 8,
    this.maxHrefChars = 2048,
    this.maxStyleChars = 512,
  });

  /// 输入字符数上限，超出直接 `reason: too-large` 并返回空块列表。
  final int maxInputChars;

  /// 块数上限，超出截断并置 `truncated = true`。
  final int maxBlocks;

  /// 元素嵌套深度上限，超出按「丢标签留内容」处理并累加 `depthClipped`。
  final int maxDepth;

  /// 单块 run 数上限，超出后只把文字并入最后一个 run（不丢字）。
  final int maxRunsPerBlock;

  /// 列表层级上限，`li.depth` 夹到 `[0, maxListDepth]`。
  final int maxListDepth;

  /// href 长度上限，超出按非法处理。
  final int maxHrefChars;

  /// style 属性长度上限，超出按解析失败处理（不抛）。
  final int maxStyleChars;

  static const PasteLimits defaults = PasteLimits();

  /// 硬兜底：任一字段 <= 0 时取默认值。
  PasteLimits normalized() => PasteLimits(
    maxInputChars: maxInputChars > 0 ? maxInputChars : 200000,
    maxBlocks: maxBlocks > 0 ? maxBlocks : 5000,
    maxDepth: maxDepth > 0 ? maxDepth : 64,
    maxRunsPerBlock: maxRunsPerBlock > 0 ? maxRunsPerBlock : 200,
    maxListDepth: maxListDepth > 0 ? maxListDepth : 8,
    maxHrefChars: maxHrefChars > 0 ? maxHrefChars : 2048,
    maxStyleChars: maxStyleChars > 0 ? maxStyleChars : 512,
  );

  @override
  String toString() =>
      'PasteLimits(maxInputChars: $maxInputChars, maxBlocks: $maxBlocks, '
      'maxDepth: $maxDepth, maxRunsPerBlock: $maxRunsPerBlock, '
      'maxListDepth: $maxListDepth, maxHrefChars: $maxHrefChars, '
      'maxStyleChars: $maxStyleChars)';
}

/// 一行内的一段同格式文本。不可变。
class PasteRun {
  PasteRun({
    required this.text,
    this.bold = false,
    this.italic = false,
    this.strike = false,
    this.code = false,
    this.href,
  });

  final String text;
  final bool bold;
  final bool italic;

  /// 删除线（来自 `s` 标签或 `text-decoration: line-through`）。
  final bool strike;

  /// 行内代码（来自 `code` 标签，或整个 `pre` 块）。
  final bool code;

  /// 已校验的链接；非法/缺失恒为 `null`。
  final String? href;

  PasteRun copyWith({String? text}) => PasteRun(
    text: text ?? this.text,
    bold: bold,
    italic: italic,
    strike: strike,
    code: code,
    href: href,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PasteRun &&
          other.text == text &&
          other.bold == bold &&
          other.italic == italic &&
          other.strike == strike &&
          other.code == code &&
          other.href == href;

  @override
  int get hashCode => Object.hash(text, bold, italic, strike, code, href);

  @override
  String toString() =>
      'PasteRun("$text", bold: $bold, italic: $italic, strike: $strike, '
      'code: $code, href: $href)';
}

/// 一个块：`kind + runs (+ 列表层级)`。`runs` 恒为 `List.unmodifiable`。
class PasteBlock {
  PasteBlock({required this.kind, required List<PasteRun> runs, this.depth = 0})
    : runs = List<PasteRun>.unmodifiable(runs);

  final BlockKind kind;
  final List<PasteRun> runs;

  /// 仅 [BlockKind.listItem] 有意义；其它块恒为 0。
  final int depth;

  /// 块内纯文本（runs 拼接），测试与 UI 都靠它。
  String get text {
    final buffer = StringBuffer();
    for (final run in runs) {
      buffer.write(run.text);
    }
    return buffer.toString();
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PasteBlock &&
          other.kind == kind &&
          other.depth == depth &&
          _runListEquals(other.runs, runs);

  @override
  int get hashCode => Object.hash(kind, depth, Object.hashAll(runs));

  @override
  String toString() => 'PasteBlock(${kind.name}, depth: $depth, runs: $runs)';
}

/// 诊断报告。全部为计数器/布尔，便于逐字段比对确定性。
class PasteStats {
  const PasteStats({
    this.scannedChars = 0,
    this.droppedAttributes = 0,
    this.removedSubtrees = 0,
    this.droppedHrefs = 0,
    this.depthClipped = 0,
    this.droppedTags = 0,
    this.loneSurrogates = 0,
    this.truncated = false,
  });

  /// 实际单趟扫过的 UTF-16 code unit 数。
  final int scannedChars;

  /// 被白名单丢弃的属性个数（含「解析不出语义」的 style）。
  final int droppedAttributes;

  /// 被连内容一起丢弃的危险子树个数（script/style/iframe/...）。
  final int removedSubtrees;

  /// 非法 href 个数（文字仍保留）。
  final int droppedHrefs;

  /// 因超 [PasteLimits.maxDepth] 而按「丢标签留内容」处理的次数。
  final int depthClipped;

  /// 不在标签白名单、仅丢标签的次数。
  final int droppedTags;

  /// 被丢弃的孤立代理（U+FFFD 的源头）。
  final int loneSurrogates;

  /// 是否因 `maxBlocks` 截断。
  final bool truncated;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PasteStats &&
          other.scannedChars == scannedChars &&
          other.droppedAttributes == droppedAttributes &&
          other.removedSubtrees == removedSubtrees &&
          other.droppedHrefs == droppedHrefs &&
          other.depthClipped == depthClipped &&
          other.droppedTags == droppedTags &&
          other.loneSurrogates == loneSurrogates &&
          other.truncated == truncated;

  @override
  int get hashCode => Object.hash(
    scannedChars,
    droppedAttributes,
    removedSubtrees,
    droppedHrefs,
    depthClipped,
    droppedTags,
    loneSurrogates,
    truncated,
  );

  @override
  String toString() =>
      'PasteStats(scannedChars: $scannedChars, '
      'droppedAttributes: $droppedAttributes, '
      'removedSubtrees: $removedSubtrees, droppedHrefs: $droppedHrefs, '
      'depthClipped: $depthClipped, droppedTags: $droppedTags, '
      'loneSurrogates: $loneSurrogates, truncated: $truncated)';
}

/// 净化结果。
class PasteResult {
  PasteResult({
    required List<PasteBlock> blocks,
    required this.source,
    required this.stats,
  }) : blocks = List<PasteBlock>.unmodifiable(blocks);

  final List<PasteBlock> blocks;
  final PasteSource source;
  final PasteStats stats;

  /// `html` / `plain` / `empty` / `too-large`。
  String get reason => source.reason;

  bool get isEmpty => blocks.isEmpty;

  /// 全部块以 `\n` 连接后的纯文本，便于断言。
  String get text {
    final buffer = StringBuffer();
    for (var i = 0; i < blocks.length; i++) {
      if (i > 0) buffer.write('\n');
      buffer.write(blocks[i].text);
    }
    return buffer.toString();
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PasteResult &&
          other.source == source &&
          other.stats == stats &&
          _blockListEquals(other.blocks, blocks);

  @override
  int get hashCode => Object.hash(source, stats, Object.hashAll(blocks));

  @override
  String toString() =>
      'PasteResult(source: ${source.name}, stats: $stats, blocks: $blocks)';
}

bool _runListEquals(List<PasteRun> a, List<PasteRun> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _blockListEquals(List<PasteBlock> a, List<PasteBlock> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// 2. 公开入口
// ---------------------------------------------------------------------------

/// 纯函数入口：`html` / `plain` 均可为 null；永不抛。
///
/// 选择顺序：`html` 限额内 → 扫描；无可见内容 → `plain`（按 `\n` 切段）；
/// 都空 → 空块列表 + `reason: empty`；超 `maxInputChars` → 空 + `reason: too-large`。
PasteResult sanitizePaste({
  String? html,
  String? plain,
  PasteLimits limits = PasteLimits.defaults,
}) {
  final PasteLimits lim = limits.normalized();

  if (html != null && html.length > lim.maxInputChars) {
    return PasteResult(
      blocks: const <PasteBlock>[],
      source: PasteSource.tooLarge,
      stats: const PasteStats(),
    );
  }

  var blocks = const <PasteBlock>[];
  var stats = const PasteStats();

  if (html != null && html.isNotEmpty) {
    final _HtmlSanitizer sanitizer = _HtmlSanitizer(lim);
    final _HtmlSanitizerResult scanned = sanitizer.run(html);
    blocks = scanned.blocks;
    stats = scanned.stats;
    if (blocks.isNotEmpty) {
      return PasteResult(
        blocks: blocks,
        source: PasteSource.html,
        stats: stats,
      );
    }
  }

  // html 为空 / 无可见文本 → 回落 plain。
  if (plain != null && plain.length > lim.maxInputChars) {
    return PasteResult(
      blocks: const <PasteBlock>[],
      source: PasteSource.tooLarge,
      stats: const PasteStats(),
    );
  }
  if (plain == null || plain.isEmpty) {
    return PasteResult(
      blocks: const <PasteBlock>[],
      source: PasteSource.empty,
      stats: stats,
    );
  }

  final _PlainParseResult parsed = _parsePlain(plain, lim);
  return PasteResult(
    blocks: parsed.blocks,
    source: parsed.blocks.isEmpty ? PasteSource.empty : PasteSource.plain,
    stats: PasteStats(
      scannedChars: parsed.scannedChars,
      truncated: parsed.truncated,
    ),
  );
}

// ---------------------------------------------------------------------------
// 3. 字符级工具
// ---------------------------------------------------------------------------

/// 参与「空白折叠」的字符集合。**刻意不含 U+00A0**：`&nbsp;` 必须保留。
bool _isCollapsible(int cu) =>
    cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D || cu == 0x0C ||
    cu == 0x0B;

bool _isHighSurrogate(int cu) => cu >= 0xD800 && cu <= 0xDBFF;
bool _isLowSurrogate(int cu) => cu >= 0xDC00 && cu <= 0xDFFF;

/// 代理对安全切分：切点落在低代理上就回退一位，绝不产出孤立代理。
String _safeSubstring(String s, int start) {
  var safeStart = start;
  if (safeStart > 0 && safeStart < s.length) {
    final int cu = s.codeUnitAt(safeStart);
    if (_isLowSurrogate(cu) && _isHighSurrogate(s.codeUnitAt(safeStart - 1))) {
      safeStart -= 1;
    }
  }
  if (safeStart <= 0) return s;
  if (safeStart >= s.length) return '';
  return s.substring(safeStart);
}

/// 丢弃孤立代理（UI 上灰 `�` 的唯一来源），成对代理原样保留。
String _stripLoneSurrogates(String s) {
  var needsWork = false;
  for (var i = 0; i < s.length; i++) {
    final int cu = s.codeUnitAt(i);
    if (_isHighSurrogate(cu)) {
      if (i + 1 < s.length && _isLowSurrogate(s.codeUnitAt(i + 1))) {
        i++;
        continue;
      }
      needsWork = true;
      break;
    }
    if (_isLowSurrogate(cu)) {
      needsWork = true;
      break;
    }
  }
  if (!needsWork) return s;

  final StringBuffer out = StringBuffer();
  var i = 0;
  while (i < s.length) {
    final int cu = s.codeUnitAt(i);
    if (_isHighSurrogate(cu)) {
      if (i + 1 < s.length && _isLowSurrogate(s.codeUnitAt(i + 1))) {
        out.writeCharCode(cu);
        out.writeCharCode(s.codeUnitAt(i + 1));
        i += 2;
      } else {
        i++;
      }
      continue;
    }
    if (_isLowSurrogate(cu)) {
      i++;
      continue;
    }
    out.writeCharCode(cu);
    i++;
  }
  return out.toString();
}

bool _hasVisibleText(String s) {
  for (var i = 0; i < s.length; i++) {
    if (!_isCollapsible(s.codeUnitAt(i))) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
// 4. 实体解码（单趟，解一次，绝不二次展开）
// ---------------------------------------------------------------------------

const Map<String, String> _namedEntities = <String, String>{
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': '\u00A0',
};

String _decodeEntities(String input) {
  if (!input.contains('&')) return input;
  final int n = input.length;
  final StringBuffer out = StringBuffer();
  var i = 0;
  while (i < n) {
    final int cu = input.codeUnitAt(i);
    if (cu != 0x26) {
      out.writeCharCode(cu);
      i++;
      continue;
    }
    final int? next = _consumeEntity(input, i, out);
    if (next == null) {
      // 裸 `&` / 未知实体：`&` 原样保留，从下一个字符继续。
      out.writeCharCode(0x26);
      i++;
    } else {
      i = next;
    }
  }
  return out.toString();
}

/// 从 `start`（指向 `&`）尝试解一个实体，成功则写入 [out] 并返回下一个下标。
int? _consumeEntity(String s, int start, StringBuffer out) {
  final int n = s.length;
  // 实体最长 12 字符（`&#x1F600;` 共 9），超过即视为非实体。
  final int limit = start + 12 < n ? start + 12 : n;
  var end = -1;
  for (var k = start + 1; k < limit; k++) {
    if (s.codeUnitAt(k) == 0x3B) {
      end = k;
      break;
    }
  }
  if (end < 0) return null;
  final String body = s.substring(start + 1, end);
  if (body.isEmpty) return null;

  if (body.codeUnitAt(0) == 0x23) {
    // 数字实体 `&#...;` / `&#x...;`
    if (body.length < 2) return null;
    final bool hex =
        body.codeUnitAt(1) == 0x78 || body.codeUnitAt(1) == 0x58;
    final String digits = body.substring(1 + (hex ? 1 : 0));
    if (digits.isEmpty) return null;
    final int? value = int.tryParse(digits, radix: hex ? 16 : 10);
    if (value == null) return null;
    // 拒绝 0、代理区、越界码点：它们只能产出 U+FFFD。
    if (value <= 0 || value > 0x10FFFF) return null;
    if (value >= 0xD800 && value <= 0xDFFF) return null;
    out.writeCharCode(value);
    return end + 1;
  }

  final String? mapped = _namedEntities[body.toLowerCase()];
  if (mapped == null) return null;
  out.write(mapped);
  return end + 1;
}

// ---------------------------------------------------------------------------
// 5. 标签 / 属性 / 值 三级白名单
// ---------------------------------------------------------------------------

const Set<String> _allowedTags = <String>{
  'p',
  'div',
  'span',
  'br',
  'strong',
  'b',
  'em',
  'i',
  'u',
  's',
  'code',
  'pre',
  'a',
  'h1',
  'h2',
  'h3',
  'ul',
  'ol',
  'li',
  'blockquote',
  'hr',
};

/// 危险标签：连内容一起丢，计入 `removedSubtrees`。
const Set<String> _droppedSubtreeTags = <String>{
  'script',
  'style',
  'iframe',
  'object',
  'embed',
  'svg',
  'math',
};

/// HTML void 元素：没有闭合标签，**不能**进"丢子树"的跳过模式。
/// 少这一条，`<embed src="x">后面所有内容` 会被一路吞到 EOF。
const Set<String> _voidTags = <String>{
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

/// 唯一放行的协议（小写比对）。
const Set<String> _allowedSchemes = <String>{'http', 'https', 'mailto'};

/// href 值校验。非法返回 `null`（文字保留）。
///
/// 关键：先剔除 C0 控制字符与 U+0000..U+0020 之间的伪装字符，
/// 再小写比对协议 —— 否则 `java\tscript:` 会绕过协议判定。
String? _sanitizeHref(String raw, PasteLimits limits, _Counter counter) {
  // 属性值先解实体再校验：否则 `&#106;avascript:` 这类编码值会以字面量形式
  // 绕过/扰乱协议判定。解码后仍然走同一套白名单，安全边界不变。
  final String trimmed = _decodeEntities(raw).trim();
  if (trimmed.isEmpty || trimmed.length > limits.maxHrefChars) {
    counter.value++;
    return null;
  }

  final StringBuffer compact = StringBuffer();
  for (var i = 0; i < trimmed.length; i++) {
    final int cu = trimmed.codeUnitAt(i);
    if (cu <= 0x20 || cu == 0x7F) continue;
    compact.writeCharCode(cu);
  }
  final String value = compact.toString();
  if (value.isEmpty) {
    counter.value++;
    return null;
  }

  final String lower = value.toLowerCase();
  final int colon = lower.indexOf(':');
  final int slash = lower.indexOf('/');
  final int hash = lower.indexOf('#');
  var firstPathish = -1;
  for (final int candidate in <int>[slash, hash]) {
    if (candidate >= 0 && (firstPathish < 0 || candidate < firstPathish)) {
      firstPathish = candidate;
    }
  }

  if (colon >= 0 && (firstPathish < 0 || colon < firstPathish)) {
    final String scheme = lower.substring(0, colon);
    if (!_allowedSchemes.contains(scheme)) {
      counter.value++;
      return null;
    }
    // 协议之后必须有内容（`https:` 单独出现视为无意义）。
    if (colon == value.length - 1) {
      counter.value++;
      return null;
    }
  }
  return value;
}

/// 可变计数器（Dart 无引用传递，用小包装跨函数累加统计）。
class _Counter {
  int value = 0;
}

// ---------------------------------------------------------------------------
// 6. 扫描器内部结构
// ---------------------------------------------------------------------------

class _Tag {
  _Tag({
    required this.name,
    required this.closing,
    required this.selfClosing,
    required this.attrs,
    required this.end,
  });

  final String name;
  final bool closing;
  final bool selfClosing;
  final Map<String, String> attrs;

  /// 标签结束后的下一个下标。
  final int end;

  /// 注释 / doctype / 处理指令：`name` 为空，直接跳过。
  factory _Tag.comment(int end) => _Tag(
    name: '',
    closing: false,
    selfClosing: true,
    attrs: const <String, String>{},
    end: end,
  );
}

class _StyleFlags {
  const _StyleFlags(this.bold, this.italic, this.strike);
  final bool bold;
  final bool italic;
  final bool strike;
  bool get isEmpty => !bold && !italic && !strike;
}

class _StyleDelta {
  _StyleDelta(this.name, this.flags);
  final String name;
  final _StyleFlags flags;
}

/// 一个待提交的 run；[sig] 相同则合并，避免 style 抖动炸出上百个 run。
class _RunBuilder {
  _RunBuilder({
    required this.bold,
    required this.italic,
    required this.strike,
    required this.code,
    required this.href,
  });

  final bool bold;
  final bool italic;
  final bool strike;
  final bool code;
  final String? href;
  final StringBuffer text = StringBuffer();

  bool get isEmpty => text.isEmpty;
  String get value => text.toString();

  PasteRun freeze() => PasteRun(
    text: value,
    bold: bold,
    italic: italic,
    strike: strike,
    code: code,
    href: href,
  );
}

class _BlockBuilder {
  _BlockBuilder({required this.kind, required this.depth});

  BlockKind kind;
  final int depth;
  final List<_RunBuilder> runs = <_RunBuilder>[];

  String get text {
    final StringBuffer buffer = StringBuffer();
    for (final _RunBuilder run in runs) {
      buffer.write(run.value);
    }
    return buffer.toString();
  }
}

class _HtmlSanitizerResult {
  const _HtmlSanitizerResult(this.blocks, this.stats);
  final List<PasteBlock> blocks;
  final PasteStats stats;
}

class _PlainParseResult {
  const _PlainParseResult(this.blocks, this.truncated, this.scannedChars);
  final List<PasteBlock> blocks;
  final bool truncated;
  final int scannedChars;
}

// ---------------------------------------------------------------------------
// 7. 单趟扫描器
// ---------------------------------------------------------------------------

class _HtmlSanitizer {
  _HtmlSanitizer(this.limits);

  final PasteLimits limits;

  final List<PasteBlock> _blocks = <PasteBlock>[];
  _BlockBuilder? _block;
  int _blockCount = 0;
  bool _truncated = false;

  int _bold = 0;
  int _italic = 0;
  int _strike = 0;
  int _code = 0;
  final List<String?> _hrefs = <String?>[];
  final List<_StyleDelta> _styles = <_StyleDelta>[];
  final List<String> _lists = <String>[];
  int _quoteDepth = 0;
  int _preDepth = 0;
  int _depth = 0;
  bool _pendingSpace = false;

  int _droppedAttributes = 0;
  int _removedSubtrees = 0;
  int _droppedHrefs = 0;
  int _depthClipped = 0;
  int _droppedTags = 0;
  int _loneSurrogates = 0;

  String? _skipName;
  int _skipDepth = 0;

  _HtmlSanitizerResult run(String source) {
    _scan(source);
    return _HtmlSanitizerResult(
      List<PasteBlock>.unmodifiable(_blocks),
      PasteStats(
        scannedChars: source.length,
        droppedAttributes: _droppedAttributes,
        removedSubtrees: _removedSubtrees,
        droppedHrefs: _droppedHrefs,
        depthClipped: _depthClipped,
        droppedTags: _droppedTags,
        loneSurrogates: _loneSurrogates,
        truncated: _truncated,
      ),
    );
  }

  // -- 主循环：单趟 ---------------------------------------------------------

  void _scan(String s) {
    final int n = s.length;
    var i = 0;
    while (i < n) {
      final int lt = s.indexOf('<', i);
      if (lt < 0) {
        _onText(s.substring(i));
        break;
      }
      if (lt > i) _onText(s.substring(i, lt));
      final _Tag? tag = _readTag(s, lt);
      if (tag == null) {
        // 不是标签（`<` 后面是标点/结尾）：当普通字符消费。
        _onText('<');
        i = lt + 1;
        continue;
      }
      i = tag.end > lt ? tag.end : lt + 1;
      _onTag(tag);
    }
    _flushBlock();
  }

  /// 读取 `<` 起始的一个标签。返回 `null` 表示"这不是标签"。
  _Tag? _readTag(String s, int start) {
    final int n = s.length;
    if (start + 1 >= n) return null;
    final int c1 = s.codeUnitAt(start + 1);

    if (c1 == 0x21) {
      // `<!` → 注释 / doctype / CDATA，整体跳过。
      if (s.startsWith('<!--', start)) {
        final int close = s.indexOf('-->', start + 4);
        return _Tag.comment(close < 0 ? n : close + 3);
      }
      final int close = s.indexOf('>', start + 2);
      return _Tag.comment(close < 0 ? n : close + 1);
    }
    if (c1 == 0x3F) {
      final int close = s.indexOf('>', start + 1);
      return _Tag.comment(close < 0 ? n : close + 1);
    }

    var i = start + 1;
    var closing = false;
    if (c1 == 0x2F) {
      closing = true;
      i++;
    }

    final int nameStart = i;
    while (i < n && _isNameChar(s.codeUnitAt(i))) {
      i++;
    }
    if (i == nameStart) return null;
    final String name = s.substring(nameStart, i).toLowerCase();

    final Map<String, String> attrs = <String, String>{};
    var selfClosing = false;

    while (i < n) {
      while (i < n && _isCollapsible(s.codeUnitAt(i))) {
        i++;
      }
      if (i >= n) break;
      final int cu = s.codeUnitAt(i);
      if (cu == 0x3E) {
        i++;
        break;
      }
      if (cu == 0x2F) {
        if (i + 1 < n && s.codeUnitAt(i + 1) == 0x3E) {
          selfClosing = true;
          i += 2;
          break;
        }
        i++;
        continue;
      }

      final int nameFrom = i;
      while (i < n) {
        final int c = s.codeUnitAt(i);
        if (_isCollapsible(c) || c == 0x3D || c == 0x3E || c == 0x2F) break;
        i++;
      }
      if (i == nameFrom) {
        i++;
        continue;
      }
      final String attrName = s.substring(nameFrom, i).toLowerCase();

      var valueStart = i;
      while (valueStart < n && _isCollapsible(s.codeUnitAt(valueStart))) {
        valueStart++;
      }
      var value = '';
      if (valueStart < n && s.codeUnitAt(valueStart) == 0x3D) {
        var k = valueStart + 1;
        while (k < n && _isCollapsible(s.codeUnitAt(k))) {
          k++;
        }
        if (k < n) {
          final int quote = s.codeUnitAt(k);
          if (quote == 0x22 || quote == 0x27) {
            final int close = s.indexOf(String.fromCharCode(quote), k + 1);
            if (close < 0) {
              // 未闭合引号：吃到结尾，降级不抛。
              value = s.substring(k + 1);
              i = n;
            } else {
              value = s.substring(k + 1, close);
              i = close + 1;
            }
          } else {
            final int from = k;
            while (k < n) {
              final int c = s.codeUnitAt(k);
              if (_isCollapsible(c) || c == 0x3E) break;
              k++;
            }
            value = s.substring(from, k);
            i = k;
          }
        } else {
          i = n;
        }
      }
      // 同名属性只留第一个；属性个数硬上限防病态输入。
      if (!closing && !attrs.containsKey(attrName) && attrs.length < 32) {
        attrs[attrName] = value;
      }
    }

    return _Tag(
      name: name,
      closing: closing,
      selfClosing: selfClosing,
      attrs: attrs,
      end: i,
    );
  }

  static bool _isNameChar(int cu) =>
      (cu >= 0x61 && cu <= 0x7A) ||
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x30 && cu <= 0x39) ||
      cu == 0x2D ||
      cu == 0x5F ||
      cu == 0x3A;

  // -- 标签分发 -------------------------------------------------------------

  void _onTag(_Tag tag) {
    final String name = tag.name;
    if (name.isEmpty) return;

    if (_skipName != null) {
      // 正在丢弃危险子树：只跟踪同名开合深度。
      if (name == _skipName) {
        if (tag.closing) {
          _skipDepth--;
          if (_skipDepth <= 0) {
            _skipName = null;
            _skipDepth = 0;
          }
        } else if (!tag.selfClosing) {
          _skipDepth++;
        }
      }
      return;
    }

    if (_droppedSubtreeTags.contains(name)) {
      _removedSubtrees++;
      final bool opensSubtree =
          !tag.closing && !tag.selfClosing && !_voidTags.contains(name);
      if (opensSubtree) {
        _skipName = name;
        _skipDepth = 1;
      }
      return;
    }

    if (tag.closing) {
      _closeTag(name);
    } else {
      _openTag(name, tag.attrs);
    }
  }

  /// 会开启新块的标签：必须在「应用内联态」**之前**收尾当前块。
  static bool _startsBlock(String name) => switch (name) {
    'p' ||
    'div' ||
    'h1' ||
    'h2' ||
    'h3' ||
    'li' ||
    'blockquote' ||
    'pre' ||
    'ul' ||
    'ol' => true,
    _ => false,
  };

  void _openTag(String name, Map<String, String> attrs) {
    if (!_allowedTags.contains(name)) {
      // 白名单外：丢标签留内容。
      _droppedTags++;
      return;
    }

    // 空元素不参与深度计数（否则 10 万个 `<br>` 会白吃 depthClipped）。
    if (name == 'br') {
      _softBreak();
      return;
    }
    if (name == 'hr') {
      _flushBlock();
      _emitDivider();
      return;
    }

    // 顺序关键：先收尾当前块，**再**应用 style/内联态。
    // 反序会被 `_flushBlock` → `_resetInlineState` 把刚加上的 bold/italic 清零。
    if (_startsBlock(name)) _flushBlock();

    _pushDepth();

    // style 只映射三项语义，永不保留 CSS 原串；`pre` 里不解析。
    if (_preDepth == 0) {
      final _StyleFlags? flags = _parseStyle(attrs);
      if (flags != null) {
        _styles.add(_StyleDelta(name, flags));
        if (flags.bold) _bold++;
        if (flags.italic) _italic++;
        if (flags.strike) _strike++;
      }
    }

    if (name == 'a') {
      final String? raw = attrs['href'];
      final _Counter counter = _Counter();
      _hrefs.add(raw == null ? null : _sanitizeHref(raw, limits, counter));
      _droppedHrefs += counter.value;
    }

    for (final String key in attrs.keys) {
      if (key == 'style') continue;
      if (name == 'a' && key == 'href') continue;
      _droppedAttributes++;
    }

    switch (name) {
      case 'ul':
      case 'ol':
        _lists.add(name);
        return;
      case 'li':
        _beginBlock(BlockKind.listItem, _listDepth());
        return;
      case 'p':
      case 'div':
        _beginBlock(BlockKind.paragraph, 0);
        return;
      case 'h1':
        _beginBlock(BlockKind.heading1, 0);
        return;
      case 'h2':
        _beginBlock(BlockKind.heading2, 0);
        return;
      case 'h3':
        _beginBlock(BlockKind.heading3, 0);
        return;
      case 'blockquote':
        _quoteDepth++;
        _beginBlock(BlockKind.quote, 0);
        return;
      case 'pre':
        _preDepth++;
        _beginBlock(BlockKind.codeBlock, 0);
        return;
      case 'strong':
      case 'b':
        _bold++;
        return;
      case 'em':
      case 'i':
        _italic++;
        return;
      case 's':
        _strike++;
        return;
      case 'code':
        _code++;
        return;
      default:
        // span / u / a：只承载内容。
        return;
    }
  }

  void _closeTag(String name) {
    if (_depth > 0) _depth--;
    _popStyle(name);

    switch (name) {
      case 'a':
        if (_hrefs.isNotEmpty) _hrefs.removeLast();
        return;
      case 'strong':
      case 'b':
        if (_bold > 0) _bold--;
        return;
      case 'em':
      case 'i':
        if (_italic > 0) _italic--;
        return;
      case 's':
        if (_strike > 0) _strike--;
        return;
      case 'code':
        if (_code > 0) _code--;
        return;
      case 'ul':
      case 'ol':
        // 允许"弹到最近的 ul"：少闭合/多闭合都不会让层级变负。
        if (_lists.isNotEmpty) _lists.removeLast();
        return;
      case 'pre':
        _flushBlock();
        if (_preDepth > 0) _preDepth--;
        return;
      case 'blockquote':
        _flushBlock();
        if (_quoteDepth > 0) _quoteDepth--;
        return;
      case 'p':
      case 'div':
      case 'h1':
      case 'h2':
      case 'h3':
      case 'li':
      case 'hr':
      case 'br':
        _flushBlock();
        return;
      default:
        return;
    }
  }

  void _pushDepth() {
    if (_depth >= limits.maxDepth) {
      _depthClipped++;
      return;
    }
    _depth++;
  }

  int _listDepth() {
    final int raw = _lists.length - 1;
    if (raw < 0) return 0;
    return raw > limits.maxListDepth ? limits.maxListDepth : raw;
  }

  // -- style ----------------------------------------------------------------

  _StyleFlags? _parseStyle(Map<String, String> attrs) {
    final String? raw = attrs['style'];
    if (raw == null) return null;
    if (raw.length > limits.maxStyleChars) {
      _droppedAttributes++;
      return null;
    }
    var bold = false;
    var italic = false;
    var strike = false;
    var used = false;

    for (final String declaration in raw.split(';')) {
      final int colon = declaration.indexOf(':');
      if (colon < 0) continue; // 无冒号：忽略该声明，不抛。
      final String prop = declaration.substring(0, colon).trim().toLowerCase();
      final String value = declaration
          .substring(colon + 1)
          .trim()
          .toLowerCase();
      switch (prop) {
        case 'font-weight':
          if (value == 'bold' || value == 'bolder') {
            bold = true;
            used = true;
          } else {
            final int? weight = int.tryParse(value);
            if (weight != null && weight >= 600) {
              bold = true;
              used = true;
            }
          }
          break;
        case 'font-style':
          if (value.contains('italic') || value.contains('oblique')) {
            italic = true;
            used = true;
          }
          break;
        case 'text-decoration':
        case 'text-decoration-line':
          if (value.contains('line-through')) {
            strike = true;
            used = true;
          }
          break;
        default:
          break;
      }
    }

    if (!used) {
      // style 存在但没有任何可映射语义：按"被丢弃的属性"计数。
      _droppedAttributes++;
      return null;
    }
    return _StyleFlags(bold, italic, strike);
  }

  void _popStyle(String name) {
    if (_styles.isEmpty) return;
    final _StyleDelta top = _styles.last;
    if (top.name != name) return;
    _styles.removeLast();
    if (top.flags.bold && _bold > 0) _bold--;
    if (top.flags.italic && _italic > 0) _italic--;
    if (top.flags.strike && _strike > 0) _strike--;
  }

  // -- 文本 ----------------------------------------------------------------

  void _onText(String raw) {
    if (raw.isEmpty) return;
    if (_skipName != null) return;
    final String decoded = _decodeEntities(raw);
    if (_preDepth > 0) {
      _appendRaw(decoded);
    } else {
      _appendCollapsed(decoded);
    }
  }

  /// `pre` 内：保留原空格与换行，只做代理对清理。
  void _appendRaw(String text) {
    if (text.isEmpty) return;
    final String clean = _stripLoneSurrogates(text);
    if (clean.length != text.length) _loneSurrogates++;
    if (clean.isEmpty) return;
    _pushText(clean);
  }

  /// 常规文本：实体解一次 → 空白折叠 → 代理对清理。
  ///
  /// 折叠必须同时看"本 token 已写的字符"和"块内已提交的字符"：
  /// 只看后者会把 `<p>a   b</p>` 折成 `ab`（首个 token 内块还是空的）。
  void _appendCollapsed(String decoded) {
    if (decoded.isEmpty) return;
    final StringBuffer buffer = StringBuffer();
    var pendingSpace = _pendingSpace;
    var lastWritten = -1;
    var i = 0;
    while (i < decoded.length) {
      final int cu = decoded.codeUnitAt(i);
      if (_isCollapsible(cu)) {
        pendingSpace = true;
        i++;
        continue;
      }
      if (pendingSpace) {
        final bool needSpace = lastWritten >= 0
            ? (lastWritten != 0x20 && lastWritten != 0x0A && lastWritten != 0x09)
            : !_endsWithSpaceOrBreak();
        if (needSpace) {
          buffer.writeCharCode(0x20);
          lastWritten = 0x20;
        }
        pendingSpace = false;
      }
      if (_isHighSurrogate(cu)) {
        if (i + 1 < decoded.length && _isLowSurrogate(decoded.codeUnitAt(i + 1))) {
          buffer.writeCharCode(cu);
          buffer.writeCharCode(decoded.codeUnitAt(i + 1));
          lastWritten = decoded.codeUnitAt(i + 1);
          i += 2;
        } else {
          _loneSurrogates++;
          i++;
        }
        continue;
      }
      if (_isLowSurrogate(cu)) {
        _loneSurrogates++;
        i++;
        continue;
      }
      buffer.writeCharCode(cu);
      lastWritten = cu;
      i++;
    }
    _pendingSpace = pendingSpace;
    if (buffer.isNotEmpty) _pushText(buffer.toString());
  }

  void _softBreak() {
    _ensureBlock();
    _pendingSpace = false;
    _pushText('\n');
  }

  bool _endsWithSpaceOrBreak() {
    final _BlockBuilder? block = _block;
    if (block == null) return true; // 块首：吞掉前导空格
    for (var i = block.runs.length - 1; i >= 0; i--) {
      final String value = block.runs[i].value;
      if (value.isEmpty) continue;
      final int cu = value.codeUnitAt(value.length - 1);
      return cu == 0x20 || cu == 0x0A || cu == 0x09;
    }
    return true; // 块内尚无字符：吞掉前导空格
  }

  void _pushText(String text) {
    if (text.isEmpty) return;
    final _BlockBuilder block = _ensureBlock();
    final bool bold = _bold > 0;
    final bool italic = _italic > 0;
    final bool strike = _strike > 0;
    final bool code = _code > 0 || _preDepth > 0;
    final String? href = _hrefs.isEmpty ? null : _hrefs.last;

    if (block.runs.isNotEmpty) {
      final _RunBuilder last = block.runs.last;
      if (last.bold == bold &&
          last.italic == italic &&
          last.strike == strike &&
          last.code == code &&
          last.href == href) {
        last.text.write(text);
        return;
      }
      if (block.runs.length >= limits.maxRunsPerBlock) {
        // 硬兜底：run 数到顶后只并入最后一段，绝不丢字。
        last.text.write(text);
        return;
      }
    }
    block.runs.add(
      _RunBuilder(
        bold: bold,
        italic: italic,
        strike: strike,
        code: code,
        href: href,
      )..text.write(text),
    );
  }

  // -- 块 ------------------------------------------------------------------

  _BlockBuilder _ensureBlock() {
    final _BlockBuilder? existing = _block;
    if (existing != null) return existing;
    final BlockKind kind = _preDepth > 0
        ? BlockKind.codeBlock
        : (_quoteDepth > 0 ? BlockKind.quote : BlockKind.paragraph);
    final _BlockBuilder created = _BlockBuilder(kind: kind, depth: 0);
    _block = created;
    return created;
  }

  /// 开启新块。调用前当前块必须已收尾（[_openTag] 里先 flush 过），
  /// 因此这里**不再** flush，避免把刚应用的内联态清掉。
  void _beginBlock(BlockKind kind, int depth) {
    var resolved = kind;
    if (_preDepth > 0) {
      resolved = BlockKind.codeBlock;
    } else if (resolved == BlockKind.paragraph && _quoteDepth > 0) {
      resolved = BlockKind.quote;
    }
    _block = _BlockBuilder(kind: resolved, depth: depth);
  }

  void _flushBlock() {
    final _BlockBuilder? block = _block;
    _block = null;
    _resetInlineState();
    if (block == null) return;

    List<PasteRun> runs = _freezeRuns(block.runs);
    if (block.kind == BlockKind.codeBlock) {
      runs = _stripOneLeadingNewline(runs);
    } else {
      runs = _trimRuns(runs);
    }
    if (runs.isEmpty) return;

    final StringBuffer joined = StringBuffer();
    for (final PasteRun run in runs) {
      joined.write(run.text);
    }
    if (!_hasVisibleText(joined.toString())) return;

    if (_blockCount >= limits.maxBlocks) {
      _truncated = true;
      return;
    }
    _blockCount++;
    _blocks.add(PasteBlock(kind: block.kind, runs: runs, depth: block.depth));
  }

  void _emitDivider() {
    if (_blockCount >= limits.maxBlocks) {
      _truncated = true;
      return;
    }
    _blockCount++;
    _blocks.add(PasteBlock(kind: BlockKind.divider, runs: const <PasteRun>[]));
  }

  List<PasteRun> _freezeRuns(List<_RunBuilder> builders) {
    final List<PasteRun> frozen = <PasteRun>[];
    for (final _RunBuilder builder in builders) {
      if (builder.isEmpty) continue;
      frozen.add(builder.freeze());
    }
    return frozen;
  }

  List<PasteRun> _stripOneLeadingNewline(List<PasteRun> runs) {
    if (runs.isEmpty) return runs;
    final String first = runs.first.text;
    var cut = 0;
    if (first.startsWith('\r\n')) {
      cut = 2;
    } else if (first.startsWith('\n')) {
      cut = 1;
    }
    if (cut == 0) return runs;
    final List<PasteRun> out = <PasteRun>[...runs];
    final String rest = _safeSubstring(first, cut);
    if (rest.isEmpty) {
      out.removeAt(0);
    } else {
      out[0] = out[0].copyWith(text: rest);
    }
    return out;
  }

  /// 块级收尾：删行首/行尾空白。**不动 U+00A0**（`&nbsp;` 保留）。
  List<PasteRun> _trimRuns(List<PasteRun> runs) {
    final List<PasteRun> work = <PasteRun>[...runs];

    var head = 0;
    while (head < work.length) {
      final String text = work[head].text;
      var k = 0;
      while (k < text.length && _isCollapsible(text.codeUnitAt(k))) {
        k++;
      }
      if (k == 0) break;
      if (k >= text.length) {
        work[head] = work[head].copyWith(text: '');
        head++;
        continue;
      }
      work[head] = work[head].copyWith(text: _safeSubstring(text, k));
      break;
    }

    var tail = work.length - 1;
    while (tail >= head) {
      final String text = work[tail].text;
      var e = text.length;
      while (e > 0 && _isCollapsible(text.codeUnitAt(e - 1))) {
        e--;
      }
      if (e == text.length) break;
      if (e == 0) {
        work[tail] = work[tail].copyWith(text: '');
        tail--;
        continue;
      }
      work[tail] = work[tail].copyWith(text: text.substring(0, e));
      break;
    }

    final List<PasteRun> out = <PasteRun>[];
    for (final PasteRun run in work) {
      if (run.text.isEmpty) continue;
      out.add(run);
    }
    return out;
  }

  void _resetInlineState() {
    _bold = 0;
    _italic = 0;
    _strike = 0;
    _code = 0;
    _hrefs.clear();
    _styles.clear();
    _pendingSpace = false;
    // 注意：不清 `_depth`。嵌套深度是元素级的，跨块必须连续计数，
    // 否则 `<div><div><div>…` 这种纯块级深嵌套永远触发不到 maxDepth。
  }
}

// ---------------------------------------------------------------------------
// 8. text/plain 回落
// ---------------------------------------------------------------------------

_PlainParseResult _parsePlain(String plain, PasteLimits limits) {
  final List<PasteBlock> blocks = <PasteBlock>[];
  var truncated = false;
  var start = 0;
  final int n = plain.length;

  while (start <= n) {
    var end = plain.indexOf('\n', start);
    if (end < 0) end = n;
    var line = plain.substring(start, end);
    if (line.endsWith('\r')) {
      line = line.substring(0, line.length - 1);
    }
    final String clean = _stripLoneSurrogates(line);
    if (_hasVisibleText(clean)) {
      if (blocks.length >= limits.maxBlocks) {
        truncated = true;
        break;
      }
      blocks.add(
        PasteBlock(
          kind: BlockKind.paragraph,
          runs: <PasteRun>[PasteRun(text: clean)],
        ),
      );
    }
    if (end >= n) break;
    start = end + 1;
  }

  return _PlainParseResult(blocks, truncated, n);
}
