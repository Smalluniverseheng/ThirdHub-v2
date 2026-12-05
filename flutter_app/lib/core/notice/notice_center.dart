// file: lib/core/notice/notice_center.dart
//
// 本地通知聚合与静默时段仲裁层。
// 纯 Dart、零依赖、不 import Flutter / dart:io / dart:ui，不碰任何日期与计时 API，
// 所有"现在"均由入参 nowMs 注入，因此同一条事件序列重放必然得到逐位相同的输出。
//
// 关键设计（Why）：
// 1) 入队判定顺序锁死为 脏输入 → 过期 → 同 key 覆盖 → 容量淘汰 → 追加，顺序不可交换；
//    过期必须先于覆盖，否则一条"早就该丢的老消息"会把队列里新鲜的同 key 项冲掉。
// 2) firstAtMs 是"这批等了多久"的唯一锚点，永不改写；覆盖只刷 lastAtMs/createdAtMs 与计数。
// 3) 静默时段用日内分钟判定，start > end 即跨零点，绝不用 date 差值。
// 4) 押后项放行仍要过限流闸门，避免醒来时一次弹 40 条。
// 5) 容量淘汰用三级全序比较器（priority 升序 → firstAtMs 升序 → key 升序），不依赖 Map 迭代顺序。

/// 通知重要度，数值越大越重要（与 [NoticePriority.index] 一致）。
enum NoticePriority {
  /// 低：广告、运营推送。
  low,

  /// 普通：普通会话消息。
  normal,

  /// 紧急：转账到账等必须立刻投递的事件。
  urgent,
}

/// 静默时段内该条通知的处理策略。
enum QuietPolicy {
  /// 押后：留在队列，静默结束后的第一次 flush 才放行（放行时仍受限流闸门约束）。
  hold,

  /// 丢弃：静默期内直接丢弃，计入 `droppedQuiet`。
  drop,

  /// 无视静默，立即投递。
  bypass,
}

/// 一条待仲裁的通知事件。
///
/// 除 [key] 之外的字段全部允许传脏值（null / NaN / Infinity / 越界数字 / 无法解释的对象），
/// 仲裁层负责降级：结构性不可解释 → `badInput`（不占容量），可解释但越界 → 降级并计 `sanitized`。
class NoticeSpec {
  /// 构造一条事件；所有字段都可省略，省略即脏值。
  const NoticeSpec({
    this.key,
    this.groupKey,
    this.priority,
    this.createdAtMs,
    this.ttlMs,
    this.quietPolicy,
  });

  /// 去重/覆盖身份。null 或全是空白字符 → 脏输入。
  final String? key;

  /// 限流分组合并身份。null 或空白时退化为 [key]（即"一个 key 一个组"）。
  final String? groupKey;

  /// 期望 [NoticePriority]；同时接受 0/1/2 与 'low'/'normal'/'urgent'（大小写不敏感）。
  final Object? priority;

  /// 期望有限 num（毫秒）。null / NaN / Infinity / 非数字 → 脏输入。
  final Object? createdAtMs;

  /// 期望 num（毫秒）。`<= 0`、null、NaN、Infinity、非数字 → 不过期。
  final Object? ttlMs;

  /// 期望 [QuietPolicy]；同时接受 0/1/2 与 'hold'/'drop'/'bypass'。
  final Object? quietPolicy;
}

/// 一次真实投递（一条横幅）。
///
/// [count] 是这条横幅要显示的"共 N 条"，[absorbedKeys] 是被合并进来、没有独立横幅的同组条目。
class NoticeDelivery {
  /// 构造一条投递记录；列表字段做防御性拷贝。
  NoticeDelivery({
    required this.id,
    required this.key,
    required this.groupKey,
    required this.priority,
    required this.count,
    required this.firstAtMs,
    required this.deliveredAtMs,
    required this.replaceCount,
    required List<String> absorbedKeys,
  }) : absorbedKeys = List<String>.unmodifiable(absorbedKeys);

  /// 投递句柄，交给 [NoticeCenter.land] 表示"这条已经落地"。
  final String id;

  /// 该横幅代表的 key（组内投递顺序里最优的那条的 key）。
  final String key;

  /// 限流分组身份。
  final String groupKey;

  /// 重要度。
  final NoticePriority priority;

  /// 需要显示的消息条数（含被合并的条目）。
  final int count;

  /// 这一批的首次到达时间（锚点，永不改写）。
  final int firstAtMs;

  /// 真正交给系统的那一刻。
  final int deliveredAtMs;

  /// 该条目被覆盖过多少次（跨覆盖累计）。
  final int replaceCount;

  /// 被合并进这条横幅、因而没有独立横幅的同组 key（升序）。
  final List<String> absorbedKeys;

  /// 这批消息从首次到达等到真正投递耗了多久。
  int get holdMs => deliveredAtMs - firstAtMs;

  /// 这条横幅实际结清的条目数（1 + 被合并条目数）。
  int get entryCount => 1 + absorbedKeys.length;
}

/// 一次推进入口调用的诊断结果。
///
/// 计数是本**次调用**的增量；累计值看 [NoticeCenter.stats]。
/// [heldKeys] 是调用结束后仍在"押后"视图里的 key（升序）。
class NoticeResult {
  /// 构造结果；列表字段不可变。
  NoticeResult({
    required List<NoticeDelivery> delivered,
    required List<String> heldKeys,
    required this.droppedQuiet,
    required this.droppedFull,
    required this.expired,
    required this.evicted,
    required List<String> evictedKeys,
    required this.coalesced,
    required this.replaced,
    required this.badInput,
    required this.sanitized,
    required this.clockWentBack,
  })  : delivered = List<NoticeDelivery>.unmodifiable(delivered),
        heldKeys = List<String>.unmodifiable(heldKeys),
        evictedKeys = List<String>.unmodifiable(evictedKeys);

  /// 本次真正投递出去的横幅（按投递全序排列）。
  final List<NoticeDelivery> delivered;

  /// 本次结束时仍是"押后"状态的 key（升序）。
  final List<String> heldKeys;

  /// 本次因静默 `drop` 策略丢弃的条目数。
  final int droppedQuiet;

  /// 本次因容量满且自身最不重要而丢弃的新条目数。
  final int droppedFull;

  /// 本次因 TTL 过期丢弃的条目数。
  final int expired;

  /// 本次因容量淘汰掉的旧条目数。
  final int evicted;

  /// 本次被淘汰的 key（升序）。
  final List<String> evictedKeys;

  /// 本次被合并进其它横幅、没有独立横幅的条目数。
  final int coalesced;

  /// 本次命中同 key 覆盖的次数。
  final int replaced;

  /// 本次脏输入事件数（另含 nowMs 非法的一次）。
  final int badInput;

  /// 本次降级字段数。
  final int sanitized;

  /// 本次是否检测到时钟回拨。
  final bool clockWentBack;

  /// 本次调用是否什么都没发生。
  bool get isNoop =>
      delivered.isEmpty &&
      droppedQuiet == 0 &&
      droppedFull == 0 &&
      expired == 0 &&
      evicted == 0 &&
      coalesced == 0 &&
      replaced == 0 &&
      badInput == 0;
}

/// 累计诊断快照，用于验证恒等式。
class NoticeStats {
  /// 构造快照。
  const NoticeStats({
    required this.received,
    required this.delivered,
    required this.held,
    required this.delivering,
    required this.active,
    required this.droppedQuiet,
    required this.droppedFull,
    required this.expired,
    required this.evicted,
    required this.coalesced,
    required this.replaced,
    required this.badInput,
    required this.sanitized,
  });

  /// 通过脏输入校验、真正进入过账本的条目数（覆盖走 [replaced]，不计这里）。
  final int received;

  /// 已投递条目数（被合并的条目也算已投递：它们的内容确实投出去了）。
  final int delivered;

  /// 当前押后条目数。
  final int held;

  /// 当前正在投递中的条目数。
  final int delivering;

  /// 当前可立即投递、只是还没 flush 的条目数。
  final int active;

  /// 累计静默丢弃。
  final int droppedQuiet;

  /// 累计容量满丢弃。
  final int droppedFull;

  /// 累计过期。
  final int expired;

  /// 累计淘汰。
  final int evicted;

  /// 累计被合并条目数。
  final int coalesced;

  /// 累计覆盖次数。
  final int replaced;

  /// 累计脏输入。
  final int badInput;

  /// 累计降级字段数。
  final int sanitized;

  /// 恒等式左侧。
  int get identityLeft => received;

  /// 恒等式右侧：每条进入账本的条目最终只能落进一个桶。
  int get identityRight =>
      delivered + held + droppedQuiet + droppedFull + expired + evicted;

  /// 恒等式是否成立。
  bool get identityHolds => identityLeft == identityRight;

  @override
  String toString() {
    return 'NoticeStats(received: $received, delivered: $delivered, held: $held, '
        'delivering: $delivering, active: $active, droppedQuiet: $droppedQuiet, '
        'droppedFull: $droppedFull, expired: $expired, evicted: $evicted, '
        'coalesced: $coalesced, replaced: $replaced, badInput: $badInput, '
        'sanitized: $sanitized, identityHolds: $identityHolds)';
  }
}

/// 字段读取的三态结果：ok / 降级为默认值 / 结构性脏值。
class _FieldRead<T> {
  const _FieldRead(this.value, {this.bad = false, this.sanitized = false});

  final T? value;
  final bool bad;
  final bool sanitized;
}

/// 队列内条目。仅内部可变，对外一律以不可变快照暴露。
class _Entry {
  _Entry({
    required this.key,
    required this.groupKey,
    required this.priority,
    required this.quietPolicy,
    required this.firstAtMs,
    required this.createdAtMs,
    required this.ttlMs,
    required this.count,
    required this.replaceCount,
  });

  final String key;
  String groupKey;
  NoticePriority priority;
  QuietPolicy quietPolicy;

  /// 首次到达时间：这批消息的等待锚点，任何覆盖都不许改写。
  final int firstAtMs;
  int createdAtMs;
  int ttlMs;
  int count;
  int replaceCount;

  /// 已交给系统的投递句柄；非空即"正在投递中"。
  String? deliveryId;

  /// 投递中收到的新内容：落地后并入下一条。
  _Entry? pendingContent;

  bool get isDelivering => deliveryId != null;
}

/// 累计计数器（可变，内部使用）。
class _Counters {
  int received = 0;
  int delivered = 0;
  int droppedQuiet = 0;
  int droppedFull = 0;
  int expired = 0;
  int evicted = 0;
  int coalesced = 0;
  int replaced = 0;
  int badInput = 0;
  int sanitized = 0;

  _Counters copy() {
    return _Counters()
      ..received = received
      ..delivered = delivered
      ..droppedQuiet = droppedQuiet
      ..droppedFull = droppedFull
      ..expired = expired
      ..evicted = evicted
      ..coalesced = coalesced
      ..replaced = replaced
      ..badInput = badInput
      ..sanitized = sanitized;
  }
}

/// 通知聚合与静默时段仲裁的中心。
///
/// 无隐藏状态：内部账本只被 [offer] / [offerAll] / [flush] / [advance] / [land] 推进，
/// 且推进完全由入参（事件序列 + nowMs）决定，同序列重放结果逐位相等。
class NoticeCenter {
  /// [maxHeld] 待发队列上限（不含正在投递的项，`<= 0` 夹 1）；
  /// [minGapMs] 同组限流窗口（`< 0` 夹 0，`<= 0` 视为不限流）；
  /// [quietStartMin] / [quietEndMin] 静默时段的日内分钟，左闭右开，相等表示没有静默段。
  NoticeCenter({
    int maxHeld = 8,
    int minGapMs = 0,
    int quietStartMin = 0,
    int quietEndMin = 0,
  })  : maxHeld = maxHeld <= 0 ? 1 : maxHeld,
        minGapMs = minGapMs < 0 ? 0 : minGapMs,
        quietStartMin = _normalizeMinute(quietStartMin),
        quietEndMin = _normalizeMinute(quietEndMin);

  /// 待发队列上限，已夹取为 `>= 1`。
  final int maxHeld;

  /// 同组限流窗口，已夹取为 `>= 0`。
  final int minGapMs;

  /// 静默起点（日内分钟，`[0, 1440)`）。
  final int quietStartMin;

  /// 静默终点（日内分钟，`[0, 1440)`，左闭右开）。
  final int quietEndMin;

  final List<_Entry> _pending = <_Entry>[];
  final Map<String, _Entry> _delivering = <String, _Entry>{};

  /// groupKey → 上一次真正投递的时刻。只在真正投递时写，合并绝不刷新。
  final Map<String, int> _lastDeliveredAt = <String, int>{};

  final _Counters _c = _Counters();
  int _seq = 0;

  /// 最近一次调用看到的"现在"。
  int _lastNowMs = 0;

  /// 最近一次真正投递的时刻（只增不减，用于识别时钟回拨）。
  int _lastShownMs = 0;

  // ---------------------------------------------------------------- 对外视图

  /// 当前可立即投递、只是还没 flush 的 key（升序）。
  List<String> get activeKeys {
    final out = <String>[];
    for (final e in _pending) {
      if (!_isBlockedAt(e, _lastNowMs)) out.add(e.key);
    }
    out.sort();
    return List<String>.unmodifiable(out);
  }

  /// 当前处于"押后"状态的 key（升序）：静默 hold 或限流窗口内。
  List<String> get heldKeys {
    final out = <String>[];
    for (final e in _pending) {
      if (_isBlockedAt(e, _lastNowMs)) out.add(e.key);
    }
    out.sort();
    return List<String>.unmodifiable(out);
  }

  /// 当前正在投递中的 key（升序）。
  List<String> get deliveringKeys {
    final out = _delivering.keys.toList()..sort();
    return List<String>.unmodifiable(out);
  }

  /// 队列内条目数（待发 + 投递中）。
  int get queueLength => _pending.length + _delivering.length;

  /// 累计诊断快照。
  NoticeStats get stats => NoticeStats(
        received: _c.received,
        delivered: _c.delivered,
        held: _pending.length,
        delivering: _delivering.length,
        active: activeKeys.length,
        droppedQuiet: _c.droppedQuiet,
        droppedFull: _c.droppedFull,
        expired: _c.expired,
        evicted: _c.evicted,
        coalesced: _c.coalesced,
        replaced: _c.replaced,
        badInput: _c.badInput,
        sanitized: _c.sanitized,
      );

  // ---------------------------------------------------------------- 推进入口

  /// 只入队、不投递：跑完入队的五步判定，返回本次增量诊断。
  NoticeResult offer(NoticeSpec spec, num nowMs) => offerAll(<NoticeSpec>[spec], nowMs);

  /// 批量入队、不投递。
  NoticeResult offerAll(Iterable<NoticeSpec> specs, num nowMs) {
    final base = _c.copy();
    final evicted = <String>[];
    final now = _finiteInt(nowMs);
    if (now == null) {
      _c.badInput++;
      return _emit(base, const <NoticeDelivery>[], evicted, false);
    }
    _lastNowMs = now;
    for (final s in specs) {
      _enqueue(s, now, evicted);
    }
    return _emit(base, const <NoticeDelivery>[], evicted, false);
  }

  /// 只投递（不接收新事件）：按投递全序输出本次该投的横幅，静默/限流/TTL 一并结算。
  NoticeResult flush(num nowMs) {
    final base = _c.copy();
    final evicted = <String>[];
    final now = _finiteInt(nowMs);
    if (now == null) {
      _c.badInput++;
      return _emit(base, const <NoticeDelivery>[], evicted, false);
    }
    return _flush(now, base, evicted);
  }

  /// 一步到位：先按顺序入队 [specs]，再按 [nowMs] 结算投递。
  ///
  /// 这是"输入通知事件 + 当前时刻 → 输出该投哪些/押后哪些/丢弃哪些"的常规入口。
  NoticeResult advance(Iterable<NoticeSpec> specs, num nowMs) {
    final base = _c.copy();
    final evicted = <String>[];
    final now = _finiteInt(nowMs);
    if (now == null) {
      _c.badInput++;
      return _emit(base, const <NoticeDelivery>[], evicted, false);
    }
    _lastNowMs = now;
    for (final s in specs) {
      _enqueue(s, now, evicted);
    }
    return _flush(now, base, evicted);
  }

  /// 告知某条投递已经落地（系统侧已收下）。落地后，投递过程中被覆盖进来的新内容
  /// 会作为该 key 的新条目重新入队，等下一次 flush 投出去 —— 绝不改动已飞出去的那条。
  NoticeResult land(String deliveryId) {
    final base = _c.copy();
    final evicted = <String>[];
    _Entry? target;
    for (final e in _delivering.values) {
      if (e.deliveryId == deliveryId) {
        target = e;
        break;
      }
    }
    if (target == null) {
      return _emit(base, const <NoticeDelivery>[], evicted, false);
    }
    _delivering.remove(target.key);
    final merged = target.pendingContent;
    if (merged != null) {
      merged.deliveryId = null;
      merged.pendingContent = null;
      // 该 key 此刻在账本上已无活条目，这条合并结果就是它重新入队的首条。
      _c.received++;
      _appendWithCapacity(merged, evicted);
    }
    return _emit(base, const <NoticeDelivery>[], evicted, false);
  }

  // ---------------------------------------------------------------- 入队

  void _enqueue(NoticeSpec spec, int nowMs, List<String> evicted) {
    // 第 1 步：脏输入。既不占容量也不计数。
    final rawKey = spec.key;
    if (rawKey == null || rawKey.trim().isEmpty) {
      _c.badInput++;
      return;
    }
    final createdAt = _finiteInt(spec.createdAtMs);
    if (createdAt == null) {
      _c.badInput++;
      return;
    }
    final priRead = _readPriority(spec.priority);
    if (priRead.bad) {
      _c.badInput++;
      return;
    }
    final polRead = _readPolicy(spec.quietPolicy);
    if (polRead.bad) {
      _c.badInput++;
      return;
    }
    final ttlRead = _readTtl(spec.ttlMs);

    var degraded = 0;
    final priority = priRead.value ?? NoticePriority.normal;
    if (priRead.sanitized) degraded++;
    final policy = polRead.value ?? QuietPolicy.hold;
    if (polRead.sanitized) degraded++;
    final ttl = ttlRead.value ?? 0;
    if (ttlRead.sanitized) degraded++;
    if (degraded > 0) _c.sanitized += degraded;

    final key = rawKey;
    final rawGroup = spec.groupKey;
    final groupKey = (rawGroup == null || rawGroup.trim().isEmpty) ? key : rawGroup;

    final live = _findLive(key);

    // 第 2 步：过期。必须先于覆盖 —— 一条早已过期的旧事件不许冲掉队列里新鲜的同 key 项。
    if (ttl > 0 && createdAt + ttl <= nowMs) {
      _c.expired++;
      // 过期事件（含覆盖型）从未进入队列，但它在恒等式里必须占一个"已结清"的位置。
      _c.received++;
      return;
    }

    // 第 3 步：同 key 覆盖。
    if (live != null) {
      _c.replaced++;
      if (live.isDelivering) {
        // 坑二：正在飞的那条内容与状态一律冻结，新内容只记成待合并结果。
        final pending = live.pendingContent;
        if (pending == null) {
          live.pendingContent = _Entry(
            key: key,
            groupKey: groupKey,
            priority: priority,
            quietPolicy: policy,
            firstAtMs: live.firstAtMs,
            createdAtMs: createdAt,
            // 沿用该批已有 ttl：TTL 属于这一批，不因覆盖而延寿。
            ttlMs: live.ttlMs,
            count: 1,
            replaceCount: live.replaceCount + 1,
          );
        } else {
          pending
            ..groupKey = groupKey
            ..priority = priority
            ..quietPolicy = policy
            ..createdAtMs = createdAt
            ..count += 1
            ..replaceCount += 1;
        }
        return;
      }
      // 坑一：内容更新、计数自增，firstAtMs 与 TTL 锚点一律不动。
      live
        ..groupKey = groupKey
        ..priority = priority
        ..quietPolicy = policy
        ..createdAtMs = createdAt
        ..count += 1
        ..replaceCount += 1;
      return;
    }

    // 第 4、5 步：容量淘汰 + 追加。
    _c.received++;
    _appendWithCapacity(
      _Entry(
        key: key,
        groupKey: groupKey,
        priority: priority,
        quietPolicy: policy,
        firstAtMs: createdAt,
        createdAtMs: createdAt,
        ttlMs: ttl,
        count: 1,
        replaceCount: 0,
      ),
      evicted,
    );
  }

  void _appendWithCapacity(_Entry entry, List<String> evicted) {
    if (_pending.length < maxHeld) {
      _pending.add(entry);
      return;
    }
    // 坑六：淘汰按"最不重要"选，而不是按入队顺序。
    // 只有"新来的严格比队里最不重要的那条还低一级"时才丢新来的（等价于新来的自己就是最不重要的），
    // 同级一律淘汰队里最旧的那条 —— 这样低优先级广告挤不掉重要条目，同级又是先丢最旧。
    _Entry? worst;
    for (final e in _pending) {
      if (worst == null || _compareImportance(e, worst) < 0) worst = e;
    }
    if (worst != null && entry.priority.index < worst.priority.index) {
      _c.droppedFull++;
      return;
    }
    if (worst != null) {
      _pending.remove(worst);
      _c.evicted++;
      evicted.add(worst.key);
    }
    _pending.add(entry);
  }

  _Entry? _findLive(String key) {
    for (final e in _pending) {
      if (e.key == key) return e;
    }
    return _delivering[key];
  }

  // ---------------------------------------------------------------- 投递

  NoticeResult _flush(int nowMs, _Counters base, List<String> evicted) {
    final wentBack = nowMs < _lastShownMs;
    _lastNowMs = nowMs;

    // TTL 结算：锚点恒为 firstAtMs，覆盖不重置 TTL 起点。
    _pending.removeWhere((e) {
      if (e.ttlMs > 0 && e.firstAtMs + e.ttlMs <= nowMs) {
        _c.expired++;
        return true;
      }
      return false;
    });

    final quiet = _isQuiet(nowMs);

    // 静默 drop：就地丢弃。
    if (quiet) {
      _pending.removeWhere((e) {
        if (e.quietPolicy == QuietPolicy.drop) {
          _c.droppedQuiet++;
          return true;
        }
        return false;
      });
    }

    final candidates = <_Entry>[];
    for (final e in _pending) {
      if (quiet && e.quietPolicy == QuietPolicy.hold) continue;
      candidates.add(e);
    }
    candidates.sort(_compareDeliveryOrder);

    final delivered = <NoticeDelivery>[];
    final removed = <_Entry>{};

    for (final e in candidates) {
      if (removed.contains(e)) continue;
      // 坑五/坑四：闸门只看"真正投递"写的窗口起点；被挡住就留在队列里押后。
      if (_gateBlocked(e.groupKey, nowMs)) continue;

      // 同组兄弟不占独立横幅：此刻一并合并（同组本次至多一条）。
      final absorbed = <_Entry>[];
      for (final o in _pending) {
        if (identical(o, e) || removed.contains(o)) continue;
        if (o.groupKey != e.groupKey) continue;
        if (quiet && o.quietPolicy == QuietPolicy.hold) continue;
        absorbed.add(o);
      }
      absorbed.sort((a, b) => a.key.compareTo(b.key));

      var total = e.count;
      for (final o in absorbed) {
        total += o.count;
        removed.add(o);
      }

      final id = 'd${_seq++}';
      e.deliveryId = id;
      _delivering[e.key] = e;
      removed.add(e);

      delivered.add(NoticeDelivery(
        id: id,
        key: e.key,
        groupKey: e.groupKey,
        priority: e.priority,
        count: total,
        firstAtMs: e.firstAtMs,
        deliveredAtMs: nowMs,
        replaceCount: e.replaceCount,
        absorbedKeys: absorbed.map((o) => o.key).toList(),
      ));

      _c.delivered += 1 + absorbed.length;
      _c.coalesced += absorbed.length;
      _lastDeliveredAt[e.groupKey] = nowMs;
      if (nowMs > _lastShownMs) _lastShownMs = nowMs;
    }

    _pending.removeWhere(removed.contains);
    return _emit(base, delivered, evicted, wentBack);
  }

  bool _gateBlocked(String groupKey, int nowMs) {
    if (minGapMs <= 0) return false;
    final last = _lastDeliveredAt[groupKey];
    if (last == null) return false;
    return nowMs - last < minGapMs;
  }

  bool _isBlockedAt(_Entry e, int nowMs) {
    if (_isQuiet(nowMs) && e.quietPolicy == QuietPolicy.hold) return true;
    return _gateBlocked(e.groupKey, nowMs);
  }

  NoticeResult _emit(
    _Counters base,
    List<NoticeDelivery> delivered,
    List<String> evictedKeys,
    bool clockWentBack,
  ) {
    final held = heldKeys;
    final keys = List<String>.from(evictedKeys)..sort();
    return NoticeResult(
      delivered: delivered,
      heldKeys: held,
      droppedQuiet: _c.droppedQuiet - base.droppedQuiet,
      droppedFull: _c.droppedFull - base.droppedFull,
      expired: _c.expired - base.expired,
      evicted: _c.evicted - base.evicted,
      evictedKeys: keys,
      coalesced: _c.coalesced - base.coalesced,
      replaced: _c.replaced - base.replaced,
      badInput: _c.badInput - base.badInput,
      sanitized: _c.sanitized - base.sanitized,
      clockWentBack: clockWentBack,
    );
  }

  // ---------------------------------------------------------------- 判定工具

  /// 静默判定：`[start, end)`，`start == end` 表示没有静默段，`start > end` 表示跨零点。
  bool _isQuiet(int nowMs) {
    final s = quietStartMin;
    final e = quietEndMin;
    if (s == e) return false;
    final m = _minuteOfDay(nowMs);
    if (s < e) return m >= s && m < e;
    return m >= s || m < e;
  }

  static int _minuteOfDay(int nowMs) {
    var m = (nowMs ~/ 60000) % 1440;
    if (m < 0) m += 1440;
    return m;
  }

  static int _normalizeMinute(int v) {
    var m = v % 1440;
    if (m < 0) m += 1440;
    return m;
  }

  /// 有限整数化：NaN / Infinity / 非 num / 超出安全整数范围 → null（视为脏值）。
  static int? _finiteInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is double) {
      if (raw.isNaN || raw.isInfinite) return null;
      if (raw > 9007199254740991.0 || raw < -9007199254740991.0) return null;
      return raw.toInt();
    }
    return null;
  }

  static _FieldRead<NoticePriority> _readPriority(Object? raw) {
    if (raw is NoticePriority) return _FieldRead<NoticePriority>(raw);
    if (raw is num) {
      final i = _finiteInt(raw);
      if (i == null) return const _FieldRead<NoticePriority>(null, sanitized: true);
      if (i >= 0 && i < NoticePriority.values.length) {
        return _FieldRead<NoticePriority>(NoticePriority.values[i]);
      }
      return const _FieldRead<NoticePriority>(null, sanitized: true);
    }
    if (raw is String) {
      final t = raw.trim().toLowerCase();
      for (final v in NoticePriority.values) {
        if (v.name == t) return _FieldRead<NoticePriority>(v);
      }
      return const _FieldRead<NoticePriority>(null, sanitized: true);
    }
    if (raw == null) return const _FieldRead<NoticePriority>(null, sanitized: true);
    return const _FieldRead<NoticePriority>(null, bad: true);
  }

  static _FieldRead<QuietPolicy> _readPolicy(Object? raw) {
    if (raw is QuietPolicy) return _FieldRead<QuietPolicy>(raw);
    if (raw is num) {
      final i = _finiteInt(raw);
      if (i == null) return const _FieldRead<QuietPolicy>(null, sanitized: true);
      if (i >= 0 && i < QuietPolicy.values.length) {
        return _FieldRead<QuietPolicy>(QuietPolicy.values[i]);
      }
      return const _FieldRead<QuietPolicy>(null, sanitized: true);
    }
    if (raw is String) {
      final t = raw.trim().toLowerCase();
      for (final v in QuietPolicy.values) {
        if (v.name == t) return _FieldRead<QuietPolicy>(v);
      }
      return const _FieldRead<QuietPolicy>(null, sanitized: true);
    }
    if (raw == null) return const _FieldRead<QuietPolicy>(null, sanitized: true);
    return const _FieldRead<QuietPolicy>(null, bad: true);
  }

  static _FieldRead<int> _readTtl(Object? raw) {
    if (raw == null) return const _FieldRead<int>(0, sanitized: true);
    if (raw is num) {
      final i = _finiteInt(raw);
      if (i == null) return const _FieldRead<int>(0, sanitized: true);
      return _FieldRead<int>(i <= 0 ? 0 : i);
    }
    return const _FieldRead<int>(0, sanitized: true);
  }

  /// 淘汰比较器：priority 升序 → firstAtMs 升序 → key 字典序（三级全序，最不重要者排最前）。
  static int _compareImportance(_Entry a, _Entry b) {
    final p = a.priority.index.compareTo(b.priority.index);
    if (p != 0) return p;
    final t = a.firstAtMs.compareTo(b.firstAtMs);
    if (t != 0) return t;
    return a.key.compareTo(b.key);
  }

  /// 投递全序：priority 降序 → firstAtMs 升序 → key 字典序。
  static int _compareDeliveryOrder(_Entry a, _Entry b) {
    final p = b.priority.index.compareTo(a.priority.index);
    if (p != 0) return p;
    final t = a.firstAtMs.compareTo(b.firstAtMs);
    if (t != 0) return t;
    return a.key.compareTo(b.key);
  }
}
