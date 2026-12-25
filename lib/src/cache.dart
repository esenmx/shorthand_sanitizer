import 'dart:io';
import 'dart:typed_data';

// The public analyzer byte store API has no single-file store; the
// analyzer itself builds on these classes.
// ignore_for_file: implementation_imports
import 'package:analyzer/src/dart/analysis/byte_store.dart';
import 'package:analyzer/src/dart/analysis/single_file_byte_store.dart';
import 'package:cli_util/cli_util.dart';
import 'package:path/path.dart' as p;

/// Process-wide in-memory cache of SDK, package and project bundles.
final _sharedMemory = MemoryCachingByteStore(NullByteStore(), 128 << 20);

/// The one [SingleFileByteStore] per cache directory this isolate may open.
/// Concurrent runs share it, so no run closes it: after a storage failure it
/// closes its own file and answers every call without disk.
final _diskStores = <String, SingleFileByteStore>{};

final _legacyShardDir = RegExp(r'^[0-9a-f]{2}$');
final _legacyTempFile = RegExp(r'-temp-\d+');

/// How a [RunByteStore] backed its analyzer cache.
enum CacheMode {
  /// Backed by the persistent single-file store on disk.
  disk,

  /// Disk persistence disabled (`persistCache: false`); memory tier only.
  notPersisted,

  /// Skipped disk persistence for an ephemeral temp-directory run.
  ephemeral,

  /// Fell back to memory-only after a cache directory or I/O failure.
  memoryFallback,
}

/// Snapshot of cache activity and backing mode for one sanitizer run.
final class CacheStats({
  /// Active backing mode at the time of the snapshot.
  required final CacheMode mode,

  /// Path to the persistent cache file when disk-backed, or `null`.
  required final String? path,

  /// Total retained-key cache hits served from memory or disk.
  required final int hits,

  /// Total retained-key cache misses.
  required final int misses,

  /// Cache hits served from the disk store into memory.
  required final int diskHits,
}) {
  /// Creates a cache statistics snapshot.
  this;
}

/// Per-run [ByteStore] over the shared memory and disk tiers, which keeps the
/// bundles of a [trial] out of both.
///
/// Only `.unlinked2` and `.linked` keys are retained: each resolve also puts a
/// `.resolved` bundle of errors and index, which `shorthand` never reads.
final class RunByteStore({
  required final CacheMode _mode,
  final SingleFileByteStore? _disk,
  MemoryCachingByteStore? memory,
}) implements ByteStore {
  /// Creates a per-run byte store over [memory] (defaulting to the shared
  /// process-wide memory cache) and an optional shared [_disk] store.
  this;

  final MemoryCachingByteStore _memory = memory ?? _sharedMemory;

  /// Bundles of the running [trial]; null outside one.
  Map<String, Uint8List>? _trial;
  var _hits = 0;
  var _misses = 0;
  var _diskHits = 0;

  static bool _isRetainedKey(String key) =>
      key.endsWith('.unlinked2') || key.endsWith('.linked');

  /// Runs [body], keeping every bundle it writes to itself and dropping them
  /// at the end: a resolve of unverified text would fill the shared tiers with
  /// bundles no other run can use.
  Future<T> trial<T>(Future<T> Function() body) async {
    _trial = {};
    try {
      return await body();
    } finally {
      _trial = null;
    }
  }

  @override
  Uint8List? get(String key) {
    if (!_isRetainedKey(key)) return null;
    final bytes = _trial?[key] ?? _memory.get(key) ?? _diskBytes(key);
    if (bytes == null) {
      _misses++;
    } else {
      _hits++;
    }
    return bytes;
  }

  Uint8List? _diskBytes(String key) {
    final bytes = _disk?.get(key);
    if (bytes == null) return null;
    _diskHits++;
    return _memory.putGet(key, bytes);
  }

  @override
  Uint8List putGet(String key, Uint8List bytes) {
    if (!_isRetainedKey(key)) return bytes;
    if (_trial case final trial?) return trial[key] = bytes;
    _disk?.putGet(key, bytes);
    return _memory.putGet(key, bytes);
  }

  @override
  void release(Iterable<String> keys) {}

  /// Flushes any pending writes on the shared disk store.
  void finish() => _disk?.flush();

  /// Snapshot of cache hits, misses, and current backing mode.
  CacheStats stats() {
    final diskFailed = _disk?.storageFailure != null;
    return .new(
      mode: diskFailed ? .memoryFallback : _mode,
      path: diskFailed ? null : _disk?.filePath,
      hits: _hits,
      misses: _misses,
      diskHits: _diskHits,
    );
  }
}

/// Opens a [RunByteStore] for one sanitizer run.
///
/// When [persist] is false, no disk cache is opened. When [ephemeral] is true
/// and [cacheDir] is null, no cache directory is touched or created.
RunByteStore openRunByteStore({
  required bool persist,
  required bool ephemeral,
  String? cacheDir,
  MemoryCachingByteStore? memory,
}) {
  RunByteStore inMemory(CacheMode mode) => .new(mode: mode, memory: memory);
  if (!persist) return inMemory(.notPersisted);
  if (ephemeral && cacheDir == null) return inMemory(.ephemeral);
  final dir = cacheDir ?? _defaultCacheDir();
  if (dir == null) return inMemory(.memoryFallback);
  try {
    return .new(
      disk: _diskStoreIn(p.normalize(p.absolute(dir))),
      mode: .disk,
      memory: memory,
    );
  } on Exception {
    return inMemory(.memoryFallback);
  }
}

/// The open store of [dir], or a new one when there is none or it has failed.
///
/// 512 MiB holds about four Flutter apps of 1,600 libraries, at 120 MB in
/// 11,500 entries each. The table has over twice the slots those entries need,
/// as a full bucket evicts while pages are still free, and the buffer pool
/// holds the whole table.
SingleFileByteStore _diskStoreIn(String dir) {
  if (_diskStores[dir] case final open? when open.storageFailure == null) {
    return open;
  }
  Directory(dir).createSync(recursive: true);
  pruneLegacyShards(dir);
  return _diskStores[dir] = .inDirectory(
    dir,
    filePageCountLog2: 19,
    tableSlotCountLog2: 17,
    bufferPoolCapacityLog2: 11,
    maxPendingValueBytes: 8 << 20,
    maxPendingEntryCount: 512,
  );
}

String? _defaultCacheDir() {
  // cli_util knows no cache home elsewhere and throws an Error for it.
  if (!Platform.isLinux && !Platform.isMacOS && !Platform.isWindows) {
    return null;
  }
  try {
    return BaseDirectories('shorthand_sanitizer').cacheHome;
  } on EnvironmentNotFoundException {
    return null;
  }
}

/// Removes legacy `EvictingFileByteStore` 2-hex shard directories, stray
/// `-temp-<pid>` files, and legacy `cache.bin` files inside [dir].
void pruneLegacyShards(String dir) {
  final List<FileSystemEntity> entries;
  try {
    entries = Directory(dir).listSync(followLinks: false);
  } on FileSystemException {
    return;
  }
  for (final entry in entries) {
    final name = p.basename(entry.path);
    if (entry is Directory && _legacyShardDir.hasMatch(name)) {
      try {
        entry.deleteSync(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of legacy shard directories.
      }
    } else if (entry is File &&
        (name == 'cache.bin' || _legacyTempFile.hasMatch(name))) {
      try {
        entry.deleteSync();
      } on FileSystemException {
        // Best-effort cleanup of legacy temporary cache files.
      }
    }
  }
}

/// Closes and forgets every open per-isolate disk store (tests only).
void closeDiskStores() {
  final stores = _diskStores.values.toList();
  _diskStores.clear();
  for (final store in stores) {
    store.close();
  }
}
