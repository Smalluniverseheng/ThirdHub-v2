// file: lib/core/fs/rename_planner.dart

/// 一个待改名的条目。`id` 是稳定身份（不参与改名），`name` 是当前文件名（含扩展名）。
class RenameEntry {
  const RenameEntry(this.id, this.name);

  final String id;
  final String name;

  @override
  String toString() => 'RenameEntry($id, $name)';
}

/// 批量重命名的命名规则。
class RenameRule {
  const RenameRule({
    this.template = '{base}_{index}',
    this.startIndex = 1,
    this.pad = 3,
    this.lowercaseExtension = false,
    this.maxNameLength = 120,
    this.caseInsensitive = true,
    this.keepExtension = true,
    this.conflictSuffix = ' (2)',
  });

  final String template;
  final int startIndex;
  final int pad;
  final bool lowercaseExtension;

  /// 按 runes 计的最大名字长度（含扩展名）。
  final int maxNameLength;
  final bool caseInsensitive;
  final bool keepExtension;
  final String conflictSuffix;

  @override
  String toString() {
    return 'RenameRule(template: $template, start: $startIndex, pad: $pad, '
        'lowerExt: $lowercaseExtension, maxLen: $maxNameLength, '
        'ci: $caseInsensitive, keepExt: $keepExtension, '
        'suffix: $conflictSuffix)';
  }
}

/// 一步改名操作。`from == to` 的条目不会出现在计划里。
class RenameOp {
  const RenameOp({
    required this.id,
    required this.from,
    required this.to,
    required this.viaTemp,
  });

  final String id;
  final String from;
  final String to;

  /// 非 null = 需先改到这个临时名（解环用），环内其余条目走完后
  /// 再把临时名改成 [to]。
  final String? viaTemp;

  @override
  String toString() {
    final via = viaTemp == null ? '' : ' via $viaTemp';
    return 'RenameOp($id: $from -> $to$via)';
  }
}

/// 可安全按序执行的重命名计划。
class RenamePlan {
  const RenamePlan({
    required this.ops,
    required this.unchanged,
    required this.conflicts,
    required this.rejected,
    required this.cycles,
  });

  final List<RenameOp> ops;
  final List<String> unchanged;
  final List<String> conflicts;
  final List<String> rejected;
  final List<List<String>> cycles;

  @override
  String toString() {
    return 'RenamePlan(ops: ${ops.length}, unchanged: ${unchanged.length}, '
        'conflicts: ${conflicts.length}, rejected: ${rejected.length}, '
        'cycles: ${cycles.length})';
  }
}

/// 名字-长度适配结果。
class _Piece {
  const _Piece(this.name, this.hasBase);

  final String name;
  final bool hasBase;
}

/// 计划过程中的中间条目。
class _Pending {
  _Pending(this.index, this.entry, this.baseName);

  final int index;
  final RenameEntry entry;
  final String baseName;
  String? to;
}

/// 批量重命名规划器：一次性算出完整目标集合，先解冲突与环，再给出安全执行序。
class RenamePlanner {
  RenamePlanner({required this.rule, this.existingNames});

  final RenameRule rule;

  /// 批外**已存在**的文件名（不在本批里，但占着名字）。null = 视为空。
  final Set<String>? existingNames;

  static const Set<String> _reservedNames = <String>{
    'CON',
    'PRN',
    'AUX',
    'NUL',
    'COM1',
    'COM2',
    'COM3',
    'COM4',
    'COM5',
    'COM6',
    'COM7',
    'COM8',
    'COM9',
    'LPT1',
    'LPT2',
    'LPT3',
    'LPT4',
    'LPT5',
    'LPT6',
    'LPT7',
    'LPT8',
    'LPT9',
  };

  /// `/ \ : * ? " < > |` —— Windows 不允许出现在文件名里。
  static const Set<int> _illegalRunes = <int>{
    0x2F, // /
    0x5C, // \
    0x3A, // :
    0x2A, // *
    0x3F, // ?
    0x22, // "
    0x3C, // <
    0x3E, // >
    0x7C, // |
  };

  int get _maxLen => rule.maxNameLength <= 0 ? 120 : rule.maxNameLength;

  int get _effectiveStart => rule.startIndex < 0 ? 0 : rule.startIndex;

  int get _effectivePad => rule.pad <= 0 ? 1 : rule.pad;

  /// 判重键：大小写不敏感时统一小写。
  String _key(String name) => rule.caseInsensitive ? name.toLowerCase() : name;

  // ---------------------------------------------------------------- 主流程

  /// 主流程。输入顺序即输出 `ops` 的稳定顺序基础（除解环必须调整的部分）。
  RenamePlan plan(List<RenameEntry> entries) {
    if (entries.isEmpty) {
      return const RenamePlan(
        ops: <RenameOp>[],
        unchanged: <String>[],
        conflicts: <String>[],
        rejected: <String>[],
        cycles: <List<String>>[],
      );
    }

    final unchanged = <String>[];
    final conflicts = <String>[];
    final rejected = <String>[];

    final externalKeys = <String>{};
    final occupied = <String>{};
    final external = existingNames;
    if (external != null) {
      for (final raw in external) {
        final key = _key(raw);
        externalKeys.add(key);
        occupied.add(key);
      }
    }

    // 第一遍：算目标名，分出 rejected / unchanged / 待改名。
    final pending = <_Pending>[];
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final piece = _compose(entry.name, i, null);
      if (!piece.hasBase || piece.name.isEmpty) {
        rejected.add(entry.id);
        continue;
      }
      if (_key(piece.name) == _key(entry.name)) {
        // 键相同 = 文件系统不认这是改名，强改会失败。
        unchanged.add(entry.id);
        occupied.add(_key(entry.name));
        continue;
      }
      pending.add(_Pending(i, entry, piece.name));
    }

    // 第二遍：按 entries 顺序消解冲突（后缀插在扩展名之前）。
    final assigned = <_Pending>[];
    for (final p in pending) {
      final firstKey = _key(p.baseName);
      if (!occupied.contains(firstKey)) {
        p.to = p.baseName;
        occupied.add(firstKey);
        assigned.add(p);
        continue;
      }
      final externalClash = externalKeys.contains(firstKey);
      var resolved = false;
      for (var k = 2; k <= 1001; k++) {
        final suffix = rule.conflictSuffix.replaceAll('{n}', k.toString());
        final alt = _compose(p.entry.name, p.index, suffix);
        if (!alt.hasBase || alt.name.isEmpty) {
          break;
        }
        final altKey = _key(alt.name);
        if (occupied.contains(altKey)) {
          continue;
        }
        p.to = alt.name;
        occupied.add(altKey);
        assigned.add(p);
        resolved = true;
        break;
      }
      if (!resolved) {
        if (externalClash) {
          conflicts.add(p.entry.id);
        } else {
          rejected.add(p.entry.id);
        }
      }
    }

    // 第三遍：排序 + 解环。
    final ordered = <RenameOp>[];
    final cycles = <List<String>>[];
    final remaining = List<_Pending>.from(assigned);
    final takenNames = <String>{};
    for (final p in assigned) {
      takenNames.add(_key(p.entry.name));
      takenNames.add(_key(p.to!));
    }
    takenNames.addAll(externalKeys);

    while (remaining.isNotEmpty) {
      final fromKeys = <String>{};
      for (final p in remaining) {
        fromKeys.add(_key(p.entry.name));
      }
      final ready = <_Pending>[];
      for (final p in remaining) {
        if (!fromKeys.contains(_key(p.to!))) {
          ready.add(p);
        }
      }
      if (ready.isNotEmpty) {
        for (final p in ready) {
          ordered.add(RenameOp(
            id: p.entry.id,
            from: p.entry.name,
            to: p.to!,
            viaTemp: null,
          ));
        }
        final readySet = ready.toSet();
        remaining.removeWhere(readySet.contains);
        continue;
      }

      // 没有可执行项 ⇒ 剩下的必然都在环里（函数图：每个 to/from 唯一）。
      final cycle = _extractCycle(remaining);
      if (cycle.isEmpty) {
        // 兜底，理论上不可达。
        for (final p in remaining) {
          ordered.add(RenameOp(
            id: p.entry.id,
            from: p.entry.name,
            to: p.to!,
            viaTemp: null,
          ));
        }
        remaining.clear();
        break;
      }
      final head = cycle.first;
      final temp = _uniqueTempName(head.entry.name, takenNames);
      ordered.add(RenameOp(
        id: head.entry.id,
        from: head.entry.name,
        to: head.to!,
        viaTemp: temp,
      ));
      // 逆序执行：head 的 from 已腾空，环尾先落地，最后才轮到 head 的目标名。
      for (var i = cycle.length - 1; i >= 1; i--) {
        final p = cycle[i];
        ordered.add(RenameOp(
          id: p.entry.id,
          from: p.entry.name,
          to: p.to!,
          viaTemp: null,
        ));
      }
      final ids = cycle.map((p) => p.entry.id).toList();
      ids.sort();
      cycles.add(ids);
      final cycleSet = cycle.toSet();
      remaining.removeWhere(cycleSet.contains);
    }

    cycles.sort((a, b) => a.first.compareTo(b.first));

    return RenamePlan(
      ops: ordered,
      unchanged: unchanged,
      conflicts: conflicts,
      rejected: rejected,
      cycles: cycles,
    );
  }

  /// 单点查询：按规则给第 `index` 个条目算目标名（未做冲突消解）。
  String targetNameFor(RenameEntry entry, int index) {
    return _compose(entry.name, index, null).name;
  }

  /// 名字净化：非法字符替换、去尾空格点、保留名加下划线、长度截断保扩展名。
  String sanitize(String raw) {
    if (raw.isEmpty) {
      return '';
    }
    final parts = _splitExtension(raw);
    var base = _trimTail(_collapseIllegal(parts[0]));
    if (base.isEmpty) {
      return '';
    }
    base = _escapeReserved(base);
    final ext = _collapseIllegal(parts[1]);
    return _fit(base, ext).name;
  }

  // ------------------------------------------------------------ 名字流水线

  /// 完整命名流水线：拆分 → 净化 → 模板 → 拼回 → （可选）插入冲突后缀 → 截断。
  _Piece _compose(String rawName, int index, String? suffix) {
    final parts = _splitExtension(rawName);
    var base = _trimTail(_collapseIllegal(parts[0]));
    if (base.isEmpty) {
      return const _Piece('', false);
    }
    base = _escapeReserved(base);
    var ext = _collapseIllegal(parts[1]);
    if (rule.lowercaseExtension) {
      ext = ext.toLowerCase();
    }

    final replaced = _applyTemplate(rule.template, base, ext, index);
    final templateUsesExt = rule.template.contains('{ext}');

    String composed;
    if (rule.keepExtension) {
      // 模板里已经用了 {ext} 且扩展名非空 → 不再追加，避免 a.jpg.jpg。
      composed = (templateUsesExt && ext.isNotEmpty) ? replaced : replaced + ext;
    } else {
      composed = replaced;
    }

    var prefix = composed;
    var tail = '';
    if (rule.keepExtension && ext.isNotEmpty && composed.endsWith(ext)) {
      prefix = composed.substring(0, composed.length - ext.length);
      tail = ext;
    }
    if (suffix != null) {
      prefix = prefix + suffix;
    }
    return _fit(prefix, tail);
  }

  /// 规则 1：最后一个 `.`；不存在 / 在第 0 位 / 之后为空 → 无扩展名。
  List<String> _splitExtension(String raw) {
    final dot = raw.lastIndexOf('.');
    if (dot <= 0 || dot == raw.length - 1) {
      return <String>[raw, ''];
    }
    return <String>[raw.substring(0, dot), raw.substring(dot)];
  }

  /// 规则 2：非法字符与 <0x20 控制字符替换成 `_`，连续合并成一个。
  String _collapseIllegal(String input) {
    if (input.isEmpty) {
      return input;
    }
    final buf = StringBuffer();
    var inRun = false;
    for (final rune in input.runes) {
      final bad = rune < 0x20 || _illegalRunes.contains(rune);
      if (bad) {
        if (!inRun) {
          buf.write('_');
          inRun = true;
        }
      } else {
        inRun = false;
        buf.write(String.fromCharCode(rune));
      }
    }
    return buf.toString();
  }

  /// 规则 3：去掉结尾的空格与点。
  String _trimTail(String input) {
    var end = input.length;
    while (end > 0) {
      final unit = input.codeUnitAt(end - 1);
      if (unit == 0x20 || unit == 0x2E) {
        end--;
      } else {
        break;
      }
    }
    return end == input.length ? input : input.substring(0, end);
  }

  /// 规则 4：保留名用大写比较，输出保留原大小写。
  String _escapeReserved(String base) {
    return _reservedNames.contains(base.toUpperCase()) ? '${base}_' : base;
  }

  /// 规则 5：单遍替换，替换进去的内容不再二次展开；未知占位符原样保留。
  String _applyTemplate(String template, String base, String ext, int index) {
    if (template.isEmpty) {
      return '';
    }
    final buf = StringBuffer();
    var cursor = 0;
    while (cursor < template.length) {
      final open = template.indexOf('{', cursor);
      if (open < 0) {
        buf.write(template.substring(cursor));
        break;
      }
      if (open > cursor) {
        buf.write(template.substring(cursor, open));
      }
      final close = template.indexOf('}', open + 1);
      if (close < 0) {
        buf.write(template.substring(open));
        break;
      }
      final token = template.substring(open + 1, close);
      if (token == 'base') {
        buf.write(base);
      } else if (token == 'ext') {
        buf.write(ext);
      } else if (token == 'index') {
        buf.write(_formatIndex(index));
      } else {
        buf.write(template.substring(open, close + 1));
      }
      cursor = close + 1;
    }
    return buf.toString();
  }

  /// `{index}`：`startIndex + index`，左补 0 到 pad 位，超出位数自然增长。
  String _formatIndex(int index) {
    var value = _effectiveStart + index;
    if (value < 0) {
      value = 0;
    }
    var digits = value.toString();
    final pad = _effectivePad;
    if (digits.length < pad) {
      digits = digits.padLeft(pad, '0');
    }
    return digits;
  }

  /// 规则 7：按 runes 截断，优先砍 base，保住扩展名。
  _Piece _fit(String prefix, String ext) {
    final maxLen = _maxLen;
    final prefixLen = prefix.runes.length;
    final extLen = ext.runes.length;
    if (prefixLen + extLen <= maxLen) {
      return _Piece(prefix + ext, prefix.isNotEmpty);
    }
    if (extLen > maxLen) {
      final kept = String.fromCharCodes(ext.runes.take(maxLen));
      return _Piece(kept, false);
    }
    final keep = maxLen - extLen;
    final cut = keep <= 0 ? '' : String.fromCharCodes(prefix.runes.take(keep));
    return _Piece(cut + ext, cut.isNotEmpty);
  }

  // ------------------------------------------------------------------ 解环

  /// 从 `remaining` 里抽一个环：chain[0].to == chain[1].from … chain.last.to == chain[0].from。
  List<_Pending> _extractCycle(List<_Pending> remaining) {
    if (remaining.isEmpty) {
      return const <_Pending>[];
    }
    final byFrom = <String, _Pending>{};
    for (final p in remaining) {
      byFrom[_key(p.entry.name)] = p;
    }
    final start = remaining.first;
    final chain = <_Pending>[start];
    var current = start;
    var guard = 0;
    while (true) {
      guard++;
      if (guard > remaining.length + 2) {
        return chain;
      }
      final next = byFrom[_key(current.to!)];
      if (next == null) {
        return chain;
      }
      if (identical(next, start)) {
        break;
      }
      if (chain.contains(next)) {
        return chain;
      }
      chain.add(next);
      current = next;
    }
    return chain;
  }

  /// 临时名：`from + '.rntmp'`，撞名就追加 `_1`、`_2`…
  String _uniqueTempName(String from, Set<String> taken) {
    var candidate = '$from.rntmp';
    var k = 1;
    while (taken.contains(_key(candidate))) {
      candidate = '$from.rntmp' + '_' + k.toString();
      k++;
      if (k > 10000) {
        break;
      }
    }
    taken.add(_key(candidate));
    return candidate;
  }
}
