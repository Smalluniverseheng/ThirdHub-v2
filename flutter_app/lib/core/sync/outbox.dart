// file: lib/core/sync/outbox.dart

// 纯逻辑出站队列：不联网、不开 Timer、不 await。
// 发送由调用方驱动：takeBatch 取一批 -> ack / fail 回报。
// 四条硬约束：能合并、有幂等键、保序（失败插回原位）、同目标互斥（同 mergeKey 同时只有一条在飞）。

enum OpKind { like, unlike, favorite, unfavorite, progress }

/// 一条出站操作。payload 只放该操作自己的业务字段。
class OutboxOp {
  const OutboxOp({
    required this.id,
    required this.mergeKey,
    required this.kind,
    required this.payload,
    this.attempts = 0,
    this.seq = 0,
  });

  /// 客户端生成的幂等键，全局唯一。
  final String id;

  /// 同 key 可合并；空串 = 永不合并。
  final String mergeKey;

  final OpKind kind;
  final Map<String, Object?> payload;

  /// 已失败次数。
  final int attempts;

  /// 本地出站序（1 起）。合并不改变它，重试也不改变它。
  final int seq;

  OutboxOp copyWith({int? attempts, int? seq}) {
    return OutboxOp(
      id: id,
      mergeKey: mergeKey,
      kind: kind,
      payload: payload,
      attempts: attempts ?? this.attempts,
      seq: seq ?? this.seq,
    );
  }

  Map<String, Object?> _encode(bool flying) {
    return <String, Object?>{
      'id': id,
      'mergeKey': mergeKey,
      'kind': kind.index,
      'payload': Map<String, Object?>.of(payload),
      'attempts': attempts,
      'seq': seq,
      'inflight': flying,
    };
  }

  @override
  String toString() =>
      'OutboxOp(id: $id, mergeKey: "$mergeKey", kind: $kind, attempts: $attempts, seq: $seq)';
}

/// 计数快照。取值全部来自计数器与当前列表长度，不是一个独立累加的状态机。
class OutboxStats {
  const OutboxStats({
    required this.enqueued,
    required this.appended,
    required this.merged,
    required this.duplicates,
    required this.rejected,
    required this.ack,
    required this.failed,
    required this.dead,
    required this.ignored,
    required this.live,
  });

  /// enqueue 调用次数（无论结果）。
  final int enqueued;

  /// 真正追加进 pending 的次数。
  final int appended;

  /// 合并命中次数。
  final int merged;

  /// id 已存在（pending / inflight / dead）被挡掉的次数。
  final int duplicates;

  /// id 为空或被容量挡掉的次数。
  final int rejected;

  /// ack 成功次数。
  final int ack;

  /// fail 命中 inflight 的次数（三条分支都算）。
  final int failed;

  /// 进入 dead 的条数。
  final int dead;

  /// ack / fail 打在不存在的 id 上的次数。
  final int ignored;

  /// 当前 pending + inflight。
  final int live;

  @override
  String toString() => 'OutboxStats(enqueued: $enqueued, appended: $appended, '
      'merged: $merged, duplicates: $duplicates, rejected: $rejected, '
      'ack: $ack, failed: $failed, dead: $dead, ignored: $ignored, live: $live)';
}

class Outbox {
  Outbox({this.maxSize = 200, this.maxAttempts = 3});

  /// pending + inflight 的容量上限；<= 0 表示不限。
  final int maxSize;

  /// 失败上限；<= 0 按 1。判定是 `attempts + 1 >= maxAttempts`。
  final int maxAttempts;

  /// seq 升序。
  final List<OutboxOp> _pending = <OutboxOp>[];

  /// 终态，只进不出。
  final List<OutboxOp> _dead = <OutboxOp>[];

  /// id -> op。同 mergeKey 在 inflight 里至多一条。
  final Map<String, OutboxOp> _inflight = <String, OutboxOp>{};

  /// 在飞条目的非空 mergeKey 集合，用来 O(1) 判断"是否已在飞"。
  final Set<String> _inflightKeys = <String>{};

  /// pending / inflight / dead 里出现过的所有 id，重复判定用。
  final Set<String> _ids = <String>{};

  int _lastSeq = 0;

  int _enqueued = 0;
  int _appended = 0;
  int _merged = 0;
  int _duplicates = 0;
  int _rejected = 0;
  int _acked = 0;
  int _failed = 0;
  int _deadCount = 0;
  int _ignored = 0;

  // ---------------------------------------------------------------- 写入

  /// 判定顺序锁死：空 id -> 重复 id -> 容量 -> 合并 -> 追加。
  /// 返回 true 表示队列内容真的变了（追加或合并）。
  bool enqueue(OutboxOp op) {
    _enqueued += 1;

    // a) 空 id：连幂等键都没有，直接拒。
    if (op.id.isEmpty) {
      _rejected += 1;
      return false;
    }

    // b) 必须早于容量判定：重复 id 不是"新操作"。
    if (_ids.contains(op.id)) {
      _duplicates += 1;
      return false;
    }

    // c) 容量：pending + inflight 已满则不收。
    final int cap = maxSize;
    if (cap > 0 && _pending.length + _inflight.length >= cap) {
      _rejected += 1;
      return false;
    }

    // d) 合并：同 key 在 pending 且不在 inflight 才允许合。
    if (op.mergeKey.isNotEmpty && !_inflightKeys.contains(op.mergeKey)) {
      final int index = _indexOfMergeKey(op.mergeKey);
      if (index >= 0) {
        final OutboxOp old = _pending[index];
        // 只换内容，原 seq 与原 attempts 原样保留：合并既不新分配序号，也不清零重试计数。
        _pending[index] = OutboxOp(
          id: op.id,
          mergeKey: old.mergeKey,
          kind: op.kind,
          payload: op.payload,
          attempts: old.attempts,
          seq: old.seq,
        );
        _ids.remove(old.id);
        _ids.add(op.id);
        _merged += 1;
        return true;
      }
    }

    // 追加：只有这里才递增 _lastSeq。
    _lastSeq += 1;
    final OutboxOp stored = OutboxOp(
      id: op.id,
      mergeKey: op.mergeKey,
      kind: op.kind,
      payload: op.payload,
      attempts: op.attempts < 0 ? 0 : op.attempts,
      seq: _lastSeq,
    );
    _pending.add(stored);
    _ids.add(stored.id);
    _appended += 1;
    return true;
  }

  /// 按 seq 升序取一批，摘进 inflight。
  /// 同 mergeKey 在整批内至多一条；已在飞的同 key 条目跳过但继续看后面的。
  List<OutboxOp> takeBatch(int max) {
    if (max <= 0) {
      return const <OutboxOp>[];
    }
    final List<OutboxOp> picked = <OutboxOp>[];
    final Set<String> keysInBatch = <String>{};

    int i = 0;
    while (i < _pending.length && picked.length < max) {
      final OutboxOp op = _pending[i];
      if (op.mergeKey.isNotEmpty) {
        // 已在飞 -> 跳过；本批已取过同 key -> 跳过。都不为它空等。
        if (_inflightKeys.contains(op.mergeKey) || !keysInBatch.add(op.mergeKey)) {
          i += 1;
          continue;
        }
      }
      _pending.removeAt(i);
      _inflight[op.id] = op;
      if (op.mergeKey.isNotEmpty) {
        _inflightKeys.add(op.mergeKey);
      }
      picked.add(op);
      // 不递增 i：removeAt 之后后面的元素前移了。
    }
    return List<OutboxOp>.unmodifiable(picked);
  }

  void ack(String id) {
    final OutboxOp? op = _inflight.remove(id);
    if (op == null) {
      _ignored += 1;
      return;
    }
    if (op.mergeKey.isNotEmpty) {
      _inflightKeys.remove(op.mergeKey);
    }
    // 已成功送达，id 不再被占用（dead 才永久占位）。
    _ids.remove(id);
    _acked += 1;
  }

  void fail(String id, {required bool retryable}) {
    final OutboxOp? op = _inflight.remove(id);
    if (op == null) {
      _ignored += 1;
      return;
    }
    if (op.mergeKey.isNotEmpty) {
      _inflightKeys.remove(op.mergeKey);
    }
    _failed += 1;

    final int limit = maxAttempts <= 0 ? 1 : maxAttempts;

    if (!retryable) {
      _dead.add(op);
      _deadCount += 1;
      return;
    }

    if (op.attempts + 1 >= limit) {
      _dead.add(op);
      _deadCount += 1;
      return;
    }

    // 插回原位：seq 不变，否则"取消收藏"会跑到"收藏"前面。
    final OutboxOp retried = op.copyWith(attempts: op.attempts + 1);
    int insertAt = 0;
    while (insertAt < _pending.length && _pending[insertAt].seq < retried.seq) {
      insertAt += 1;
    }
    _pending.insert(insertAt, retried);
  }

  // ---------------------------------------------------------------- 查询

  List<OutboxOp> get pending => List<OutboxOp>.unmodifiable(_pending);

  List<OutboxOp> get dead => List<OutboxOp>.unmodifiable(_dead);

  Set<String> get inflight => Set<String>.unmodifiable(_inflight.keys);

  OutboxStats get stats => OutboxStats(
        enqueued: _enqueued,
        appended: _appended,
        merged: _merged,
        duplicates: _duplicates,
        rejected: _rejected,
        ack: _acked,
        failed: _failed,
        dead: _deadCount,
        ignored: _ignored,
        live: _pending.length + _inflight.length,
      );

  // ---------------------------------------------------------------- 持久化

  /// pending 与 inflight 都要落盘。漏掉 inflight = 重启后那条操作凭空消失。
  /// 输出按全局 seq 升序（两条流归并），这样 restore 的"严格递增"校验不会误判成需要重编号。
  Map<String, Object?> snapshot() {
    final List<OutboxOp> flying = _inflight.values.toList();
    flying.sort((OutboxOp a, OutboxOp b) => a.seq.compareTo(b.seq));

    final List<Map<String, Object?>> ops = <Map<String, Object?>>[];
    int i = 0;
    int j = 0;
    while (i < _pending.length || j < flying.length) {
      final bool takePending;
      if (i >= _pending.length) {
        takePending = false;
      } else if (j >= flying.length) {
        takePending = true;
      } else {
        takePending = _pending[i].seq <= flying[j].seq;
      }
      if (takePending) {
        ops.add(_pending[i]._encode(false));
        i += 1;
      } else {
        ops.add(flying[j]._encode(true));
        j += 1;
      }
    }

    return <String, Object?>{
      'v': 1,
      'ops': ops,
    };
  }

  static Outbox restore(
    Map<String, Object?> data, {
    int maxSize = 200,
    int maxAttempts = 3,
  }) {
    final Outbox box = Outbox(maxSize: maxSize, maxAttempts: maxAttempts);
    final Object? rawOps = data['ops'];
    if (rawOps is! List) {
      return box;
    }

    final List<OutboxOp> parsed = <OutboxOp>[];
    final List<bool> flying = <bool>[];
    final Set<String> seenIds = <String>{};

    for (final Object? raw in rawOps) {
      if (raw is! Map) {
        continue;
      }
      final Object? rawId = raw['id'];
      final String id = rawId is String ? rawId : '';
      // 空 id 没有幂等键，丢弃；重复 id 只留第一条。
      if (id.isEmpty || !seenIds.add(id)) {
        continue;
      }

      final Object? rawMergeKey = raw['mergeKey'];
      final String mergeKey = rawMergeKey is String ? rawMergeKey : '';

      final Object? rawAttempts = raw['attempts'];
      int attempts = rawAttempts is int ? rawAttempts : 0;
      if (attempts < 0) {
        attempts = 0;
      }

      final Object? rawSeq = raw['seq'];
      final int seq = rawSeq is int ? rawSeq : 0;

      parsed.add(OutboxOp(
        id: id,
        mergeKey: mergeKey,
        kind: _kindOf(raw['kind']),
        payload: _payloadOf(raw['payload']),
        attempts: attempts,
        seq: seq,
      ));
      flying.add(raw['inflight'] == true);
    }

    // seq 必须严格递增且都 >= 1；否则整表按数组顺序重编号 1..n（部分重编号会撞号）。
    bool ordered = true;
    for (int i = 0; i < parsed.length; i += 1) {
      final int seq = parsed[i].seq;
      if (seq <= 0) {
        ordered = false;
        break;
      }
      if (i > 0 && seq <= parsed[i - 1].seq) {
        ordered = false;
        break;
      }
    }

    for (int i = 0; i < parsed.length; i += 1) {
      final OutboxOp op = parsed[i];
      final OutboxOp stored = ordered ? op : op.copyWith(seq: i + 1);
      box._ids.add(stored.id);
      if (flying[i]) {
        box._inflight[stored.id] = stored;
        if (stored.mergeKey.isNotEmpty) {
          box._inflightKeys.add(stored.mergeKey);
        }
      } else {
        box._pending.add(stored);
      }
    }

    // 计数器回到"已追加 N 条"的初态，三条恒等式在恢复后依然成立。
    box._lastSeq = parsed.isEmpty
        ? 0
        : (ordered ? parsed[parsed.length - 1].seq : parsed.length);
    box._appended = parsed.length;
    box._enqueued = parsed.length;

    return box;
  }

  // ---------------------------------------------------------------- 内部

  int _indexOfMergeKey(String mergeKey) {
    for (int i = 0; i < _pending.length; i += 1) {
      if (_pending[i].mergeKey == mergeKey) {
        return i;
      }
    }
    return -1;
  }

  static OpKind _kindOf(Object? raw) {
    if (raw is int && raw >= 0 && raw < OpKind.values.length) {
      return OpKind.values[raw];
    }
    return OpKind.progress;
  }

  static Map<String, Object?> _payloadOf(Object? raw) {
    if (raw is! Map) {
      return <String, Object?>{};
    }
    final Map<String, Object?> out = <String, Object?>{};
    for (final Object? key in raw.keys) {
      if (key is String) {
        out[key] = raw[key];
      }
    }
    return out;
  }
}
