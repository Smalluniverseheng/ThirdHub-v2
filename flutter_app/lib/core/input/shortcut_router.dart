// file: lib/core/input/shortcut_router.dart
/// 纯 Dart 快捷键路由器：作用域栈 + 修饰键精确匹配 + 长按重复 + 失焦清理。
///
/// 约束（本文件必须满足）：
///  * 不 import Flutter、不 import `dart:io`、不读系统时钟；
///  * 时间戳一律由调用方通过 [ShortcutEvent.nowMs] 传入；
///  * 任何入口都不抛异常，非法输入降级为"拒绝 + 计数"。
library;

/// 平台。只影响 [ShortcutModifier.mod] 映射到哪个物理键。
enum ShortcutPlatform {
  /// 未声明平台：`mod` 退化为 ctrl。
  generic,
  windows,
  linux,

  /// Apple 平台：`mod` 映射到 Command（物理 meta）。
  macOS;

  bool get isApple => this == ShortcutPlatform.macOS;
}

/// 规范串里的修饰槽位。顺序永远按 [mod, alt, shift, meta] 输出。
enum ShortcutModifier { mod, alt, shift, meta }

/// 事件侧记录的"物理"修饰键。与 [ShortcutModifier] 的区别是它没有 `mod`：
/// `mod` 是语义，`_PhysicalModifier` 才是真实按下的那颗键。
enum _PhysicalModifier { ctrl, alt, shift, meta }

/// 规范串修饰符的固定输出顺序。
const List<ShortcutModifier> _modifierOrder = <ShortcutModifier>[
  ShortcutModifier.mod,
  ShortcutModifier.alt,
  ShortcutModifier.shift,
  ShortcutModifier.meta,
];

/// 文案里的修饰符别名。
///
/// 关键决策：`ctrl` / `control` / `cmd` / `command` 全部落到 [ShortcutModifier.mod]，
/// 这样 macOS 的 Command 与其他平台的 Control 才是同一条绑定；
/// 而 `meta` / `super` / `win` 落到独立的 meta 槽，保证 `Ctrl+C` 与 `Meta+C` 是两条绑定。
const Map<String, ShortcutModifier> _modifierAliases =
    <String, ShortcutModifier>{
  'mod': ShortcutModifier.mod,
  'ctrl': ShortcutModifier.mod,
  'control': ShortcutModifier.mod,
  'cmd': ShortcutModifier.mod,
  'command': ShortcutModifier.mod,
  'alt': ShortcutModifier.alt,
  'option': ShortcutModifier.alt,
  'opt': ShortcutModifier.alt,
  'shift': ShortcutModifier.shift,
  'meta': ShortcutModifier.meta,
  'super': ShortcutModifier.meta,
  'win': ShortcutModifier.meta,
};

/// 键名别名（含事件侧送进来的物理修饰键名）。
const Map<String, String> _keyAliases = <String, String>{
  'esc': 'Escape',
  'escape': 'Escape',
  'space': 'Space',
  'spacebar': 'Space',
  'enter': 'Enter',
  'return': 'Enter',
  'tab': 'Tab',
  'backspace': 'Backspace',
  'del': 'Delete',
  'delete': 'Delete',
  'ins': 'Insert',
  'insert': 'Insert',
  'up': 'ArrowUp',
  'arrowup': 'ArrowUp',
  'down': 'ArrowDown',
  'arrowdown': 'ArrowDown',
  'left': 'ArrowLeft',
  'arrowleft': 'ArrowLeft',
  'right': 'ArrowRight',
  'arrowright': 'ArrowRight',
  'pageup': 'PageUp',
  'pagedown': 'PageDown',
  'home': 'Home',
  'end': 'End',
  'control': 'Control',
  'ctrl': 'Control',
  'shift': 'Shift',
  'alt': 'Alt',
  'option': 'Alt',
  'opt': 'Alt',
  'meta': 'Meta',
  'cmd': 'Meta',
  'command': 'Meta',
  'super': 'Meta',
  'win': 'Meta',
  'plus': 'Plus',
  'minus': 'Minus',
  'comma': 'Comma',
  'period': 'Period',
};

final RegExp _functionKeyPattern = RegExp(r'^f([1-9]|1[0-9]|2[0-4])$');

const String _escapeKey = 'Escape';

/// 把任意键名归一成规范 token；空串/纯空白返回 null。
String? _canonicalKeyToken(String rawKey) {
  final String trimmed = rawKey.trim();
  if (trimmed.isEmpty) {
    // 空格键在事件侧通常就是 `' '`，不能当非法键丢掉。
    return rawKey == ' ' ? 'Space' : null;
  }
  final String lower = trimmed.toLowerCase();
  final String? alias = _keyAliases[lower];
  if (alias != null) {
    return alias;
  }
  if (trimmed.length == 1) {
    return trimmed.toUpperCase();
  }
  if (_functionKeyPattern.hasMatch(lower)) {
    return lower.toUpperCase();
  }
  return trimmed.substring(0, 1).toUpperCase() + trimmed.substring(1);
}

/// 事件键名 -> 物理修饰键（仅当它本身就是修饰键时非空）。
_PhysicalModifier? _physicalModifierOfKey(String canonicalKey) {
  switch (canonicalKey) {
    case 'Control':
      return _PhysicalModifier.ctrl;
    case 'Shift':
      return _PhysicalModifier.shift;
    case 'Alt':
      return _PhysicalModifier.alt;
    case 'Meta':
      return _PhysicalModifier.meta;
  }
  return null;
}

/// 组合键已解析的形态。
///
/// 不可变的：构造后 [canonical] 不再变化，匹配只依赖 [canonical] 的构成要素。
class ShortcutSignature {
  ShortcutSignature._({
    required this.key,
    required this.modifiers,
    required this.canonical,
  });

  final String key;
  final Set<ShortcutModifier> modifiers;

  /// 规范串，形如 `mod+Shift+Z`；不会出现前导 `+`、`++`、尾随 `+`。
  final String canonical;

  int get modifierCount => modifiers.length;

  /// 解析失败返回 null（不抛异常）。
  static ShortcutSignature? parse(String rawShortcut) {
    final String trimmed = rawShortcut.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final List<String> parts = trimmed.split('+');
    if (parts.length > 5) {
      return null;
    }
    final Set<ShortcutModifier> modifiers = <ShortcutModifier>{};
    String? key;
    for (int i = 0; i < parts.length; i++) {
      final String part = parts[i].trim();
      if (part.isEmpty) {
        // 覆盖 `Ctrl++`、`+K`、`Ctrl+K+` 这类畸形串。
        return null;
      }
      final bool isLast = i == parts.length - 1;
      final ShortcutModifier? modifier = _modifierAliases[part.toLowerCase()];
      if (modifier != null) {
        if (isLast) {
          // `Ctrl+Shift` 没有主键，非法。
          return null;
        }
        modifiers.add(modifier);
        continue;
      }
      if (!isLast) {
        // 主键必须是最后一段：`K+Ctrl` 非法，避免"未知修饰符"被当成键。
        return null;
      }
      key = _canonicalKeyToken(part);
      if (key == null) {
        return null;
      }
    }
    if (key == null) {
      return null;
    }
    final StringBuffer buffer = StringBuffer();
    for (final ShortcutModifier modifier in _modifierOrder) {
      if (modifiers.contains(modifier)) {
        buffer
          ..write(modifier.name)
          ..write('+');
      }
    }
    buffer.write(key);
    return ShortcutSignature._(
      key: key,
      modifiers: Set<ShortcutModifier>.unmodifiable(modifiers),
      canonical: buffer.toString(),
    );
  }

  /// 精确匹配：默认要求物理修饰键集合完全相等。
  ///
  /// 先把 `mod` 展开成平台物理键再比集合，否则 macOS 上 Cmd 会同时点亮
  /// `mod` 与 `meta` 两个槽，精确匹配必然失败。
  bool matches(
    Set<_PhysicalModifier> active, {
    required bool allowExtraModifiers,
    required ShortcutPlatform platform,
  }) {
    final Set<_PhysicalModifier> required = <_PhysicalModifier>{};
    for (final ShortcutModifier modifier in modifiers) {
      switch (modifier) {
        case ShortcutModifier.mod:
          required.add(
            platform.isApple ? _PhysicalModifier.meta : _PhysicalModifier.ctrl,
          );
        case ShortcutModifier.alt:
          required.add(_PhysicalModifier.alt);
        case ShortcutModifier.shift:
          required.add(_PhysicalModifier.shift);
        case ShortcutModifier.meta:
          required.add(_PhysicalModifier.meta);
      }
    }
    if (allowExtraModifiers) {
      for (final _PhysicalModifier modifier in required) {
        if (!active.contains(modifier)) {
          return false;
        }
      }
      return true;
    }
    if (required.length != active.length) {
      return false;
    }
    for (final _PhysicalModifier modifier in required) {
      if (!active.contains(modifier)) {
        return false;
      }
    }
    return true;
  }
}

/// 归一化辅助函数，便于外部直接拿到规范串。
String? normalizeShortcutText(String rawShortcut) =>
    ShortcutSignature.parse(rawShortcut)?.canonical;

/// 一条绑定声明。构造时立刻解析，[isValid] 为 false 表示注册会被拒绝。
class ShortcutBinding {
  ShortcutBinding({
    required this.bindingId,
    required this.shortcut,
    this.allowExtraModifiers = false,
    this.allowInTextInput = false,
    this.repeatable = false,
  }) : signature = ShortcutSignature.parse(shortcut);

  final String bindingId;

  /// 原始文案，保留下来便于报错与调试。
  final String shortcut;

  /// 允许事件带有额外修饰键（默认不允许，防"坑一/坑二"）。
  final bool allowExtraModifiers;

  /// 文本输入态下是否仍然生效（Escape 无论如何都放行）。
  final bool allowInTextInput;

  /// 是否接受长按重复事件。
  final bool repeatable;

  final ShortcutSignature? signature;

  bool get isValid => bindingId.trim().isNotEmpty && signature != null;

  String get canonical => signature?.canonical ?? '';

  String? get key => signature?.key;

  int get modifierCount => signature?.modifierCount ?? 0;

  @override
  String toString() => 'ShortcutBinding($bindingId: $canonical)';
}

/// 一次按键事件。修饰键状态由调用方给出，加上路由器内部维护的按下集合。
class ShortcutEvent {
  const ShortcutEvent({
    required this.key,
    required this.nowMs,
    this.ctrl = false,
    this.alt = false,
    this.shift = false,
    this.meta = false,
    this.isRepeat = false,
  });

  final String key;
  final double nowMs;
  final bool ctrl;
  final bool alt;
  final bool shift;
  final bool meta;
  final bool isRepeat;
}

/// 命中结果。未命中返回 null。
class ShortcutMatch {
  const ShortcutMatch({
    required this.scopeId,
    required this.bindingId,
    required this.isRepeat,
  });

  final String scopeId;
  final String bindingId;
  final bool isRepeat;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is ShortcutMatch &&
        other.scopeId == scopeId &&
        other.bindingId == bindingId &&
        other.isRepeat == isRepeat;
  }

  @override
  int get hashCode => Object.hash(scopeId, bindingId, isRepeat);

  @override
  String toString() => 'ShortcutMatch($scopeId/$bindingId, repeat: $isRepeat)';
}

/// 注册结果。
class RegistrationResult {
  const RegistrationResult._({
    required this.ok,
    required this.accepted,
    required this.rejected,
    this.reason,
  });

  const RegistrationResult.success(int accepted, List<String> rejected)
      : this._(ok: true, accepted: accepted, rejected: rejected);

  const RegistrationResult.failure(String reason)
      : this._(
          ok: false,
          accepted: 0,
          rejected: const <String>[],
          reason: reason,
        );

  final bool ok;

  /// 本批真正写入的条数（整批回滚时为 0）。
  final int accepted;

  /// 因与既有绑定冲突而被跳过的规范串。
  final List<String> rejected;

  /// 失败原因；成功时为 null。
  final String? reason;

  @override
  String toString() => 'RegistrationResult(ok: $ok, accepted: $accepted, '
      'rejected: $rejected, reason: $reason)';
}

/// 计数器快照。
class ShortcutStats {
  const ShortcutStats({
    required this.keyDownEvents,
    required this.dispatched,
    required this.swallowedByTextInput,
    required this.blockedByModal,
    required this.misses,
    required this.repeatEvents,
    required this.repeatsDispatched,
    required this.repeatsSuppressed,
    required this.repeatsIgnored,
    required this.duplicates,
    required this.badPops,
    required this.badRegistrations,
    required this.invalidInputs,
  });

  final int keyDownEvents;
  final int dispatched;
  final int swallowedByTextInput;
  final int blockedByModal;
  final int misses;

  final int repeatEvents;
  final int repeatsDispatched;
  final int repeatsSuppressed;
  final int repeatsIgnored;

  final int duplicates;
  final int badPops;
  final int badRegistrations;
  final int invalidInputs;

  /// 非重复事件的分类必须完整覆盖 `keyDownEvents`。
  bool get dispatchInvariantHolds =>
      dispatched + swallowedByTextInput + blockedByModal + misses ==
      keyDownEvents;

  /// 重复事件的分类同样必须是完整划分。
  bool get repeatInvariantHolds =>
      repeatsDispatched + repeatsSuppressed + repeatsIgnored == repeatEvents;

  /// 计数含重复触发的"真命中"总数。
  int get dispatchedIncludingRepeats => dispatched + repeatsDispatched;

  @override
  String toString() => 'ShortcutStats(events: $keyDownEvents, '
      'dispatched: $dispatched, swallowed: $swallowedByTextInput, '
      'blocked: $blockedByModal, misses: $misses, repeats: $repeatEvents/'
      '$repeatsDispatched/$repeatsSuppressed/$repeatsIgnored, '
      'duplicates: $duplicates, badPops: $badPops, '
      'badRegistrations: $badRegistrations, invalidInputs: $invalidInputs)';
}

class _Entry {
  _Entry({required this.binding, required this.seq});

  ShortcutBinding binding;

  /// 注册序号，用于"同修饰键数量"时保持先注册优先。
  final int seq;
}

class _Scope {
  _Scope({required this.id, required this.modal, required this.serial});

  final String id;
  final bool modal;
  final int serial;
  final List<_Entry> entries = <_Entry>[];
}

class _Lookup {
  const _Lookup._({
    this.entry,
    this.scopeId,
    this.triggerKey,
    this.blockedByModal = false,
    this.textInputBlocked = false,
  });

  const _Lookup.miss() : this._();

  static const _Lookup blocked = _Lookup._(blockedByModal: true);

  final _Entry? entry;
  final String? scopeId;
  final String? triggerKey;
  final bool blockedByModal;
  final bool textInputBlocked;
}

/// 快捷键路由器。
///
/// 典型用法：
/// ```dart
/// final router = ShortcutRouter(platform: ShortcutPlatform.macOS);
/// router.pushScope('player');
/// router.register('player', ShortcutBinding(bindingId: 'playPause', shortcut: 'Space'));
/// final match = router.keyDown(ShortcutEvent(key: ' ', nowMs: clock()));
/// ```
class ShortcutRouter {
  ShortcutRouter({
    this.platform = ShortcutPlatform.generic,
    int repeatMinMs = 33,
  }) : repeatMinMs = repeatMinMs < 0 ? 0 : repeatMinMs;

  final ShortcutPlatform platform;

  /// 相邻两次触发的允许最小间隔（毫秒）。
  final int repeatMinMs;

  final List<_Scope> _scopes = <_Scope>[];
  final Set<String> _pressedKeys = <String>{};

  /// 每条绑定的上次触发时间，key 为 `作用域序号#规范串`。
  final Map<String, double> _lastTriggerAtMs = <String, double>{};

  bool _textInputFocused = false;
  int _scopeSerial = 0;
  int _bindingSerial = 0;

  int _keyDownEvents = 0;
  int _dispatched = 0;
  int _swallowedByTextInput = 0;
  int _blockedByModal = 0;
  int _misses = 0;
  int _repeatEvents = 0;
  int _repeatsDispatched = 0;
  int _repeatsSuppressed = 0;
  int _repeatsIgnored = 0;
  int _duplicates = 0;
  int _badPops = 0;
  int _badRegistrations = 0;
  int _invalidInputs = 0;

  ShortcutStats get stats => ShortcutStats(
        keyDownEvents: _keyDownEvents,
        dispatched: _dispatched,
        swallowedByTextInput: _swallowedByTextInput,
        blockedByModal: _blockedByModal,
        misses: _misses,
        repeatEvents: _repeatEvents,
        repeatsDispatched: _repeatsDispatched,
        repeatsSuppressed: _repeatsSuppressed,
        repeatsIgnored: _repeatsIgnored,
        duplicates: _duplicates,
        badPops: _badPops,
        badRegistrations: _badRegistrations,
        invalidInputs: _invalidInputs,
      );

  List<String> get scopeIds =>
      List<String>.unmodifiable(_scopes.map((_Scope scope) => scope.id));

  int get scopeDepth => _scopes.length;

  bool get textInputFocused => _textInputFocused;

  Set<String> get pressedKeys => Set<String>.unmodifiable(_pressedKeys);

  bool get topIsModal => _scopes.isNotEmpty && _scopes.last.modal;

  // ---------------------------------------------------------------- 作用域

  /// 压栈。空 id 或重复 id 一律拒绝并计数（不抛异常、不动栈）。
  bool pushScope(String id, {bool modal = false}) {
    final String trimmed = id.trim();
    if (trimmed.isEmpty) {
      _invalidInputs++;
      return false;
    }
    if (_scopeById(trimmed) != null) {
      _invalidInputs++;
      return false;
    }
    _scopes.add(
      _Scope(id: trimmed, modal: modal, serial: _scopeSerial++),
    );
    return true;
  }

  /// 按 id 出栈。找不到就返回 false、`badPops++`，绝不误弹栈顶。
  bool popScope(String id) {
    final String trimmed = id.trim();
    if (trimmed.isEmpty) {
      _badPops++;
      return false;
    }
    for (int i = _scopes.length - 1; i >= 0; i--) {
      if (_scopes[i].id == trimmed) {
        _scopes.removeAt(i);
        return true;
      }
    }
    _badPops++;
    return false;
  }

  void clearScopes() {
    _scopes.clear();
  }

  // ---------------------------------------------------------------- 注册

  RegistrationResult register(String scopeId, ShortcutBinding binding) {
    final _Scope? scope = _scopeById(scopeId);
    if (scope == null) {
      _badRegistrations++;
      return RegistrationResult.failure('unknown scope: ${scopeId.trim()}');
    }
    if (!binding.isValid) {
      _badRegistrations++;
      return RegistrationResult.failure(_invalidReason(binding));
    }
    if (_containsCanonical(scope, binding.canonical)) {
      // 先注册者胜出；"后来者覆盖"会让行为随初始化顺序漂移。
      _duplicates++;
      return RegistrationResult.failure(
          'duplicate binding: ${binding.canonical}');
    }
    scope.entries.add(_Entry(binding: binding, seq: _bindingSerial++));
    return RegistrationResult.success(1, const <String>[]);
  }

  /// 原子批量注册：只要有一条语法非法，整批不生效。
  RegistrationResult registerAll(
    String scopeId,
    List<ShortcutBinding> bindings,
  ) {
    final _Scope? scope = _scopeById(scopeId);
    if (scope == null) {
      _badRegistrations++;
      return RegistrationResult.failure('unknown scope: ${scopeId.trim()}');
    }
    if (bindings.isEmpty) {
      _badRegistrations++;
      return RegistrationResult.failure('empty batch');
    }
    final Set<String> seen = <String>{};
    for (final ShortcutBinding binding in bindings) {
      if (!binding.isValid) {
        _badRegistrations++;
        return RegistrationResult.failure(_invalidReason(binding));
      }
      if (!seen.add(binding.canonical)) {
        _badRegistrations++;
        return RegistrationResult.failure(
          'duplicate within batch: ${binding.canonical}',
        );
      }
    }
    int accepted = 0;
    final List<String> rejected = <String>[];
    for (final ShortcutBinding binding in bindings) {
      if (_containsCanonical(scope, binding.canonical)) {
        _duplicates++;
        rejected.add(binding.canonical);
        continue;
      }
      scope.entries.add(_Entry(binding: binding, seq: _bindingSerial++));
      accepted++;
    }
    return RegistrationResult.success(accepted, rejected);
  }

  /// 显式替换：命中同规范串则原位替换，否则追加。
  bool replaceBinding(String scopeId, ShortcutBinding binding) {
    final _Scope? scope = _scopeById(scopeId);
    if (scope == null || !binding.isValid) {
      _badRegistrations++;
      return false;
    }
    for (int i = 0; i < scope.entries.length; i++) {
      if (scope.entries[i].binding.canonical == binding.canonical) {
        scope.entries[i] = _Entry(
          binding: binding,
          seq: scope.entries[i].seq,
        );
        return true;
      }
    }
    scope.entries.add(_Entry(binding: binding, seq: _bindingSerial++));
    return true;
  }

  // ---------------------------------------------------------------- 输入态

  void setTextInputFocused(bool focused) {
    _textInputFocused = focused;
  }

  // ---------------------------------------------------------------- 事件

  ShortcutMatch? keyDown(ShortcutEvent event) {
    final bool timeValid = event.nowMs.isFinite;
    if (!timeValid) {
      _invalidInputs++;
    }
    final double now = timeValid ? event.nowMs : 0.0;

    final String? key = _canonicalKeyToken(event.key);
    if (key == null) {
      _invalidInputs++;
      if (event.isRepeat) {
        _repeatEvents++;
        _repeatsIgnored++;
      } else {
        _keyDownEvents++;
        _misses++;
      }
      return null;
    }

    // 先记录按下集合：修饰键自己也要在里面，否则"按住 Ctrl 再按 K"会漏。
    _pressedKeys.add(key);

    final Set<_PhysicalModifier> active = _activeModifiers(event);
    final _Lookup lookup = _lookup(active, key);

    if (event.isRepeat) {
      return _handleRepeat(lookup, now);
    }

    _keyDownEvents++;
    final _Entry? entry = lookup.entry;
    if (entry == null) {
      if (lookup.blockedByModal) {
        _blockedByModal++;
      } else {
        _misses++;
      }
      return null;
    }
    if (lookup.textInputBlocked) {
      _swallowedByTextInput++;
      return null;
    }
    final String? triggerKey = lookup.triggerKey;
    if (triggerKey != null) {
      _lastTriggerAtMs[triggerKey] = now;
    }
    _dispatched++;
    return ShortcutMatch(
      scopeId: lookup.scopeId ?? '',
      bindingId: entry.binding.bindingId,
      isRepeat: false,
    );
  }

  void keyUp({required String key}) {
    final String? canonical = _canonicalKeyToken(key);
    if (canonical == null) {
      _invalidInputs++;
      return;
    }
    _pressedKeys.remove(canonical);
  }

  /// 失焦清理：清按下集合与上次触发时间，否则"按着 Ctrl 切窗口"回来会幽灵触发。
  void onFocusLost() {
    _pressedKeys.clear();
    _lastTriggerAtMs.clear();
  }

  // ---------------------------------------------------------------- 内部

  ShortcutMatch? _handleRepeat(_Lookup lookup, double now) {
    _repeatEvents++;
    final _Entry? entry = lookup.entry;
    if (entry == null || lookup.blockedByModal) {
      _repeatsIgnored++;
      return null;
    }
    if (lookup.textInputBlocked) {
      _repeatsIgnored++;
      return null;
    }
    if (!entry.binding.repeatable) {
      // 首次按下已经触发过，重复事件必须丢掉。
      _repeatsIgnored++;
      return null;
    }
    final String? triggerKey = lookup.triggerKey;
    if (triggerKey == null) {
      _repeatsIgnored++;
      return null;
    }
    final double? last = _lastTriggerAtMs[triggerKey];
    if (last != null && now - last < repeatMinMs) {
      _repeatsSuppressed++;
      return null;
    }
    _lastTriggerAtMs[triggerKey] = now;
    _repeatsDispatched++;
    return ShortcutMatch(
      scopeId: lookup.scopeId ?? '',
      bindingId: entry.binding.bindingId,
      isRepeat: true,
    );
  }

  _Lookup _lookup(Set<_PhysicalModifier> active, String key) {
    bool shadowed = false;
    for (int i = _scopes.length - 1; i >= 0; i--) {
      final _Scope scope = _scopes[i];
      final _Entry? entry = _bestMatch(scope, active, key);
      if (!shadowed) {
        if (entry != null) {
          final bool blocked = _textInputFocused &&
              !entry.binding.allowInTextInput &&
              key != _escapeKey;
          return _Lookup._(
            entry: entry,
            scopeId: scope.id,
            triggerKey: '${scope.serial}#${entry.binding.canonical}',
            textInputBlocked: blocked,
          );
        }
      } else if (entry != null) {
        // 遮罩下方本来能命中：计入 blockedByModal，但绝不派发。
        return _Lookup.blocked;
      }
      if (scope.modal) {
        shadowed = true;
      }
    }
    return const _Lookup.miss();
  }

  /// 同一作用域内：修饰键数量多者优先，同数量则先注册者优先。
  _Entry? _bestMatch(
    _Scope scope,
    Set<_PhysicalModifier> active,
    String key,
  ) {
    _Entry? best;
    for (final _Entry entry in scope.entries) {
      final ShortcutSignature? signature = entry.binding.signature;
      if (signature == null || signature.key != key) {
        continue;
      }
      if (!signature.matches(
        active,
        allowExtraModifiers: entry.binding.allowExtraModifiers,
        platform: platform,
      )) {
        continue;
      }
      if (best == null) {
        best = entry;
        continue;
      }
      final ShortcutSignature bestSignature = best.binding.signature!;
      if (signature.modifierCount > bestSignature.modifierCount) {
        best = entry;
      } else if (signature.modifierCount == bestSignature.modifierCount &&
          entry.seq < best.seq) {
        best = entry;
      }
    }
    return best;
  }

  Set<_PhysicalModifier> _activeModifiers(ShortcutEvent event) {
    final bool ctrlDown = event.ctrl || _pressedHas(_PhysicalModifier.ctrl);
    final bool altDown = event.alt || _pressedHas(_PhysicalModifier.alt);
    final bool shiftDown = event.shift || _pressedHas(_PhysicalModifier.shift);
    final bool metaDown = event.meta || _pressedHas(_PhysicalModifier.meta);

    final Set<_PhysicalModifier> active = <_PhysicalModifier>{};
    if (ctrlDown) {
      active.add(_PhysicalModifier.ctrl);
    }
    if (altDown) {
      active.add(_PhysicalModifier.alt);
    }
    if (shiftDown) {
      active.add(_PhysicalModifier.shift);
    }
    if (metaDown) {
      active.add(_PhysicalModifier.meta);
    }
    return active;
  }

  bool _pressedHas(_PhysicalModifier target) {
    for (final String key in _pressedKeys) {
      if (_physicalModifierOfKey(key) == target) {
        return true;
      }
    }
    return false;
  }

  _Scope? _scopeById(String id) {
    final String trimmed = id.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    for (int i = _scopes.length - 1; i >= 0; i--) {
      if (_scopes[i].id == trimmed) {
        return _scopes[i];
      }
    }
    return null;
  }

  bool _containsCanonical(_Scope scope, String canonical) {
    for (final _Entry entry in scope.entries) {
      if (entry.binding.canonical == canonical) {
        return true;
      }
    }
    return false;
  }

  String _invalidReason(ShortcutBinding binding) {
    if (binding.bindingId.trim().isEmpty) {
      return 'empty bindingId';
    }
    if (binding.shortcut.trim().isEmpty) {
      return 'empty shortcut';
    }
    return 'invalid shortcut: ${binding.shortcut}';
  }
}
