// file: lib/core/media/scan_scheduler.dart
//
// 媒体库目录扫描调度器：广度优先 + 分批让出 + 可增量 + 可取消 + 错误隔离。
// 只依赖 dart:async / dart:collection；dart:io 仅出现在 IoFileSystemGateway 里。

import 'dart:async';
import 'dart:collection';
import 'dart:io'
    show Directory, FileStat, FileSystemEntity, FileSystemEntityType;

import 'media_item.dart';

export 'media_item.dart';

/// 时间源（毫秒）。测试注入假时钟，不真等。
typedef ClockFn = int Function();

/// 让出点。默认 `Future.delayed(Duration.zero)` 回到 event loop 尾部。
typedef YieldFn = Future<void> Function();

/// 进度回调：(已找到条目数, 已扫目录数)。
typedef ScanProgressFn = void Function(int found, int scannedDirs);

int _wallClockMs() => DateTime.now().millisecondsSinceEpoch;

Future<void> _defaultYield() => Future<void>.delayed(Duration.zero);

/// 目录层的一层列表项。目录的 `sizeBytes` 恒为 0。
class FsEntry {
  const FsEntry({
    required this.path,
    required this.isDirectory,
    this.sizeBytes = 0,
    this.modifiedAt = 0,
  });

  final String path;
  final bool isDirectory;
  final int sizeBytes;

  /// 修改时间毫秒时间戳；拿不到时填 0。
  final int modifiedAt;

  @override
  String toString() => 'FsEntry($path, dir=$isDirectory, $sizeBytes B)';
}

/// 单个路径的 stat 结果。
class FsStat {
  const FsStat({
    required this.modifiedAt,
    this.sizeBytes = 0,
    this.isDirectory = false,
  });

  final int modifiedAt;
  final int sizeBytes;
  final bool isDirectory;

  @override
  String toString() =>
      'FsStat(mtime=$modifiedAt, $sizeBytes B, dir=$isDirectory)';
}

/// 文件系统抽象：只暴露"列一层"和"stat 一个"，便于用内存树做单测。
///
/// 刻意不提供递归 list：递归是实现细节，交给调度器自己控制节奏与深度。
abstract class FileSystemGateway {
  /// 只列一层（不含递归）。目录不存在 / 无权限时让异常穿透到 Stream。
  Stream<FsEntry> list(String dir);

  /// 路径不存在返回 null（而不是抛异常）。
  Future<FsStat?> stat(String path);
}

/// 取消令牌。只置位、不清位：一次扫描用一次。
class CancellationToken {
  bool _canceled = false;

  bool get isCanceled => _canceled;

  void cancel() {
    _canceled = true;
  }
}

class _DirTask {
  const _DirTask(this.path, this.depth);

  final String path;
  final int depth;
}

/// 单目录的缓存节点：只存本层条目 + 子目录名，不存整棵子树（省内存）。
class _DirNode {
  _DirNode({
    required this.mtime,
    required this.ownItems,
    required this.childDirs,
  });

  /// 该目录自身的 mtime；-1 表示当时 stat 不到（不可用于增量判断）。
  final int mtime;
  final List<MediaItem> ownItems;
  final List<String> childDirs;
}

/// 单根目录的整轮缓存，用于"根 mtime 未变 → 零遍历直接返回"。
class _RootCache {
  _RootCache({
    required this.mtime,
    required this.items,
    required this.scannedDirs,
    required this.skippedDirs,
  });

  final int mtime;
  final List<MediaItem> items;
  final int scannedDirs;
  final List<String> skippedDirs;
}

class _ReuseCounter {
  int dirs = 0;
}

/// 扫描调度器。实例持有增量缓存，跨次调用复用。
class ScanScheduler {
  ScanScheduler({
    required this.fs,
    ClockFn? clock,
    YieldFn? yieldPoint,
    this.batchSize = 200,
    this.maxErrors = 50,
    this.maxQueuedDirs = 4096,
    this.progressIntervalMs = 200,
    this.progressItemStep = 500,
    this.rootShortCircuit = true,
  })  : assert(batchSize > 0, 'batchSize 必须 > 0'),
        assert(maxQueuedDirs > 0, 'maxQueuedDirs 必须 > 0'),
        _clock = clock ?? _wallClockMs,
        _yieldPoint = yieldPoint ?? _defaultYield;

  final FileSystemGateway fs;

  /// 每处理多少个条目让出一次 event loop。
  final int batchSize;

  /// 目录错误数达到此值即停止（>= 判定）。<= 0 表示一个错误都不容忍。
  final int maxErrors;

  /// 待扫目录队列的长度上限，超过则把新目录记进 skippedDirs（防爆内存）。
  final int maxQueuedDirs;

  /// 进度节流：距上次回调超过这个毫秒数就回调。
  final int progressIntervalMs;

  /// 进度节流：距上次回调新增条目数达到这个值就回调。
  final int progressItemStep;

  /// 根目录 mtime 未变时是否零遍历返回缓存。
  ///
  /// 注意这是"平台相关"的乐观假设：某些文件系统上子目录内部新增文件
  /// 不会改动父目录 mtime，此时会漏掉新文件。需要绝对新鲜度时传 false。
  final bool rootShortCircuit;

  final ClockFn _clock;
  final YieldFn _yieldPoint;

  /// 目录 → 本层缓存。按路径原地更新；已删目录的残留节点只在内存里，不影响正确性。
  final Map<String, _DirNode> _dirs = <String, _DirNode>{};

  /// 根目录 → 整轮结果缓存。
  final Map<String, _RootCache> _rootCache = <String, _RootCache>{};

  /// 上一次扫描的参数指纹；变了就整体丢弃缓存（换扩展名规则时缓存不再可信）。
  String? _fingerprint;

  /// 扫一轮。
  ///
  /// [cancelToken] 已取消时返回 `canceled: true` 的部分结果，**不抛异常**。
  Future<MediaScanResult> scan({
    required MediaQuery query,
    bool incremental = true,
    CancellationToken? cancelToken,
    ScanProgressFn? onProgress,
  }) async {
    final int startedAt = _clock();
    final String fingerprint = _fingerprintOf(query);
    if (_fingerprint != fingerprint) {
      _fingerprint = fingerprint;
      _dirs.clear();
      _rootCache.clear();
    }

    final List<MediaItem> items = <MediaItem>[];
    final List<String> skippedDirs = <String>[];
    final List<MediaScanError> errors = <MediaScanError>[];
    final Set<String> seenPaths = <String>{};
    final Set<String> seenRoots = <String>{};
    final Map<String, int> imageKeyCounts = <String, int>{};
    final Set<String> visitedDirs = <String>{};

    int scannedDirs = 0;
    int reusedDirs = 0;
    int duplicatePathCount = 0;
    int sinceYield = 0;
    bool canceled = false;
    bool exceededErrorLimit = false;
    bool fromCache = false;
    int lastProgressAt = startedAt;
    int lastProgressFound = 0;

    void reportProgress() {
      final ScanProgressFn? fn = onProgress;
      if (fn == null) {
        return;
      }
      final int now = _clock();
      final int found = items.length;
      if (now - lastProgressAt >= progressIntervalMs ||
          found - lastProgressFound >= progressItemStep) {
        lastProgressAt = now;
        lastProgressFound = found;
        fn(found, scannedDirs);
      }
    }

    /// 入库唯一入口：先按路径去重，再按 (size, mtime) 做疑似同图分组。
    void accept(MediaItem item) {
      if (!seenPaths.add(item.path)) {
        duplicatePathCount++;
        return;
      }
      if (item.sizeBytes > 0) {
        final String key = '${item.sizeBytes}:${item.modifiedAt}';
        final int n = (imageKeyCounts[key] ?? 0) + 1;
        imageKeyCounts[key] = n;
        if (n > 1) {
          // 疑似同图：只计数，不重复上报，也不碰磁盘上的文件。
          return;
        }
      }
      items.add(item);
      reportProgress();
    }

    for (final String rawRoot in query.roots) {
      final String root = normalizePath(rawRoot);
      if (!seenRoots.add(root)) {
        continue; // 同一个根被写了两遍（/root 与 /root/），不要覆盖已写好的缓存
      }
      final int itemStart = items.length;
      final int scannedStart = scannedDirs;
      final int skippedStart = skippedDirs.length;
      final int errorStart = errors.length;

      // ---- 增量第一层：根目录 mtime 未变 → 零遍历返回整轮缓存 ----
      if (incremental && rootShortCircuit) {
        final _RootCache? cachedRoot = _rootCache[root];
        if (cachedRoot != null && cachedRoot.mtime >= 0) {
          final FsStat? rootStat = await _safeStat(root);
          if (rootStat != null && rootStat.modifiedAt == cachedRoot.mtime) {
            for (final MediaItem cached in cachedRoot.items) {
              accept(cached);
            }
            // 一轮 list 都没发生：算复用，不算"扫过"。
            reusedDirs += cachedRoot.scannedDirs;
            skippedDirs.addAll(cachedRoot.skippedDirs);
            fromCache = true;
            continue;
          }
        }
      }

      final Queue<_DirTask> queue = Queue<_DirTask>();
      queue.add(_DirTask(root, 0));

      while (queue.isNotEmpty) {
        if (cancelToken != null && cancelToken.isCanceled) {
          canceled = true;
          break;
        }
        if (errors.length >= maxErrors) {
          exceededErrorLimit = true;
          break;
        }

        final _DirTask task = queue.removeFirst();
        final String dirPath = task.path;
        if (!visitedDirs.add(dirPath)) {
          continue; // 同一目录被多个根 / 软链重复引用
        }
        if (task.depth > 0 && query.isExcludedDir(dirPath)) {
          continue;
        }
        if (task.depth > query.maxDepth) {
          skippedDirs.add(dirPath); // 深度超限：只是不进去，不算错误
          continue;
        }

        // 每个目录都 stat 一次：既拿到自己的 mtime 供增量比对，也顺便落缓存。
        // 拿不到 mtime（stat 抛异常 / 返回 null）时 mtime 记 -1，退化为全扫。
        final FsStat? dirStat = await _safeStat(dirPath);
        final int dirMtime = dirStat == null ? -1 : dirStat.modifiedAt;

        // ---- 增量第二层：目录 mtime 未变 → 整棵子树走缓存，不 list ----
        if (incremental && dirMtime >= 0) {
          final _DirNode? cachedNode = _dirs[dirPath];
          if (cachedNode != null && cachedNode.mtime == dirMtime) {
            final List<MediaItem> buffer = <MediaItem>[];
            final _ReuseCounter counter = _ReuseCounter();
            if (_collectCached(dirPath, buffer, counter, <String>{})) {
              reusedDirs += counter.dirs;
              for (final MediaItem cached in buffer) {
                accept(cached);
              }
              continue;
            }
            // 缓存不完整（例如上轮被取消 / 错误上限截断）→ 落回真实遍历。
          }
        }

        // 单目录失败只记账，兄弟目录继续。
        final List<FsEntry>? listed = await _listOrError(dirPath, errors);
        if (listed == null) {
          continue;
        }
        final List<FsEntry> entries = listed;
        scannedDirs++;

        final List<MediaItem> ownItems = <MediaItem>[];
        final List<String> childDirs = <String>[];

        for (final FsEntry entry in entries) {
          final String path = normalizePath(entry.path);
          if (path.isNotEmpty) {
            if (entry.isDirectory) {
              // 排除目录在父层就掐掉，不占队列也不产生 skipped 记录。
              if (!query.isExcludedDir(path)) {
                childDirs.add(path);
                if (queue.length >= maxQueuedDirs) {
                  skippedDirs.add(path); // 队列上限：记下来但先不进去
                } else {
                  queue.add(_DirTask(path, task.depth + 1));
                }
              }
            } else {
              final String ext = pathExtension(path);
              if (query.includeExtensions.contains(ext) &&
                  entry.sizeBytes >= query.minBytes) {
                final MediaItem item = MediaItem(
                  path: path,
                  sizeBytes: entry.sizeBytes,
                  modifiedAt: entry.modifiedAt,
                  isVideo: query.isVideoExtension(ext),
                );
                ownItems.add(item);
                accept(item);
              }
            }
          }

          // 让出点放在"每条都必到"的位置：即便整层都是被过滤掉的非媒体文件，
          // 也不会因为 continue 绕过让出而长时间霸占 event loop。
          sinceYield++;
          if (sinceYield >= batchSize) {
            sinceYield = 0;
            await _yieldPoint();
            if (cancelToken != null && cancelToken.isCanceled) {
              canceled = true;
              break;
            }
          }
        }

        // 只有完整 list 完的目录才落缓存；中途取消/出错的不落。
        if (!canceled) {
          _dirs[dirPath] = _DirNode(
            mtime: dirMtime,
            ownItems: ownItems,
            childDirs: childDirs,
          );
        }

        if (canceled) {
          break;
        }
      }

      if (canceled || exceededErrorLimit) {
        // 中断的一轮不能作为下次"零遍历"的依据，否则会拿残缺缓存冒充最新。
        _rootCache.remove(root);
        break; // 部分结果里不再拼后续根目录，避免"看起来扫完了"的误导
      }

      // 本轮有过目录错误时同样不落根缓存：缺了子树的结果不能冒充完整快照。
      if (errors.length == errorStart) {
        final _DirNode? rootNode = _dirs[root];
        _rootCache[root] = _RootCache(
          mtime: rootNode == null ? -1 : rootNode.mtime,
          items: items.sublist(itemStart),
          scannedDirs: scannedDirs - scannedStart,
          skippedDirs: skippedDirs.sublist(skippedStart),
        );
      }
    }

    int suspectCount = 0;
    int suspectGroups = 0;
    imageKeyCounts.forEach((String key, int n) {
      if (n > 1) {
        suspectGroups++;
        suspectCount += n - 1;
      }
    });

    final int elapsedMs = _clock() - startedAt;
    return MediaScanResult(
      items: List<MediaItem>.unmodifiable(items),
      scannedDirs: scannedDirs,
      skippedDirs: List<String>.unmodifiable(skippedDirs),
      errors: List<MediaScanError>.unmodifiable(errors),
      elapsedMs: elapsedMs < 0 ? 0 : elapsedMs,
      canceled: canceled,
      reusedDirs: reusedDirs,
      duplicatePathCount: duplicatePathCount,
      suspectSameImageCount: suspectCount,
      suspectSameImageGroups: suspectGroups,
      fromCache: fromCache,
      exceededErrorLimit: exceededErrorLimit,
    );
  }

  /// 丢弃增量缓存（用户手动下拉刷新时用）。
  void clearCache() {
    _dirs.clear();
    _rootCache.clear();
    _fingerprint = null;
  }

  /// 递归收集缓存子树。任一节点缺失即返回 false，调用方回落到真实遍历。
  bool _collectCached(
    String dirPath,
    List<MediaItem> out,
    _ReuseCounter counter,
    Set<String> visiting,
  ) {
    if (!visiting.add(dirPath)) {
      return true; // 缓存里出现环（正常构造不会），当作已处理
    }
    final _DirNode? node = _dirs[dirPath];
    if (node == null) {
      return false;
    }
    counter.dirs += 1;
    out.addAll(node.ownItems);
    for (final String child in node.childDirs) {
      if (!_collectCached(child, out, counter, visiting)) {
        return false;
      }
    }
    return true;
  }

  Future<FsStat?> _safeStat(String path) async {
    try {
      return await fs.stat(path);
    } catch (_) {
      return null;
    }
  }

  /// 列一层目录；失败时把错误记进 [errors] 并返回 null（不抛出）。
  Future<List<FsEntry>?> _listOrError(
    String dirPath,
    List<MediaScanError> errors,
  ) async {
    try {
      return await fs.list(dirPath).toList();
    } catch (e) {
      errors.add(MediaScanError(path: dirPath, message: e.toString()));
      return null;
    }
  }

  String _fingerprintOf(MediaQuery query) {
    final List<String> roots =
        query.roots.map(normalizePath).toList(growable: true)..sort();
    final List<String> exts = query.includeExtensions.toList(growable: true)..sort();
    final List<String> exc = query.excludeDirNames.toList(growable: true)..sort();
    return '${roots.join('|')}#${exts.join(',')}#${exc.join(',')}'
        '#${query.minBytes}#${query.maxDepth}';
  }
}

/// 真实文件系统实现：`Directory.list(followLinks: false)` + `FileStat.stat`。
///
/// `followLinks: false` 的关键作用：软链被当作普通条目 yielded 出来，
/// 不会被当作 Directory 递归进去，因此软链成环不会把队列拖进死循环
/// （成环 + 递归 list 的后果是无限深的路径，最终 ELOOP / 内存耗尽）。
class IoFileSystemGateway implements FileSystemGateway {
  const IoFileSystemGateway();

  @override
  Stream<FsEntry> list(String dir) async* {
    final Directory directory = Directory(dir);
    await for (final FileSystemEntity entity in directory.list(followLinks: false)) {
      FileStat stat;
      try {
        stat = await entity.stat();
      } catch (_) {
        // 悬空软链 / 扫描期间被删：跳过这一条，不中断整层。
        continue;
      }
      if (stat.type == FileSystemEntityType.directory) {
        // 软链指向目录时 followLinks:false 不会递归，这里也不把它当文件上报。
        if (entity is Directory) {
          yield FsEntry(
            path: entity.path,
            isDirectory: true,
            modifiedAt: stat.modified.millisecondsSinceEpoch,
          );
        }
        continue;
      }
      if (stat.type == FileSystemEntityType.notFound) {
        continue;
      }
      yield FsEntry(
        path: entity.path,
        isDirectory: false,
        sizeBytes: stat.size,
        modifiedAt: stat.modified.millisecondsSinceEpoch,
      );
    }
  }

  @override
  Future<FsStat?> stat(String path) async {
    final FileStat stat = await FileStat.stat(path);
    if (stat.type == FileSystemEntityType.notFound) {
      return null;
    }
    return FsStat(
      modifiedAt: stat.modified.millisecondsSinceEpoch,
      sizeBytes: stat.size,
      isDirectory: stat.type == FileSystemEntityType.directory,
    );
  }
}
