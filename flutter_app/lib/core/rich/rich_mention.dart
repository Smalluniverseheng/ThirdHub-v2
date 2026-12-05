// file: lib/core/rich/rich_mention.dart

/// 文本内链切分与命中求解：URL / 邮箱 / @提及 / #话题。
///
/// 单趟从左到右扫描，优先级固定 url > email > user > tag；
/// 高优先级先占领区间，低优先级候选与已占用区间重叠时整条丢弃。
/// 所有 start/end 均为 UTF-16 下标，切点由整字符判定产生，代理对安全。

enum MentionKind { url, email, user, tag }

class MentionSpan {
  const MentionSpan({
    required this.start,
    required this.end,
    required this.kind,
    required this.text,
  });

  /// UTF-16 起始下标（闭）。
  final int start;

  /// UTF-16 结束下标（开）。
  final int end;

  final MentionKind kind;

  /// 恒等于原文.substring(start, end)。
  final String text;

  /// 可点目标：url/email 原样，user 去掉 '@'，tag 去掉 '#'。
  String get target {
    switch (kind) {
      case MentionKind.url:
      case MentionKind.email:
        return text;
      case MentionKind.user:
      case MentionKind.tag:
        return text.substring(1);
    }
  }

  @override
  String toString() => 'MentionSpan($start, $end, $kind, "$text")';
}

class MentionScanner {
  const MentionScanner({
    this.maxNameLength = 30,
    this.maxTagLength = 50,
  });

  /// @提及 名字最大长度，<= 0 时回落 30。
  final int maxNameLength;

  /// #话题 最大长度，<= 0 时回落 50。
  final int maxTagLength;

  /// URL：仅 http://、https://、www. 三种开头（大小写不敏感）。
  /// body 限定可打印 ASCII（\x21-\x7e），天然排除空白、CJK 与 emoji，
  /// 从而保证 "https://x.com/a。真的" 这类句子里中文不混入链接。
  static final RegExp _urlRe = RegExp(
    r'(?:https?://|www\.)[\x21-\x7e]+',
    caseSensitive: false,
  );

  /// email：local@domain.tld，tld 至少 2 位字母。
  static final RegExp _emailRe = RegExp(
    r'[A-Za-z0-9._%+-]+@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}',
  );

  static final RegExp _spaceRe = RegExp(r'\s');
  static final RegExp _nameCharRe = RegExp(r'[A-Za-z0-9_\-\u4e00-\u9fa5]');

  /// 中文标点集合：用于 @/# 的「前字符边界」判定与 tag 终止、URL 尾剥。
  static const Set<String> _cjkPunct = {
    '。',
    '、',
    '，',
    '；',
    '：',
    '！',
    '？',
    '（',
    '）',
    '【',
    '】',
    '《',
    '》',
    '「',
    '」',
    '『',
    '』',
    '“',
    '”',
    '‘',
    '’',
    '—',
  };

  /// URL 尾部需要循环剥掉的 ASCII 标点。
  static const Set<String> _urlTailPunct = {
    '.',
    ',',
    ';',
    ':',
    '!',
    '?',
    ')',
    ']',
    '}',
    '>',
    '"',
    "'",
  };

  /// 单趟扫描，返回按 start 升序、同 start 按 end 降序、互不重叠的 span。
  /// 空串返回空列表；任何输入都不抛异常。
  List<MentionSpan> scan(String text) {
    if (text.isEmpty) return const <MentionSpan>[];
    final int maxName = maxNameLength > 0 ? maxNameLength : 30;
    final int maxTag = maxTagLength > 0 ? maxTagLength : 50;
    final List<MentionSpan> spans = <MentionSpan>[];
    final int len = text.length;
    int i = 0;
    while (i < len) {
      // 优先级 url > email > user > tag；命中后整段跳过，
      // 低优先级候选自然无法与已占用区间重叠（重叠丢弃后者）。
      final MentionSpan? url = _matchUrl(text, i);
      if (url != null) {
        spans.add(url);
        i = url.end;
        continue;
      }
      final MentionSpan? email = _matchEmail(text, i);
      if (email != null) {
        spans.add(email);
        i = email.end;
        continue;
      }
      final MentionSpan? user = _matchUser(text, i, maxName);
      if (user != null) {
        spans.add(user);
        i = user.end;
        continue;
      }
      final MentionSpan? tag = _matchTag(text, i, maxTag);
      if (tag != null) {
        spans.add(tag);
        i = tag.end;
        continue;
      }
      // 按整字符推进，保证代理对安全。
      i += _charLengthAt(text, i);
    }
    // 写死排序保证确定性：start 升序，同 start 按 end 降序。
    spans.sort((a, b) {
      if (a.start != b.start) return a.start - b.start;
      return b.end - a.end;
    });
    return spans;
  }

  /// 按 UTF-16 偏移反查：start <= offset < end 命中。
  /// 越界或落在普通文本返回 null；同一 offset 命中多个时取 end 最大者。
  MentionSpan? at(String text, int offset) {
    if (text.isEmpty || offset < 0 || offset >= text.length) return null;
    MentionSpan? best;
    for (final MentionSpan span in scan(text)) {
      if (span.start <= offset && offset < span.end) {
        if (best == null || span.end > best.end) best = span;
      }
    }
    return best;
  }

  // ---------------------------------------------------------------------------

  MentionSpan? _matchUrl(String text, int i) {
    final Match? m = _urlRe.matchAsPrefix(text, i);
    if (m == null) return null;
    int end = m.end;
    // 循环剥尾部标点：ASCII 标点 + 中文标点。
    // 尾字符均为单 code unit（CJK 标点在 BMP），低代理位不在集合内，
    // 因此剥点不会落在代理对中间。
    while (end > m.start) {
      final String tail = text.substring(end - 1, end);
      if (_urlTailPunct.contains(tail) || _cjkPunct.contains(tail)) {
        end--;
      } else {
        break;
      }
    }
    // 剥完长度为 0 则整条丢弃。
    if (end == m.start) return null;
    return MentionSpan(
      start: m.start,
      end: end,
      kind: MentionKind.url,
      text: text.substring(m.start, end),
    );
  }

  MentionSpan? _matchEmail(String text, int i) {
    final Match? m = _emailRe.matchAsPrefix(text, i);
    if (m == null) return null;
    return MentionSpan(
      start: m.start,
      end: m.end,
      kind: MentionKind.email,
      text: text.substring(m.start, m.end),
    );
  }

  MentionSpan? _matchUser(String text, int i, int maxName) {
    if (text.codeUnitAt(i) != 0x40) return null; // '@'
    if (!_isBoundaryBefore(text, i)) return null;
    int j = i + 1;
    int count = 0;
    while (j < text.length && count < maxName) {
      final int charLen = _charLengthAt(text, j);
      final String ch = text.substring(j, j + charLen);
      if (!_nameCharRe.hasMatch(ch)) break; // 遇到其它字符立即结束
      j += charLen;
      count++;
    }
    if (count == 0) return null; // '@' 后一个字符不合法 → 不生成 span
    return MentionSpan(
      start: i,
      end: j,
      kind: MentionKind.user,
      text: text.substring(i, j),
    );
  }

  MentionSpan? _matchTag(String text, int i, int maxTag) {
    if (text.codeUnitAt(i) != 0x23) return null; // '#'
    if (!_isBoundaryBefore(text, i)) return null;
    int j = i + 1;
    int count = 0;
    while (j < text.length && count < maxTag) {
      final int charLen = _charLengthAt(text, j);
      final String ch = text.substring(j, j + charLen);
      // 终止条件：空白 / '#' / 中文标点。
      if (_spaceRe.hasMatch(ch) || ch == '#' || _cjkPunct.contains(ch)) {
        break;
      }
      j += charLen;
      count++;
    }
    if (count == 0) return null;
    return MentionSpan(
      start: i,
      end: j,
      kind: MentionKind.tag,
      text: text.substring(i, j),
    );
  }

  /// 前字符是否为「行首 / 空白 / 中文标点」之一（代理对安全）。
  bool _isBoundaryBefore(String text, int i) {
    if (i == 0) return true;
    int start = i - 1;
    final int cu = text.codeUnitAt(i - 1);
    if (cu >= 0xDC00 && cu <= 0xDFFF && i >= 2) {
      start = i - 2; // 前一个是低代理位 → 整字符占两个 unit
    }
    final String prev = text.substring(start, i);
    return _spaceRe.hasMatch(prev) || _cjkPunct.contains(prev);
  }

  /// 位置 i 处整字符占用的 UTF-16 unit 数（1 或 2）。
  static int _charLengthAt(String text, int i) {
    final int cu = text.codeUnitAt(i);
    if (cu >= 0xD800 && cu <= 0xDBFF && i + 1 < text.length) {
      final int next = text.codeUnitAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) return 2;
    }
    return 1;
  }
}
