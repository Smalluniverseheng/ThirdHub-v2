// file: lib/core/history/undo_stack.dart

import 'dart:collection';

/// 文本快照：文本 + 光标选区。offset 用 UTF-16 下标（与 Flutter 的 TextEditingValue 一致）。
class TextSnapshot {
  const TextSnapshot(this.text, this.selectionStart, this.selectionEnd);

  final String text;
  final int selectionStart;
  final int selectionEnd;

  /// 选区合法性：非负、有序、且 [selectionEnd] 不超过 UTF-16 长度。
  /// 注意 `String.length` 本身就是 UTF-16 code unit 数，代理对算 2，与 Flutter 一致。
  bool get isValid =>
      selectionStart >= 0 &&
      selectionEnd >= 0 &&
      selectionStart <= selectionEnd &&
      selectionEnd <= text.length;

  /// 文本与选区完全一致（用于 noop 判定）。
  bool sameValueAs(TextSnapshot other) =>
      text == other.text &&
      selectionStart == other.selectionStart &&
      selectionEnd == other.selectionEnd;

  @override
  bool operator ==(Object other) =>
      other is TextSnapshot && sameValueAs(other);

  @override
  int get hashCode => Object.hash(text, selectionStart, selectionEnd);

  @override
  String toString() => 'TextSnapshot("$text", $selectionStart..$selectionEnd)';
}

/// 变更来源。合并策略按来源区分，不同来源永不合并。
enum EditSource { typing, deletion, paste, imeCommit, programmatic, clear }

/// 一次变更请求。
class EditOp {
  const EditOp({
    required this.before,
    required this.after,
    required this.source,
    required this.nowMs,
    this.composing = false, // 这次变更发生时 IME 是否处于组合态
  });

  final TextSnapshot before;
  final TextSnapshot after;
  final EditSource source;
  final int nowMs;
  final bool composing;
}

/// 一次记录的结果，告诉调用方"这次是新开一步还是并入上一步"。
class RecordResult {
  const RecordResult({
    required this.accepted, // 是否被接受进栈
    required this.merged, // true = 并入上一步（撤销栈深度不变）
    required this.reason, // 'new-step' | 'merged' | 'skipped-composing' | 'skipped-noop' | 'bad-input'
    required this.depth, // 当前撤销栈深度（步数）
  });

  final bool accepted;
  final bool merged;
  final String reason;
  final int depth;

  @override
  String toString() =>
      'RecordResult(accepted: $accepted, merged: $merged, reason: $reason, depth: $depth)';
}

/// 撤销/重做的结果。
class TravelResult {
  const TravelResult({
    required this.ok,
    required this.snapshot, // ok=false 时返回入参快照原样
    required this.reason, // 'ok' | 'empty' | 'bad-input'
    required this.depth, // 走完之后撤销栈深度
    required this.redoDepth,
  });

  final bool ok;
  final TextSnapshot snapshot;
  final String reason;
  final int depth;
  final int redoDepth;

  @override
  String toString() =>
      'TravelResult(ok: $ok, reason: $reason, depth: $depth, redoDepth: $redoDepth, $snapshot)';
}

/// 内部事务单元：一步 = 一个 before/after 对。
/// [lastMs] 是"并入该步的最后一次变更"的时间戳，用于合并窗口判定。
class _Step {
  _Step({
    required this.before,
    required this.after,
    required this.source,
    required this.lastMs,
  });

  final TextSnapshot before; // 合并时永不改写：这一步的起点
  TextSnapshot after; // 合并时更新为最新 after
  final EditSource source;
  int lastMs;
}

class UndoStack {
  UndoStack({
    int maxSteps = 100,
    int coalesceWindowMs = 800,
  })  :
        // 规则 6：<=0 一律夹成 1，不能退化成"不记录"。
        maxSteps = maxSteps <= 0 ? 1 : maxSteps,
        // 负窗口没有物理意义，夹成 0（仅同一毫秒内可合并）。
        coalesceWindowMs = coalesceWindowMs < 0 ? 0 : coalesceWindowMs;

  final int maxSteps;
  final int coalesceWindowMs;

  final ListQueue<_Step> _undo = ListQueue<_Step>();
  final ListQueue<_Step> _redo = ListQueue<_Step>();
  int _evictedSteps = 0;
  int _acceptedSteps = 0;

  /// 记录一次变更。
  RecordResult record(EditOp op) {
    // 规则 9：先验数据，脏入参不抛异常、不动栈。
    if (!op.before.isValid || !op.after.isValid || op.nowMs < 0) {
      return RecordResult(
        accepted: false,
        merged: false,
        reason: 'bad-input',
        depth: undoDepth,
      );
    }

    // 规则 1：组合态闸门。IME 中间态不是用户的一步。
    if (op.composing) {
      return RecordResult(
        accepted: false,
        merged: false,
        reason: 'skipped-composing',
        depth: undoDepth,
      );
    }

    // 规则 2：文本与选区都没变 → 不是一步。
    if (op.before.sameValueAs(op.after)) {
      return RecordResult(
        accepted: false,
        merged: false,
        reason: 'skipped-noop',
        depth: undoDepth,
      );
    }

    // 规则 3/4：四条同时成立才合并。
    if (_canMerge(op)) {
      final step = _undo.last;
      // 上一步的 before 保留，after 前移；深度不变。
      step.after = op.after;
      step.lastMs = op.nowMs;
      // 规则 5：并入了新内容，历史已被改写，redo 必须整体作废。
      _redo.clear();
      return RecordResult(
        accepted: true,
        merged: true,
        reason: 'merged',
        depth: undoDepth,
      );
    }

    // 新开一步。
    _undo.addLast(_Step(
      before: op.before,
      after: op.after,
      source: op.source,
      lastMs: op.nowMs,
    ));
    _acceptedSteps++;
    // 规则 5：新编辑让 redo 分支整体失效。
    _redo.clear();
    // 规则 6：按"步"淘汰最旧的一步，而不是删半个快照。
    while (_undo.length > maxSteps) {
      _undo.removeFirst();
      _evictedSteps++;
    }
    return RecordResult(
      accepted: true,
      merged: false,
      reason: 'new-step',
      depth: undoDepth,
    );
  }

  bool _canMerge(EditOp op) {
    if (_undo.isEmpty) {
      return false;
    }
    final step = _undo.last;
    // 来源相同
    if (op.source != step.source) {
      return false;
    }
    // 且来源只能是 typing / deletion
    if (op.source != EditSource.typing && op.source != EditSource.deletion) {
      return false;
    }
    // 距上一步变化在窗口内（闭区间）。时间倒流视为不可合并。
    final delta = op.nowMs - step.lastMs;
    if (delta < 0 || delta > coalesceWindowMs) {
      return false;
    }
    // 文本连续：本次 before 就是上一步的 after（中间没被程序改过）。
    if (op.before.text != step.after.text) {
      return false;
    }
    return true;
  }

  /// 撤销一步。栈空 → ok=false / reason='empty'，snapshot 返回入参原样。
  TravelResult undo(TextSnapshot current) {
    if (!current.isValid) {
      return TravelResult(
        ok: false,
        snapshot: current,
        reason: 'bad-input',
        depth: undoDepth,
        redoDepth: redoDepth,
      );
    }
    if (_undo.isEmpty) {
      return TravelResult(
        ok: false,
        snapshot: current,
        reason: 'empty',
        depth: undoDepth,
        redoDepth: redoDepth,
      );
    }
    // 规则 7：返回该步的 before，并把该步推入 redo。
    final step = _undo.removeLast();
    _redo.addLast(step);
    return TravelResult(
      ok: true,
      snapshot: step.before,
      reason: 'ok',
      depth: undoDepth,
      redoDepth: redoDepth,
    );
  }

  /// 重做一步。
  TravelResult redo(TextSnapshot current) {
    if (!current.isValid) {
      return TravelResult(
        ok: false,
        snapshot: current,
        reason: 'bad-input',
        depth: undoDepth,
        redoDepth: redoDepth,
      );
    }
    if (_redo.isEmpty) {
      return TravelResult(
        ok: false,
        snapshot: current,
        reason: 'empty',
        depth: undoDepth,
        redoDepth: redoDepth,
      );
    }
    final step = _redo.removeLast();
    // 回填不做淘汰：这一步本来就在容量内。
    _undo.addLast(step);
    return TravelResult(
      ok: true,
      snapshot: step.after,
      reason: 'ok',
      depth: undoDepth,
      redoDepth: redoDepth,
    );
  }

  /// 清空两侧栈（例如换文档）。
  /// 规则 8：只清两侧栈，累计观测值（[evictedSteps]/[acceptedSteps]）不清零。
  void clear() {
    _undo.clear();
    _redo.clear();
  }

  int get undoDepth => _undo.length;

  int get redoDepth => _redo.length;

  bool get canUndo => _undo.isNotEmpty;

  bool get canRedo => _redo.isNotEmpty;

  /// 被容量淘汰掉的步数（累计），用于观测"栈顶不住"。
  int get evictedSteps => _evictedSteps;

  /// 累计被接受（成功开步）的次数，用于校验
  /// 「clear 之前且 redo 为空」时的恒等式
  /// `undoDepth + evictedSteps == acceptedSteps`。
  int get acceptedSteps => _acceptedSteps;
}
