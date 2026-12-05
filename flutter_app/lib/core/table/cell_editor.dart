// file: lib/core/table/cell_editor.dart
//
// TH-129 · 单元格就地编辑的状态机 + 提交时序求解器。
//
// 硬约束：纯 Dart（不 import Flutter、不 import dart:io、不读时钟），
// 任何入口对任何脏入参都不抛异常，只走降级分支并记账。

/// 规范化函数：只参与「判等 / 去重」，不改变最终提交的原文。
typedef CellEditorNormalizer = String Function(String text);

/// 编辑器四态。
/// - [idle] 未进入编辑；
/// - [editing] 用户可输入、可提交、可取消；
/// - [committing] 提交在途（等校验 / 网络）；
/// - [done] 本轮编辑已终结（提交成功 / 取消 / 放弃）。
enum CellEditorStatus { idle, editing, committing, done }

/// `start()` 的结果。
enum StartOutcome {
  /// 进入 editing。
  startAccepted,

  /// 坐标非法（负数 / 非整数 / NaN / 无穷），状态一字未改。
  startRejected,

  /// 当前状态不允许开始（只有 idle / done 能开始）。
  startIllegal,

  /// 已 dispose()。
  startAfterDispose,
}

/// `commit()` 的结果。
enum CommitOutcome {
  /// 进入 committing，且 generation 已 +1。
  accepted,

  /// 规范化后与原文相同，不产生事件、不增 generation。
  noop,

  /// 输入法正在拼字，提交被推迟，状态仍 editing，generation 不变。
  deferredByComposing,

  /// 非 editing 态调用。
  illegal,

  /// 已 dispose()。
  afterDispose,
}

/// `resolveCommit()` 的结果。
enum CommitResolution {
  /// 提交被接受，进入 done 并产生一条 commit 事件。
  accepted,

  /// 校验器拒绝：状态回 editing，保留用户输入，不产生事件。
  rejected,

  /// 旧 generation / 非 committing 态的迟到回调，静默丢弃。
  stale,

  /// 已 dispose()。
  afterDispose,
}

/// `cancel()` 的结果。
enum CancelOutcome { cancelled, illegal, afterDispose }

/// `editMore()` 的结果。
enum EditMoreOutcome { accepted, illegal, afterDispose }

/// `handleEnter()` 的结果。
enum EnterOutcome {
  committed,
  noop,
  insertedNewline,
  deferredByComposing,
  illegal,
  afterDispose,
}

/// `updateText()` 的结果。
enum TextUpdateOutcome { applied, truncated, illegal, afterDispose }

/// 事件类型。`abandoned` 不产生事件（否则恒等式 ③ 不成立）。
enum CellEditorEventKind { commit, cancel }

/// 一条已确认的编辑事件。不可变。
class CellEditorEvent {
  const CellEditorEvent({
    required this.kind,
    required this.row,
    required this.col,
    required this.value,
    required this.previousValue,
    required this.generation,
  });

  final CellEditorEventKind kind;
  final int row;
  final int col;

  /// commit 事件：用户输入原文（保留首尾空格）；cancel 事件：回滚后的原文。
  final String value;

  /// 进入编辑时的原文。
  final String previousValue;

  /// commit 事件：本次提交所属 generation；cancel 事件：取消时的 generation。
  final int generation;

  @override
  String toString() =>
      'CellEditorEvent(${kind.name}, r:$row, c:$col, gen:$generation, '
      'value:"$value", prev:"$previousValue")';
}

/// 只读计数快照。所有断言都基于它。
class CellEditorStats {
  const CellEditorStats({
    required this.startAccepted,
    required this.rejectedStarts,
    required this.truncatedOnStart,
    required this.truncatedOnUpdate,
    required this.illegalTransitions,
    required this.badComposing,
    required this.normalizeFailed,
    required this.commitAttempts,
    required this.commitCount,
    required this.cancelCount,
    required this.noopCount,
    required this.rejectedCommits,
    required this.deferredByComposing,
    required this.staleResolves,
    required this.abandonedCount,
    required this.afterDisposeCalls,
    required this.inFlightCommits,
    required this.droppedCommits,
  });

  final int startAccepted;
  final int rejectedStarts;
  final int truncatedOnStart;
  final int truncatedOnUpdate;
  final int illegalTransitions;
  final int badComposing;
  final int normalizeFailed;

  /// 进入审批的 `commit()` 次数（含被 composing 拦下、含 noop）。
  /// 非 editing 态的 `commit()` 属于非法转移，只计 [illegalTransitions]。
  final int commitAttempts;

  final int commitCount;
  final int cancelCount;
  final int noopCount;
  final int rejectedCommits;
  final int deferredByComposing;
  final int staleResolves;
  final int abandonedCount;
  final int afterDisposeCalls;
  final int inFlightCommits;

  /// 在途提交被 editMore / forceClose / dispose 直接作废的次数（我引入的第 6 个桶，
  /// 用来让恒等式 ② 在任何时刻都成立；不使用这三个入口时它恒为 0）。
  final int droppedCommits;

  @override
  String toString() =>
      'CellEditorStats('
      'startAccepted:$startAccepted, rejectedStarts:$rejectedStarts, '
      'truncatedOnStart:$truncatedOnStart, truncatedOnUpdate:$truncatedOnUpdate, '
      'illegalTransitions:$illegalTransitions, badComposing:$badComposing, '
      'normalizeFailed:$normalizeFailed, commitAttempts:$commitAttempts, '
      'commitCount:$commitCount, cancelCount:$cancelCount, noopCount:$noopCount, '
      'rejectedCommits:$rejectedCommits, deferredByComposing:$deferredByComposing, '
      'staleResolves:$staleResolves, abandonedCount:$abandonedCount, '
      'afterDisposeCalls:$afterDisposeCalls, inFlightCommits:$inFlightCommits, '
      'droppedCommits:$droppedCommits)';
}

/// 状态 + 文本 + composing 区间的只读快照。
class CellEditorSnapshot {
  const CellEditorSnapshot({
    required this.status,
    required this.text,
    required this.originalText,
    required this.generation,
    required this.composingStart,
    required this.composingEnd,
    required this.maxLength,
    required this.row,
    required this.col,
  });

  final CellEditorStatus status;
  final String text;
  final String originalText;
  final int generation;
  final int composingStart;
  final int composingEnd;

  /// 0 表示不限长度。
  final int maxLength;

  /// 未进入过编辑时为 -1。
  final int row;
  final int col;

  bool get isComposing => composingEnd > composingStart;
  bool get isEditing => status == CellEditorStatus.editing;

  @override
  String toString() =>
      'CellEditorSnapshot(${status.name}, r:$row, c:$col, '
      'text:"$text", original:"$originalText", gen:$generation, '
      'composing:[$composingStart,$composingEnd), max:$maxLength)';
}

/// `cancel()` 的结果。取消必须带出「回到哪儿」的焦点键。
class CellEditorCancelResult {
  const CellEditorCancelResult({
    required this.outcome,
    required this.restoreFocusKey,
    required this.restoredText,
  });

  final CancelOutcome outcome;

  /// 进入编辑前记录的上一个焦点；没有记录时是 `null`（绝不是空串）。
  final Object? restoreFocusKey;

  /// 回滚后的文本（未生效时是当前文本）。
  final String restoredText;

  bool get applied => outcome == CancelOutcome.cancelled;

  @override
  String toString() =>
      'CellEditorCancelResult(${outcome.name}, '
      'restore:$restoreFocusKey, text:"$restoredText")';
}

/// 单元格编辑器状态机。一个实例服务一个单元格的一次编辑会话（可反复 start）。
class CellEditorController {
  CellEditorController({
    CellEditorNormalizer? normalize,
    bool submitOnEnter = true,
  }) : _normalize = normalize ?? _defaultNormalize,
       _submitOnEnter = submitOnEnter;

  final CellEditorNormalizer _normalize;

  /// true = 单行编辑器（Enter 提交）；false = 多行编辑器（Enter 插换行，Ctrl+Enter 提交）。
  final bool _submitOnEnter;

  CellEditorStatus _status = CellEditorStatus.idle;
  String _text = '';
  String _originalText = '';
  int _row = -1;
  int _col = -1;
  int _maxLength = 0;
  int _generation = 0;
  int _composingStart = 0;
  int _composingEnd = 0;
  Object? _previousFocusKey;
  bool _disposed = false;

  final List<CellEditorEvent> _events = <CellEditorEvent>[];

  int _startAccepted = 0;
  int _rejectedStarts = 0;
  int _truncatedOnStart = 0;
  int _truncatedOnUpdate = 0;
  int _illegalTransitions = 0;
  int _badComposing = 0;
  int _normalizeFailed = 0;
  int _commitAttempts = 0;
  int _commitCount = 0;
  int _cancelCount = 0;
  int _noopCount = 0;
  int _rejectedCommits = 0;
  int _deferredByComposing = 0;
  int _staleResolves = 0;
  int _abandonedCount = 0;
  int _afterDisposeCalls = 0;
  int _droppedCommits = 0;

  // ---------------------------------------------------------------- 只读视图

  CellEditorStatus get status => _status;
  String get text => _text;
  String get originalText => _originalText;
  int get generation => _generation;
  int get row => _row;
  int get col => _col;
  int get maxLength => _maxLength;
  bool get submitOnEnter => _submitOnEnter;
  bool get isDisposed => _disposed;
  bool get isComposing => _composingEnd > _composingStart;
  int get composingStart => isComposing ? _composingStart : 0;
  int get composingEnd => isComposing ? _composingEnd : 0;

  /// 在途提交数：最多 1（committing 态）。
  int get inFlightCommits => _status == CellEditorStatus.committing ? 1 : 0;

  /// 没有进行中的编辑（idle / done）时，恒等式 ① 才应成立。
  bool get isQuiescent =>
      _status == CellEditorStatus.idle || _status == CellEditorStatus.done;

  List<CellEditorEvent> get events =>
      List<CellEditorEvent>.unmodifiable(_events);

  CellEditorSnapshot get snapshot => CellEditorSnapshot(
    status: _status,
    text: _text,
    originalText: _originalText,
    generation: _generation,
    composingStart: composingStart,
    composingEnd: composingEnd,
    maxLength: _maxLength,
    row: _row,
    col: _col,
  );

  CellEditorStats get stats => CellEditorStats(
    startAccepted: _startAccepted,
    rejectedStarts: _rejectedStarts,
    truncatedOnStart: _truncatedOnStart,
    truncatedOnUpdate: _truncatedOnUpdate,
    illegalTransitions: _illegalTransitions,
    badComposing: _badComposing,
    normalizeFailed: _normalizeFailed,
    commitAttempts: _commitAttempts,
    commitCount: _commitCount,
    cancelCount: _cancelCount,
    noopCount: _noopCount,
    rejectedCommits: _rejectedCommits,
    deferredByComposing: _deferredByComposing,
    staleResolves: _staleResolves,
    abandonedCount: _abandonedCount,
    afterDisposeCalls: _afterDisposeCalls,
    inFlightCommits: inFlightCommits,
    droppedCommits: _droppedCommits,
  );

  // ---------------------------------------------------------------- 静态工具

  static String _defaultNormalize(String text) => text.trim();

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

  static bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

  /// 按码点长度（不是 UTF-16 code unit 长度）。
  static int codePointLength(String text) => text.runes.length;

  /// 按码点截断，绝不切出半个代理对；遇到孤立代理单元则整对放弃。
  static String truncateToCodePoints(String text, int maxCodePoints) {
    if (maxCodePoints <= 0 || text.isEmpty) return text;
    final int n = text.length;
    int count = 0;
    int i = 0;
    while (i < n && count < maxCodePoints) {
      final int unit = text.codeUnitAt(i);
      if (_isHighSurrogate(unit)) {
        if (i + 1 >= n) break; // 尾部孤立高位代理：丢掉，不留半个
        if (!_isLowSurrogate(text.codeUnitAt(i + 1))) break; // 非法配对：整对放弃
        i += 2;
      } else if (_isLowSurrogate(unit)) {
        break; // 孤立低位代理：从"半个"处回退
      } else {
        i += 1;
      }
      count += 1;
    }
    return text.substring(0, i);
  }

  static bool _isValidIndex(num value) {
    if (value is int) return value >= 0;
    final double d = value.toDouble();
    if (d.isNaN || d.isInfinite) return false;
    if (d != d.truncateToDouble()) return false;
    return d >= 0;
  }

  static int _sanitizeMaxLength(num? raw) {
    if (raw == null) return 0;
    final double d = raw.toDouble();
    if (d.isNaN || d.isInfinite) return 0;
    final int i = d.truncate();
    return i < 0 ? 0 : i;
  }

  static int? _sanitizeOffset(num value) {
    if (value is int) return value;
    final double d = value.toDouble();
    if (d.isNaN || d.isInfinite) return null;
    if (d != d.truncateToDouble()) return null;
    return d.truncate();
  }

  /// 空串 / 纯空白不当作"有效焦点键"，统一降级为 null。
  static Object? _sanitizeFocusKey(Object? key) {
    if (key == null) return null;
    if (key is String && key.trim().isEmpty) return null;
    return key;
  }

  // ---------------------------------------------------------------- 入口净化

  /// 开始一次编辑。坐标净化先于任何状态变更。
  StartOutcome start({
    required num row,
    required num col,
    String? initialText,
    num? maxLength = 0,
    Object? previousFocusKey,
  }) {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return StartOutcome.startAfterDispose;
    }
    if (!_isValidIndex(row) || !_isValidIndex(col)) {
      _rejectedStarts += 1;
      return StartOutcome.startRejected; // 状态一字不改
    }
    if (_status != CellEditorStatus.idle && _status != CellEditorStatus.done) {
      _illegalTransitions += 1;
      return StartOutcome.startIllegal;
    }

    final int max = _sanitizeMaxLength(maxLength);
    String text = initialText ?? '';
    if (max > 0 && codePointLength(text) > max) {
      text = truncateToCodePoints(text, max);
      _truncatedOnStart += 1;
    }

    _row = row.toInt();
    _col = col.toInt();
    _maxLength = max;
    _text = text;
    _originalText = text;
    _composingStart = 0;
    _composingEnd = 0;
    _previousFocusKey = _sanitizeFocusKey(previousFocusKey);
    _status = CellEditorStatus.editing;
    _startAccepted += 1;
    return StartOutcome.startAccepted;
  }

  // ---------------------------------------------------------------- 文本输入

  /// 更新文本与 composing 区间（偏移按 UTF-16 code unit，与 TextEditingValue 一致）。
  TextUpdateOutcome updateText(
    String? text, {
    num composingStart = 0,
    num composingEnd = 0,
  }) {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return TextUpdateOutcome.afterDispose;
    }
    if (_status != CellEditorStatus.editing) {
      _illegalTransitions += 1;
      return TextUpdateOutcome.illegal;
    }

    final String candidate = text ?? _text; // null 文本：保持现状，不清空用户输入
    final int? rawStart = _sanitizeOffset(composingStart);
    final int? rawEnd = _sanitizeOffset(composingEnd);

    int cs = 0;
    int ce = 0;
    if (rawStart == null ||
        rawEnd == null ||
        rawStart < 0 ||
        rawEnd < 0 ||
        rawEnd < rawStart ||
        rawEnd > candidate.length) {
      _badComposing += 1; // 非法区间按"无 composing"处理
    } else {
      cs = rawStart;
      ce = rawEnd;
    }

    String applied = candidate;
    bool truncated = false;
    if (_maxLength > 0 && codePointLength(applied) > _maxLength) {
      applied = truncateToCodePoints(applied, _maxLength);
      truncated = true;
      _truncatedOnUpdate += 1;
    }

    // 截断后把 composing 夹回合法范围（不重复计 badComposing）。
    if (ce > applied.length) {
      ce = applied.length;
      if (cs > ce) cs = ce;
    }

    _text = applied;
    _composingStart = cs;
    _composingEnd = ce;
    return truncated ? TextUpdateOutcome.truncated : TextUpdateOutcome.applied;
  }

  // ---------------------------------------------------------------- 提交 / 取消

  /// 提交。composing 期间被拦下（不消耗 generation）。
  CommitOutcome commit() {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return CommitOutcome.afterDispose;
    }
    if (_status != CellEditorStatus.editing) {
      _illegalTransitions += 1;
      return CommitOutcome.illegal;
    }
    _commitAttempts += 1;
    if (isComposing) {
      _deferredByComposing += 1;
      return CommitOutcome.deferredByComposing;
    }
    if (_isEquivalentToOriginal(_text)) {
      _noopCount += 1;
      return CommitOutcome.noop;
    }
    _generation += 1;
    _status = CellEditorStatus.committing;
    return CommitOutcome.accepted;
  }

  /// 焦点丢失 = 提交（不是取消）。composing 期间同样被推迟。
  CommitOutcome onFocusLost() => commit();

  /// Esc = 取消：回滚到原文并给出恢复焦点键。
  CellEditorCancelResult cancel() {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return CellEditorCancelResult(
        outcome: CancelOutcome.afterDispose,
        restoreFocusKey: null,
        restoredText: _text,
      );
    }
    if (_status != CellEditorStatus.editing) {
      _illegalTransitions += 1;
      return CellEditorCancelResult(
        outcome: CancelOutcome.illegal,
        restoreFocusKey: null,
        restoredText: _text,
      );
    }

    final Object? restore = _previousFocusKey;
    final String rolledBack = _originalText;
    _commitAttempts += 1; // Esc 也是一次"落定尝试"，落进 cancelCount 这一桶
    _cancelCount += 1;
    _status = CellEditorStatus.done;
    _text = rolledBack;
    _composingStart = 0;
    _composingEnd = 0;
    _events.add(
      CellEditorEvent(
        kind: CellEditorEventKind.cancel,
        row: _row,
        col: _col,
        value: rolledBack,
        previousValue: _originalText,
        generation: _generation,
      ),
    );
    return CellEditorCancelResult(
      outcome: CancelOutcome.cancelled,
      restoreFocusKey: restore,
      restoredText: rolledBack,
    );
  }

  /// Esc 的语义别名。
  CellEditorCancelResult handleEscape() => cancel();

  /// 提交在途时用户又点回输入框：回到 editing，保留在途 generation（迟到回调仍会被丢）。
  EditMoreOutcome editMore() {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return EditMoreOutcome.afterDispose;
    }
    if (_status != CellEditorStatus.committing) {
      _illegalTransitions += 1;
      return EditMoreOutcome.illegal;
    }
    // 在途那次尝试被作废：它不会再落进任何"结论桶"，单独记账保证 ② 恒成立。
    _droppedCommits += 1;
    _status = CellEditorStatus.editing;
    return EditMoreOutcome.accepted;
  }

  /// 提交结果落地。generation 不符或不在 committing 态 → 静默丢弃。
  CommitResolution resolveCommit(int generation, {bool rejected = false}) {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return CommitResolution.afterDispose;
    }
    if (_status != CellEditorStatus.committing || generation != _generation) {
      _staleResolves += 1;
      return CommitResolution.stale;
    }
    if (rejected) {
      // 校验失败 ≠ 取消：回编辑态、保留用户输入、originalText 不动。
      _status = CellEditorStatus.editing;
      _rejectedCommits += 1;
      return CommitResolution.rejected;
    }
    _commitCount += 1;
    _status = CellEditorStatus.done;
    _events.add(
      CellEditorEvent(
        kind: CellEditorEventKind.commit,
        row: _row,
        col: _col,
        value: _text, // 原文，不 trim
        previousValue: _originalText,
        generation: _generation,
      ),
    );
    return CommitResolution.accepted;
  }

  // ---------------------------------------------------------------- 键盘语义

  /// Enter 语义分叉：单行提交；多行插换行，Ctrl+Enter 才提交。
  EnterOutcome handleEnter({bool ctrlPressed = false}) {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return EnterOutcome.afterDispose;
    }
    if (_status != CellEditorStatus.editing) {
      _illegalTransitions += 1;
      return EnterOutcome.illegal;
    }
    if (_submitOnEnter || ctrlPressed) {
      return _mapCommit(commit());
    }
    // 多行：只插换行，绝不提交（提交延后到 Ctrl+Enter / 焦点丢失）。
    final TextUpdateOutcome updated = updateText('$_text\n');
    if (updated == TextUpdateOutcome.illegal ||
        updated == TextUpdateOutcome.afterDispose) {
      return updated == TextUpdateOutcome.illegal
          ? EnterOutcome.illegal
          : EnterOutcome.afterDispose;
    }
    return EnterOutcome.insertedNewline;
  }

  EnterOutcome _mapCommit(CommitOutcome outcome) {
    switch (outcome) {
      case CommitOutcome.accepted:
        return EnterOutcome.committed;
      case CommitOutcome.noop:
        return EnterOutcome.noop;
      case CommitOutcome.deferredByComposing:
        return EnterOutcome.deferredByComposing;
      case CommitOutcome.illegal:
        return EnterOutcome.illegal;
      case CommitOutcome.afterDispose:
        return EnterOutcome.afterDispose;
    }
  }

  // ---------------------------------------------------------------- 终结

  /// 编辑中被直接销毁：计 abandoned（不是 cancel，也不产生事件）。
  void dispose() {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return;
    }
    _abandonIfInSession();
    _disposed = true;
  }

  /// 等价于"编辑中被强制关闭"，但实例仍可用。
  EditMoreOutcome forceClose() {
    if (_disposed) {
      _afterDisposeCalls += 1;
      return EditMoreOutcome.afterDispose;
    }
    if (_status != CellEditorStatus.editing &&
        _status != CellEditorStatus.committing) {
      return EditMoreOutcome.illegal;
    }
    _abandonIfInSession();
    return EditMoreOutcome.accepted;
  }

  void _abandonIfInSession() {
    if (_status != CellEditorStatus.editing &&
        _status != CellEditorStatus.committing) {
      return;
    }
    if (_status == CellEditorStatus.committing) {
      _droppedCommits += 1; // 在途提交随会话一起作废
    }
    _abandonedCount += 1;
    _status = CellEditorStatus.done;
    _composingStart = 0;
    _composingEnd = 0;
  }

  // ---------------------------------------------------------------- 判等

  /// 规范化只用于判等；抛异常时降级为原文比较并记账，绝不向上抛。
  bool _isEquivalentToOriginal(String text) {
    try {
      return _normalize(text) == _normalize(_originalText);
    } catch (_) {
      _normalizeFailed += 1;
      return text == _originalText;
    }
  }

  // ---------------------------------------------------------------- 恒等式

  /// 返回被破坏的恒等式描述（空列表 = 全部成立）。
  ///
  /// ① 只在没有进行中的编辑（idle / done）时检查——一次 start 只有终结了才谈得上配平；
  /// ② 用 `+ 在途 + 被作废` 的等价形式，因此任何时刻都成立，不用 editMore 时后两项恒为 0。
  List<String> invariantViolations() {
    final List<String> out = <String>[];
    if (isQuiescent &&
        _startAccepted != _commitCount + _cancelCount + _abandonedCount) {
      out.add(
        'R11-1: startAccepted($_startAccepted) != '
        'commitCount($_commitCount) + cancelCount($_cancelCount) + '
        'abandonedCount($_abandonedCount)',
      );
    }
    final int settled =
        _commitCount +
        _cancelCount +
        _noopCount +
        _rejectedCommits +
        _deferredByComposing;
    if (settled + inFlightCommits + _droppedCommits != _commitAttempts) {
      out.add(
        'R11-2: 结论桶合计($settled) + 在途($inFlightCommits) + '
        '作废($_droppedCommits) != commitAttempts($_commitAttempts)',
      );
    }
    if (_events.length != _commitCount + _cancelCount) {
      out.add(
        'R11-3: events(${_events.length}) != '
        'commitCount($_commitCount) + cancelCount($_cancelCount)',
      );
    }
    return out;
  }

  @override
  String toString() => 'CellEditorController(${snapshot.toString()}, $stats)';
}
