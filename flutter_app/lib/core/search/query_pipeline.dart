// file: lib/core/search/query_pipeline.dart

// 搜索输入管线：防抖 + 最小长度 + composing 抑制 + 去重 + 代际判定。
// 纯 Dart，不 import flutter；时间通过 NowFn 注入，测试推进假时钟即可。

/// 注入的当前时间函数，返回毫秒时间戳。
typedef NowFn = int Function();

/// 搜索输入管线。
///
/// 规则（与单测一一对应）：
/// - 防抖：停止输入 [debounceMs] 后 [pollDue] 才返回待发查询；期间任何有效输入重置计时。
/// - 最小长度：[text.length] < [minChars] 时视为空查询，`pollDue()` 返回 null，
///   并 `generation+1` 清空上一批结果标记（让在途结果被 [accept] 拒绝）。
/// - composing：`composing == true` 时一律不触发，且不重置已有计时到未来
///   （避免拼音上屏后又多等一个防抖窗）。
/// - 去重：与上一次**已发出**的查询串相同则不再发（`pollDue()` 返回 null）。
/// - 代际：每次真正发出 `++_gen`；[accept] 只在 `gen == _gen`、未 dispose、
///   且该 gen 未被 [complete] 时为 true。
class QueryPipeline {
  QueryPipeline({
    required NowFn now,
    this.debounceMs = 320,
    this.minChars = 1,
  }) : _now = now;

  final NowFn _now;
  final int debounceMs;
  final int minChars;

  int _gen = 0;
  String? _pending;
  int _dueAt = 0;
  String? _lastSent;
  int? _completedGen;
  bool _disposed = false;

  /// 当前代际；每次真正发出查询时自增。
  int get generation => _gen;

  /// 输入用户每次输入后的完整查询串。
  void onInput(String text, {bool composing = false}) {
    if (_disposed) return;
    // composing：不触发、不重置计时（不把 _dueAt 推到未来）。
    if (composing) return;

    // 最小长度：清空待发 + generation+1 作废旧结果；同时清空去重基线。
    if (text.length < minChars) {
      _pending = null;
      _lastSent = null;
      _gen++;
      return;
    }

    // 去重：与上一次已发出的查询相同则取消待发，不再发。
    if (text == _lastSent) {
      _pending = null;
      return;
    }

    _pending = text;
    _dueAt = _now() + debounceMs;
  }

  /// 若防抖到期则返回待发查询并自增代际，否则返回 null。
  String? pollDue() {
    if (_disposed) return null;
    final pending = _pending;
    if (pending == null) return null;
    if (_now() < _dueAt) return null;
    _pending = null;
    _lastSent = pending;
    _gen++;
    return pending;
  }

  /// 结果到达时判定是否接纳：仅当代际匹配、未 dispose、且未 complete 过才为 true。
  bool accept(int gen) {
    if (_disposed) return false;
    if (gen != _gen) return false;
    if (_completedGen == gen) return false;
    return true;
  }

  /// 标记该代际的结果已处理，避免重复接纳。
  void complete(int gen) {
    if (_disposed) return;
    _completedGen = gen;
  }

  /// 释放管线；重复调用幂等。
  void dispose() {
    _disposed = true;
    _pending = null;
  }
}
