// file: lib/core/media/subtitle_lane_solver.dart

// 字幕轨道求解器：在时间轴上做区间着色，而不是逐条"往下试一个空道"。
//
// 纯逻辑实现：不 import flutter、不碰 UI、不格式化时间字符串、不修改入参。
// 只依赖 dart 核心库，可被任意 Dart / Flutter 工程直接引用。

/// 一条待排的字幕条目。
class SubCue {
  const SubCue({
    required this.id,
    required this.startMs,
    required this.endMs,
    this.group,
    this.priority = 0,
  });

  final String id;
  final int startMs;
  final int endMs;

  /// 同一"说话人 / 来源"标识；null 表示匿名（每条自成一组）。
  final String? group;

  /// 越大越优先拿到靠上的道（只影响排序，不影响道号公式）。
  final int priority;

  @override
  String toString() =>
      'SubCue($id, $startMs..$endMs, group=$group, priority=$priority)';
}

/// 单条条目的落位结果。被丢弃的条目 lane = -1、conflictsBefore = -1。
class LaneAssignment {
  const LaneAssignment({
    required this.id,
    required this.lane,
    required this.conflictsBefore,
  });

  final String id;
  final int lane;

  /// 求解前它压住了几条（已落位、且时间窗正重叠的旧解）。
  final int conflictsBefore;

  @override
  String toString() =>
      'LaneAssignment($id, lane=$lane, conflictsBefore=$conflictsBefore)';
}

/// 一次求解的完整结果。
class LanePlan {
  const LanePlan({
    required this.assignments,
    required this.laneCount,
    required this.switches,
    required this.dropped,
    required this.clamped,
  });

  /// 与输入同序；被丢弃的条目也占位（lane = -1）。
  final List<LaneAssignment> assignments;

  /// 落位项中出现过的最大道号 + 1；无落位项时为 0。
  final int laneCount;

  /// 相对"上一次同组道号"需要换道的条目 id，按时间升序。
  final List<String> switches;

  /// 因 maxLanes 不够而被丢弃的 id，按时间升序。
  final List<String> dropped;

  /// endMs 被夹紧的 id。
  final List<String> clamped;

  @override
  String toString() => 'LanePlan(laneCount=$laneCount, '
      'assignments=$assignments, switches=$switches, '
      'dropped=$dropped, clamped=$clamped)';
}

/// 归一化后的工作项。`end` 已按 minVisibleMs 夹紧，`start` 已按 0 下界夹紧。
class _Work {
  _Work({
    required this.index,
    required this.cue,
    required this.start,
    required this.end,
  });

  final int index;
  final SubCue cue;
  final int start;
  final int end;

  /// 落位后的道号；-1 表示未落位。由 solve 内部写入。
  int lane = -1;

  String get id => cue.id;
  String? get group => cue.group;
  int get priority => cue.priority;
}

class SubtitleLaneSolver {
  const SubtitleLaneSolver({
    this.maxLanes = 3,
    this.minVisibleMs = 600,
    this.gapMs = 80,
    this.stickyGroup = true,
  });

  final int maxLanes;
  final int minVisibleMs;
  final int gapMs;
  final bool stickyGroup;

  /// 纯函数：同一输入重复调用，结果逐字段相等。
  LanePlan solve(List<SubCue> cues) {
    final int laneLimit = maxLanes <= 0 ? 1 : maxLanes;
    final int minVisible = minVisibleMs <= 0 ? 1 : minVisibleMs;
    final int n = cues.length;

    // ---- 规则 1：夹紧时间窗（保持输入序，便于输出 clamped） ----
    final List<_Work> work = <_Work>[];
    final List<String> clamped = <String>[];
    for (int i = 0; i < n; i++) {
      final SubCue c = cues[i];
      final int start = c.startMs < 0 ? 0 : c.startMs;
      int end = c.endMs;
      if (end <= start) {
        end = start + minVisible;
        clamped.add(c.id);
      }
      work.add(_Work(index: i, cue: c, start: start, end: end));
    }

    // ---- 规则 2：全序排序（start 升 → priority 降 → id 升 → 原序） ----
    work.sort((_Work a, _Work b) {
      int r = a.start.compareTo(b.start);
      if (r != 0) return r;
      r = b.priority.compareTo(a.priority);
      if (r != 0) return r;
      r = a.id.compareTo(b.id);
      if (r != 0) return r;
      return a.index.compareTo(b.index);
    });

    final List<List<_Work>> lanes =
        List<List<_Work>>.generate(laneLimit, (int _) => <_Work>[]);
    final List<_Work> placed = <_Work>[];
    final List<String> dropped = <String>[];
    // 只记录"有 group"的道号，避免 group 名与某条匿名 id 同名时互相污染。
    final Map<String, int> groupLane = <String, int>{};
    final List<LaneAssignment?> slots = List<LaneAssignment?>.filled(n, null);

    for (int k = 0; k < work.length; k++) {
      final _Work item = work[k];
      final String? grp = item.group;
      int lane = -1;

      // ---- 规则 4：先试同组的"上一个道"，再顺序找第一个不冲突的道 ----
      if (stickyGroup && grp != null) {
        final int? prev = groupLane[grp];
        if (prev != null &&
            prev >= 0 &&
            prev < laneLimit &&
            _laneFree(lanes[prev], item, gapMs)) {
          lane = prev;
        }
      }
      if (lane < 0) {
        for (int l = 0; l < laneLimit; l++) {
          if (_laneFree(lanes[l], item, gapMs)) {
            lane = l;
            break;
          }
        }
      }

      if (lane < 0) {
        dropped.add(item.id);
        slots[item.index] =
            LaneAssignment(id: item.id, lane: -1, conflictsBefore: -1);
        continue;
      }

      // ---- 规则 6：conflictsBefore 只数"正重叠"，不计 gap ----
      int conflicts = 0;
      for (int p = 0; p < placed.length; p++) {
        final _Work other = placed[p];
        if (_overlapLength(other.start, other.end, item.start, item.end) > 0) {
          conflicts++;
        }
      }

      item.lane = lane;
      lanes[lane].add(item);
      placed.add(item);
      slots[item.index] =
          LaneAssignment(id: item.id, lane: lane, conflictsBefore: conflicts);
      if (grp != null) {
        groupLane[grp] = lane;
      }
    }

    // ---- 规则 7 / 8：换道点与 laneCount（placed 已按时间序） ----
    final List<String> switches = <String>[];
    int maxLane = -1;
    final Map<String, int> seen = <String, int>{};
    for (int i = 0; i < placed.length; i++) {
      final _Work p = placed[i];
      if (p.lane > maxLane) maxLane = p.lane;
      if (!stickyGroup) continue;
      final String key = p.group ?? p.id;
      final int? prev = seen[key];
      if (prev != null && prev != p.lane) {
        switches.add(p.id);
      }
      seen[key] = p.lane;
    }

    final List<LaneAssignment> assignments = <LaneAssignment>[];
    for (int i = 0; i < n; i++) {
      assignments.add(slots[i]!);
    }

    return LanePlan(
      assignments: assignments,
      laneCount: maxLane < 0 ? 0 : maxLane + 1,
      switches: switches,
      dropped: dropped,
      clamped: clamped,
    );
  }

  // ---- 规则 3：冲突判定 ----

  /// 正重叠长度（可能为负）。
  static int _overlapLength(int aStart, int aEnd, int bStart, int bEnd) {
    final int hi = aEnd < bEnd ? aEnd : bEnd;
    final int lo = aStart > bStart ? aStart : bStart;
    return hi - lo;
  }

  /// 重叠 > 0，或 gapMs > 0 时两者间距 < gapMs。相接且 gapMs == 0 视为不冲突。
  static bool _conflicts(
    int aStart,
    int aEnd,
    int bStart,
    int bEnd,
    int gap,
  ) {
    if (_overlapLength(aStart, aEnd, bStart, bEnd) > 0) return true;
    if (gap <= 0) return false;
    return (bStart - aEnd) < gap && (aStart - bEnd) < gap;
  }

  static bool _laneFree(List<_Work> laneItems, _Work item, int gap) {
    for (int i = 0; i < laneItems.length; i++) {
      final _Work other = laneItems[i];
      if (_conflicts(other.start, other.end, item.start, item.end, gap)) {
        return false;
      }
    }
    return true;
  }
}
