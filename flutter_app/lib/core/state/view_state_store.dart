// file: lib/core/state/view_state_store.dart

import 'dart:async';
import 'dart:convert';

import 'view_anchor.dart';

/// 极简 KV 存储抽象。真实实现可以是 SharedPreferences、文件、内存。
abstract class StateStore {
  Future<Map<String, Object?>?> read(String slot);
  Future<void> write(String slot, Map<String, Object?> data);
  Future<void> delete(String slot);
}

/// 列表视图状态的持久化门面：带 schema 版本、TTL、容量治理、写入串行化与节流。
class ViewStateStore {
  ViewStateStore({
    required StateStore store,
    required int Function() nowMs,
    Duration ttl = const Duration(days: 3),
    int maxSlots = 40,
    int schemaVersion = 1,
    int minWriteIntervalMs = 500,
  })  : _store = store,
        _nowMs = nowMs,
        _ttlMs = ttl.inMilliseconds,
        _maxSlots = maxSlots,
        _schemaVersion = schemaVersion,
        _minWriteIntervalMs = minWriteIntervalMs;

  /// 落盘信封的三个固定字段，单测直接引用，避免魔法字符串。
  static const String schemaKey = '_schemaVersion';
  static const String savedAtKey = '_savedAtMs';
  static const String anchorKey = '_anchor';

  final StateStore _store;
  final int Function() _nowMs;
  final int _ttlMs;
  final int _maxSlots;
  final int _schemaVersion;
  final int _minWriteIntervalMs;

  /// slot -> 最后写入时间。只用于容量淘汰，不做访问计数。
  final Map<String, int> _savedAtBySlot = <String, int>{};

  /// 节流期间待落盘的锚点（同一 slot 保留最后一次）。
  final Map<String, ViewAnchor> _pending = <String, ViewAnchor>{};

  int _writes = 0;
  int _skips = 0;
  int _evictions = 0;

  /// 串行链。所有读写都挂在这条链上，保证同一 slot 的覆盖顺序可预测。
  Future<void> _chain = Future<void>.value();

  bool _scheduledRound = false;
  int? _lastWriteMs;
  Completer<void>? _round;

  int get writes => _writes;
  int get skips => _skips;
  int get evictions => _evictions;

  /// 仅调试与单测使用：当前被跟踪的 slot（按写入顺序）。
  List<String> get slots => List<String>.unmodifiable(_savedAtBySlot.keys);

  /// 立即写一个锚点（不节流）。写入前补 schemaVersion 与 savedAtMs。
  Future<void> save(String slot, ViewAnchor anchor) {
    return _serial<void>(() => _writeNow(slot, anchor));
  }

  /// 读一个锚点。判定顺序：不存在 -> schema -> TTL -> 筛选签名 -> 解析。
  Future<ViewAnchor?> load(
    String slot, {
    required String? currentFilterSignature,
    required int currentItemCount,
  }) {
    return _serial<ViewAnchor?>(() async {
      final Map<String, Object?>? raw = await _store.read(slot);
      if (raw == null) {
        return null;
      }

      final Object? schema = raw[schemaKey];
      if (schema != _schemaVersion) {
        // 字段结构已经变了，旧数据没有任何解读价值，直接丢。
        await _discard(slot);
        return null;
      }

      final Object? savedAt = raw[savedAtKey];
      if (savedAt is! int) {
        await _discard(slot);
        return null;
      }

      if (_nowMs() - savedAt > _ttlMs) {
        // 隔天的列表位置没有意义，甚至有害（用户早就忘了自己滚到哪）。
        await _discard(slot);
        return null;
      }

      final ViewAnchor? anchor = AnchorResolver.parse(_asMap(raw[anchorKey]));
      if (anchor == null) {
        // 旧版本脏数据：解析失败就当没有，并顺手清掉，避免每次启动都解析一遍垃圾。
        await _discard(slot);
        return null;
      }

      if (anchor.filterSignature != currentFilterSignature) {
        // 只返回 null，绝不删：用户可能只是切了一次筛选，切回来还要用这条锚点。
        return null;
      }

      // 让容量治理知道这个 slot 依然存在（进程重启后第一次读也能被 clearAll 覆盖）。
      _savedAtBySlot[slot] = savedAt;
      // currentItemCount 交给调用方 + AnchorResolver 使用：这里不做钳制，
      // 因为锚点的「落点」取决于 caller 手上真正的列表。
      return anchor;
    });
  }

  /// 节流写：窗口内多次调用只落最后一次，排程交给调用方注入的 [schedule]。
  ///
  /// 不写死 Timer：滚动场景通常要 postFrameCallback / SchedulerBinding 才能对齐帧。
  Future<void> saveThrottled(
    String slot,
    ViewAnchor anchor, {
    required bool Function(void Function()) schedule,
  }) {
    _pending[slot] = anchor;

    if (_scheduledRound) {
      // 已经有排程在飞，这次只是覆盖 pending，等那一轮统一落盘。
      _skips++;
      return _round?.future ?? Future<void>.value();
    }

    final int? last = _lastWriteMs;
    if (last != null && _nowMs() - last < _minWriteIntervalMs) {
      // 刚写过，窗口内不再排程；数据留在 _pending，由 flushPending / dispose 兜底。
      _skips++;
      return Future<void>.value();
    }

    return _armRound(schedule);
  }

  /// 把 _pending 里的锚点全部落盘（同一 slot 只写最后一次）。
  /// 页面 dispose 前必须 await 一次，否则滚动到一半退出就丢位置。
  Future<void> flushPending() {
    final Map<String, ViewAnchor> batch = Map<String, ViewAnchor>.of(_pending);
    _pending.clear();
    _scheduledRound = false;

    final Completer<void>? round = _round;
    _round = null;

    if (batch.isEmpty) {
      if (round != null && !round.isCompleted) {
        round.complete();
      }
      return Future<void>.value();
    }

    final Future<void> task = _serial<void>(() async {
      for (final MapEntry<String, ViewAnchor> entry in batch.entries) {
        await _writeNow(entry.key, entry.value);
      }
    });

    if (round != null) {
      task.then<void>(
        (void _) {
          if (!round.isCompleted) {
            round.complete();
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!round.isCompleted) {
            round.completeError(error, stack);
          }
        },
      );
    }
    return task;
  }

  Future<void> clearAll() {
    return _serial<void>(() async {
      final List<String> all = _savedAtBySlot.keys.toList();
      _pending.clear();
      _savedAtBySlot.clear();
      for (final String slot in all) {
        await _store.delete(slot);
      }
    });
  }

  /// 页面销毁时调用：先 flush，再返回。
  Future<void> dispose() => flushPending();

  Future<void> _writeNow(String slot, ViewAnchor anchor) async {
    final int now = _nowMs();
    final Map<String, Object?> payload = <String, Object?>{
      schemaKey: _schemaVersion,
      savedAtKey: now,
      anchorKey: anchor.copyWith(savedAtMs: now).toJson(),
    };
    await _store.write(slot, payload);
    _savedAtBySlot[slot] = now;
    _lastWriteMs = now;
    _writes++;
    await _evictIfNeeded();
  }

  /// 容量治理：按 savedAtMs 淘汰最旧，并真的删掉底层数据（否则底层会一直涨）。
  /// 只按时间、不做访问计数：列表位置「最近去过的」比「访问次数多的」更值得留。
  Future<void> _evictIfNeeded() async {
    if (_maxSlots <= 0) {
      return;
    }
    while (_savedAtBySlot.length > _maxSlots) {
      String? oldestSlot;
      int oldestAt = 0;
      for (final MapEntry<String, int> entry in _savedAtBySlot.entries) {
        if (oldestSlot == null || entry.value < oldestAt) {
          oldestSlot = entry.key;
          oldestAt = entry.value;
        }
      }
      if (oldestSlot == null) {
        return;
      }
      _savedAtBySlot.remove(oldestSlot);
      _evictions++;
      await _store.delete(oldestSlot);
    }
  }

  Future<void> _discard(String slot) async {
    await _store.delete(slot);
    _savedAtBySlot.remove(slot);
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final Future<T> result = _chain.then<T>((void _) => action());
    // 链本身必须吞掉异常，否则一次失败会让后续所有写入永远跑不起来。
    _chain = result.then<void>(
      (T _) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  Future<void> _armRound(bool Function(void Function()) schedule) {
    final Completer<void>? inflight = _round;
    if (inflight != null) {
      return inflight.future;
    }
    final Completer<void> completer = Completer<void>();
    _round = completer;
    _scheduledRound = true;

    final bool accepted = schedule(_onTick);
    if (!accepted) {
      // 排程被拒（例如已经是 dispose 之后的帧），宁可直接写，也不要丢数据。
      _scheduledRound = false;
      _round = null;
      return flushPending();
    }
    return completer.future;
  }

  void _onTick() {
    // flushPending 内部会复位 _scheduledRound 并把本轮 completer 收尾。
    flushPending();
  }

  static Map<String, Object?>? _asMap(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    return Map<String, Object?>.from(raw);
  }
}

/// 纯注入的 IO 实现：不 import dart:io / shared_preferences，读、写、清都交给调用方。
///
/// 因为 [readRaw] 是不带参数的整份读取，这里把全部 slot 组织成一个 JSON 文档：
/// `{"slots": {"<slot>": {...,"_anchor":{...}}}}`。调用方只需实现
/// 「读一个字符串 / 写一个字符串 / 清空」三件事，文件路径自己决定。
class IoStateStore implements StateStore {
  IoStateStore({
    required Future<String?> Function() readRaw,
    required Future<void> Function(String raw) writeRaw,
    required Future<void> Function() clear,
  })  : _readRaw = readRaw,
        _writeRaw = writeRaw,
        _clearRaw = clear;

  static const String _slotsKey = 'slots';

  final Future<String?> Function() _readRaw;
  final Future<void> Function(String raw) _writeRaw;
  final Future<void> Function() _clearRaw;

  /// 自己的串行链：read-modify-write 整份文档，不串行就会互相覆盖。
  Future<void> _writeChain = Future<void>.value();

  @override
  Future<Map<String, Object?>?> read(String slot) {
    return _enqueue<Map<String, Object?>?>(() async {
      final Map<String, Map<String, Object?>> doc = await _readDoc();
      return doc[slot];
    });
  }

  @override
  Future<void> write(String slot, Map<String, Object?> data) {
    return _enqueue<void>(() async {
      final Map<String, Map<String, Object?>> doc = await _readDoc();
      doc[slot] = data;
      await _writeRaw(jsonEncode(<String, Object?>{_slotsKey: doc}));
    });
  }

  @override
  Future<void> delete(String slot) {
    return _enqueue<void>(() async {
      final Map<String, Map<String, Object?>> doc = await _readDoc();
      if (doc.remove(slot) == null) {
        return;
      }
      await _writeRaw(jsonEncode(<String, Object?>{_slotsKey: doc}));
    });
  }

  /// 清空整份文档（由调用方决定底层是删文件还是清 key）。
  Future<void> clear() {
    return _enqueue<void>(() async {
      await _clearRaw();
    });
  }

  Future<Map<String, Map<String, Object?>>> _readDoc() async {
    final String? raw = await _readRaw();
    if (raw == null || raw.isEmpty) {
      return <String, Map<String, Object?>>{};
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return <String, Map<String, Object?>>{};
      }
      final Object? rawSlots = decoded[_slotsKey];
      if (rawSlots is! Map) {
        return <String, Map<String, Object?>>{};
      }
      final Map<String, Map<String, Object?>> out = <String, Map<String, Object?>>{};
      rawSlots.forEach((dynamic key, dynamic value) {
        if (key is String && value is Map) {
          out[key] = Map<String, Object?>.from(value);
        }
      });
      return out;
    } on FormatException {
      // 整份文件坏了：当空处理，下一次写入会重建，绝不抛给 UI。
      return <String, Map<String, Object?>>{};
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final Future<T> result = _writeChain.then<T>((void _) => action());
    _writeChain = result.then<void>(
      (T _) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }
}
