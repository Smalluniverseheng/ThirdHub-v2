// file: lib/core/play/shuffle_queue.dart

import 'dart:math';

enum RepeatMode { off, all, one }

/// 可复现洗牌播放队列：一轮不重复、回退后复位、歌单热对账。
///
/// 纯逻辑实现：不依赖 flutter / dart:io / DateTime.now()，
/// 随机性只来自 `Random(seed)` 形式的确定性实例。
class ShuffleQueue {
  ShuffleQueue({
    required List<String> trackIds,
    RepeatMode repeatMode = RepeatMode.all,
    int seed = 0,
    int maxHistory = 100,
  })  : _seed = seed,
        _repeatMode = repeatMode,
        _maxHistory = maxHistory <= 0 ? 1 : maxHistory {
    _pool = _normalize(trackIds);
    _upcoming = _shuffle(_pool, _seed);
  }

  final int _seed;
  final int _maxHistory;

  RepeatMode _repeatMode;
  late List<String> _pool;
  late List<String> _upcoming;
  String? _current;
  final List<String> _history = <String>[];

  bool _isExhausted = false;
  int _round = 0;

  int _nextCalls = 0;
  int _advances = 0;
  int _repeatOneReturns = 0;
  int _exhaustedNulls = 0;
  int _historyPushes = 0;
  int _historyDropped = 0;
  int _badTracks = 0;

  RepeatMode get repeatMode => _repeatMode;
  String? get current => _current;

  /// 待播队列（下一首是 [0]），不可变副本。
  List<String> get upcoming => List<String>.unmodifiable(_upcoming);

  /// 已播放历史，**最近的在最前**，不可变副本。
  List<String> get history => List<String>.unmodifiable(_history);

  /// 一轮走完且不循环。
  bool get isExhausted => _isExhausted;

  int get nextCalls => _nextCalls;
  int get advances => _advances;
  int get repeatOneReturns => _repeatOneReturns;
  int get exhaustedNulls => _exhaustedNulls;
  int get historyPushes => _historyPushes;
  int get historyDropped => _historyDropped;
  int get badTracks => _badTracks;
  int get round => _round;

  /// 当前队列快照（不可变）：current（非 null 时）+ upcoming。
  List<String> get orderPreview => List<String>.unmodifiable(
        <String>[if (_current != null) _current!, ..._upcoming],
      );

  /// 规则 1：归一化——丢空串（badTracks++）、重复 id 只认第一次出现，保输入序。
  List<String> _normalize(List<String> trackIds) {
    final seen = <String>{};
    final out = <String>[];
    for (final id in trackIds) {
      if (id.isEmpty) {
        _badTracks++;
        continue;
      }
      if (seen.add(id)) out.add(id);
    }
    return out;
  }

  /// 规则 2：可复现 Fisher–Yates。禁 List.shuffle / 无种子 Random。
  List<String> _shuffle(List<String> pool, int seed) {
    final list = List<String>.of(pool);
    final n = list.length;
    if (n <= 1) return list;
    final rnd = Random(seed);
    for (var i = n - 1; i > 0; i--) {
      final j = rnd.nextInt(i + 1);
      final tmp = list[i];
      list[i] = list[j];
      list[j] = tmp;
    }
    return list;
  }

  /// 规则 6：history 上限——超上限丢最旧（队尾）。
  void _pushHistory(String id) {
    _history.insert(0, id);
    _historyPushes++;
    while (_history.length > _maxHistory) {
      _history.removeLast();
      _historyDropped++;
    }
  }

  /// 规则 3b：弹出 upcoming 队首作为新 current，旧 current 压 history。
  String _advance() {
    final old = _current;
    _current = _upcoming.removeAt(0);
    if (old != null) _pushHistory(old);
    _advances++;
    return _current!;
  }

  /// 规则 3：播放下一首。判定顺序锁死 a -> b -> c。
  String? next() {
    _nextCalls++;

    // a. 单曲循环且有 current：原样返回，不动 upcoming、不写 history。
    if (_repeatMode == RepeatMode.one && _current != null) {
      _repeatOneReturns++;
      return _current;
    }

    // b. upcoming 非空：推进。
    if (_upcoming.isNotEmpty) {
      return _advance();
    }

    // c. upcoming 为空。
    if (_pool.isEmpty) {
      // 规则 11：空池 next() 返 null，不抛。
      _exhaustedNulls++;
      return null;
    }
    if (_repeatMode == RepeatMode.off) {
      // 规则 3c-off：返 null，isExhausted 置位，current 保持不变。
      _isExhausted = true;
      _exhaustedNulls++;
      return null;
    }

    // all（或 one 但尚无 current）：开新一轮。
    _round++;
    _upcoming = _shuffle(_pool, _seed + _round);
    // 保证不连着放同一首：新队首 == 上一轮最后一首（即 current）时，
    // 与队列中第一个不等于它的项交换。
    if (_pool.length >= 2 && _current != null && _upcoming.first == _current) {
      for (var j = 1; j < _upcoming.length; j++) {
        if (_upcoming[j] != _current) {
          final tmp = _upcoming[0];
          _upcoming[0] = _upcoming[j];
          _upcoming[j] = tmp;
          break;
        }
      }
    }
    // 回到 b。
    return _advance();
  }

  /// 规则 4：上一首。回退时把当前这首塞回 upcoming 队首，保证
  /// 紧接着的 next() 一定回到原处。空 history 一个字不改。
  ///
  /// 注：规则 7 恒等式要求 `history.length == historyPushes - historyDropped`
  /// 在任意操作序列后成立，因此本次从 history 弹出的这条计入 historyDropped。
  String? previous() {
    if (_history.isEmpty) return null;
    final prev = _history.removeAt(0);
    _historyDropped++;
    final cur = _current;
    if (cur != null) _upcoming.insert(0, cur);
    _current = prev;
    _isExhausted = false; // 规则 9：previous 成功复位。
    return prev;
  }

  /// 规则 5：手动点歌。
  bool jumpTo(String id) {
    if (id.isEmpty || !_pool.contains(id)) return false;
    if (id == _current) return true; // 幂等：状态不变，不重复写 history。
    final old = _current;
    if (old != null) _pushHistory(old);
    _current = id;
    _upcoming.removeWhere((e) => e == id); // 移除所有该 id。
    _isExhausted = false; // 规则 9：jumpTo 成功复位。
    return true;
  }

  /// 规则 8：歌单变更后的对账。
  void setTracks(List<String> trackIds) {
    final oldPool = _pool;
    final newPool = _normalize(trackIds);
    _pool = newPool;

    // current 不在新池 → 置 null，不自动补一首。
    if (_current != null && !newPool.contains(_current)) {
      _current = null;
    }
    // upcoming / history 过滤掉已不在池的 id（保序；history 过滤不算 dropped）。
    _upcoming = _upcoming.where(newPool.contains).toList();
    _history.removeWhere((id) => !newPool.contains(id));
    // 新池里不在旧池的 id 按顺序追加到 upcoming 尾部（不参与本轮洗牌）。
    for (final id in newPool) {
      if (!oldPool.contains(id)) _upcoming.add(id);
    }
    // 队列空了但池非空 → 用当前轮次的种子补一轮。
    if (_current == null && _upcoming.isEmpty && newPool.isNotEmpty) {
      _upcoming = _shuffle(newPool, _seed + _round);
    }
    // 池非空则复位 exhausted；池为空则保持（next() 会走 null 分支）。
    if (newPool.isNotEmpty) _isExhausted = false;
  }

  /// 规则 12：切模式。相同值 → 不改状态、不改计数。
  /// off -> all/one 且 exhausted 且池非空 → 仅复位，不立即开新一轮。
  void setRepeatMode(RepeatMode mode) {
    if (mode == _repeatMode) return;
    _repeatMode = mode;
    if (mode != RepeatMode.off && _isExhausted && _pool.isNotEmpty) {
      _isExhausted = false; // 规则 9/12：仅复位，round 此刻不变。
    }
  }
}
