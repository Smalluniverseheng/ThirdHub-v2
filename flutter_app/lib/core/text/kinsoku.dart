// file: lib/core/text/kinsoku.dart

/// 避头尾（禁则）规则。
///
/// 纯静态、无状态，仅依赖 `dart:core`。
/// 所有偏移量均为 **UTF-16 code unit** 下标，语义为「断点位置」：
/// 断点 `offset` 表示「把 `text[0, offset)` 留在上一行，`text[offset, len)` 开始新行」。
class Kinsoku {
  const Kinsoku._();

  /// 不允许出现在行**首**的字符（句读、闭括号、闭引号、省略号、破折号后半、单位符号）。
  static const String noLineStart = '，。、；：？！）】｝〉》」』”’…—～%';

  /// 不允许出现在行**尾**的字符（开括号、开引号、货币符号）。
  static const String noLineEnd = '（【｛〈《「『“‘';

  /// 是否禁止在 [offset] 处断行。
  ///
  /// 判据同时看断点两侧：前一个字符属 [noLineEnd]，或后一个字符属 [noLineStart]。
  /// 首尾（`0` 与 `text.length`）不是断点，恒返回 `false`。
  /// 断点落在代理对中间（即 `text[offset]` 是低代理）同样视为禁止，
  /// 保证调用方永远切不开一个 emoji。
  static bool isForbiddenBreak(String text, int offset) {
    if (offset <= 0 || offset >= text.length) {
      return false;
    }
    if (_splitsSurrogatePair(text, offset)) {
      return true;
    }
    return noLineEnd.contains(text[offset - 1]) ||
        noLineStart.contains(text[offset]);
  }

  /// 是否为可断的软位置（首尾返回 `false`）。
  static bool isSoftBreak(String text, int offset) {
    if (offset <= 0 || offset >= text.length) {
      return false;
    }
    return !isForbiddenBreak(text, offset);
  }

  /// 是否为 UTF-16 高代理（代理对的前半）。
  static bool isHighSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  /// 是否为 UTF-16 低代理（代理对的后半）。
  static bool isLowSurrogate(int codeUnit) =>
      codeUnit >= 0xDC00 && codeUnit <= 0xDFFF;

  /// [offset] 是否把一对代理切成两半。
  static bool _splitsSurrogatePair(String text, int offset) {
    return isLowSurrogate(text.codeUnitAt(offset)) &&
        isHighSurrogate(text.codeUnitAt(offset - 1));
  }
}
