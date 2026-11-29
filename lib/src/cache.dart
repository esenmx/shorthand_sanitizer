import 'dart:io';
import 'dart:typed_data';

// The public analyzer byte store API has no single-file store; the
// analyzer itself builds on these classes.
// ignore_for_file: implementation_imports
import 'package:analyzer/src/dart/analysis/byte_store.dart';
import 'package:analyzer/src/dart/analysis/single_file_byte_store.dart';
import 'package:cli_util/cli_util.dart';
import 'package:path/path.dart' as p;

/// Process-wide in-memory cache of non-speculative SDK and package bundles.
final _sharedMemory = MemoryCachingByteStore(NullByteStore(), 128 << 20);

/// At most one open [SingleFileByteStore] per `cache.bin` path in this isolate.
final _diskStores = <String, SingleFileByteStore>{};

final _legacyShardDir = RegExp(r'^[0-9a-f]{2}$');
final _legacyTempFile = RegExp(r'-temp-\d+');

/// How a [RunByteStore] backed its analyzer cache.
enum CacheMode {
  /// Backed by the persistent `cache.bin` on disk.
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

  /// Path to `cache.bin` when disk-backed, or `null`.
  required final String? path,

  /// Total retained-key cache hits served from memory or disk.
  required final int hits,

  /// Total retained-key cache misses.
  required final int misses,

  /// Cache hits served from the disk store into memory.
  required final int diskHits,

  /// Speculative entries promoted to the disk store on commit.
  required final int promoted,
}) {
  /// Creates a cache statistics snapshot.
  this;
}

/// Per-run [ByteStore] layering speculative isolation over the shared memory
/// and disk tiers.
///
/// Only `.unlinked2`, `.linked`, and `.linked.digest` keys are retained:
/// `AnalysisDriver` also emits `.resolved` / `.resolved2` error+index bundles
/// for `getErrors` and `getIndex`, which `shorthand` never calls. While
/// [speculative] is true, writes go only to a run-local map until [promote].
final class RunByteStore implements ByteStore {
  /// Creates a per-run byte store over [memory] (defaulting to the shared
  /// process-wide memory cache) and an optional shared [disk] store at
  /// [_diskPath].
  new({
    required SingleFileByteStore? disk,
    required this._mode,
    required this._diskPath,
    MemoryCachingByteStore? memory,
  }) : _opened = disk,
       _memory = memory ?? _sharedMemory;

  final CacheMode _mode;
  final String? _diskPath;
  final MemoryCachingByteStore _memory;
  SingleFileByteStore? _opened;
  bool _degraded = false;

  /// When true, writes stay in the run-local speculative map instead of the
  /// shared memory and disk tiers.
  bool speculative = false;
  final _speculative = <String, Uint8List>{};
  final _waveKeys = <String>{};
  var _hits = 0;
  var _misses = 0;
  var _diskHits = 0;
  var _promoted = 0;

  SingleFileByteStore? _usableDisk() {
    if (_degraded) return null;
    final opened = _opened;
    if (opened == null) return null;
    if (!identical(_diskStores[_diskPath], opened)) {
      _degraded = true;
      _opened = null;
      return null;
    }
    return opened;
  }

  static bool _isRetainedKey(String key) =>
      key.endsWith('.unlinked2') ||
      key.endsWith('.linked') ||
      key.endsWith('.linked.digest');

  static bool _isStorableKey(String key) =>
      key.isNotEmpty &&
      key.length <= 100 &&
      key != '.' &&
      !key.contains('..') &&
      key.codeUnits.every(
        (c) =>
            (c >= 0x61 && c <= 0x7A) ||
            (c >= 0x30 && c <= 0x39) ||
            c == 0x2E ||
            c == 0x5F,
      );

  @override
  Uint8List? get(String key) {
    if (!_isRetainedKey(key)) return null;
    if (speculative) {
      if (_speculative[key] case final spec?) {
        _waveKeys.add(key);
        _hits++;
        return spec;
      }
    }
    if (_memory.get(key) case final cached?) {
      _hits++;
      return cached;
    }
    if (_isStorableKey(key)) {
      if (_usableDisk() case final disk?) {
        try {
          if (disk.get(key) case final fromDisk?) {
            _memory.putGet(key, fromDisk);
            _hits++;
            _diskHits++;
            return fromDisk;
          }
        } on FileSystemException {
          _degrade();
          _misses++;
          return null;
        }
      }
    }
    _misses++;
    return null;
  }

  @override
  Uint8List putGet(String key, Uint8List bytes) {
    if (!_isRetainedKey(key)) return bytes;
    if (speculative) {
      _speculative[key] = bytes;
      _waveKeys.add(key);
      return bytes;
    }
    _memory.putGet(key, bytes);
    if (_isStorableKey(key)) {
      if (_usableDisk() case final disk?) {
        try {
          disk.putGet(key, bytes);
        } on FileSystemException {
          _degrade();
        }
      }
    }
    return bytes;
  }

  @override
  void release(Iterable<String> keys) {}

  /// Starts recording speculative keys read or written during one resolve wave.
  void beginWave() => _waveKeys.clear();

  /// Returns a snapshot of the speculative keys recorded since [beginWave].
  Set<String> endWave() => {..._waveKeys};

  /// Promotes speculative entries in [keys] to memory, and to disk when
  /// [toDisk] is true.
  void promote(Set<String> keys, {required bool toDisk}) {
    for (final key in keys) {
      final bytes = _speculative[key];
      if (bytes == null) continue;
      _memory.putGet(key, bytes);
      if (toDisk && _isStorableKey(key)) {
        if (_usableDisk() case final disk?) {
          try {
            disk.putGet(key, bytes);
            _promoted++;
          } on FileSystemException {
            _degrade();
          }
        }
      }
    }
  }

  /// Clears run-local speculative entries and wave tracking.
  void clearSpeculative() {
    _speculative.clear();
    _waveKeys.clear();
  }

  /// Flushes any pending writes on the shared disk store without closing it.
  void finish() {
    if (_usableDisk() case final disk?) {
      try {
        disk.flush();
      } on FileSystemException {
        _degrade();
      }
    }
  }

  void _degrade() {
    _degraded = true;
    final opened = _opened;
    if (opened != null && identical(_diskStores[_diskPath], opened)) {
      try {
        opened.close();
      } on FileSystemException {
        // A failed final flush still closes the file; nothing is left to undo.
      }
      _diskStores.remove(_diskPath);
    }
    _opened = null;
  }

  /// Snapshot of cache hits, misses, and current backing mode.
  CacheStats stats() => CacheStats(
    mode: _degraded ? .memoryFallback : _mode,
    path: _degraded ? null : _diskPath,
    hits: _hits,
    misses: _misses,
    diskHits: _diskHits,
    promoted: _promoted,
  );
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
  if (!persist) {
    return RunByteStore(
      disk: null,
      mode: .notPersisted,
      diskPath: null,
      memory: memory,
    );
  }
  if (ephemeral && cacheDir == null) {
    return RunByteStore(
      disk: null,
      mode: .ephemeral,
      diskPath: null,
      memory: memory,
    );
  }
  final dir = cacheDir ?? _defaultCacheDir();
  if (dir == null) {
    return RunByteStore(
      disk: null,
      mode: .memoryFallback,
      diskPath: null,
      memory: memory,
    );
  }
  try {
    Directory(dir).createSync(recursive: true);
    final cacheFile = p.normalize(p.absolute(p.join(dir, 'cache.bin')));
    var store = _diskStores[cacheFile];
    if (store == null) {
      if (!File(cacheFile).existsSync()) pruneLegacyShards(dir);
      store = SingleFileByteStore.file(
        cacheFile,
        filePageCountLog2: 16,
        tableSlotCountLog2: 14,
        bufferPoolCapacityLog2: 10,
        maxPendingValueBytes: 8 << 20,
        maxPendingEntryCount: 512,
      );
      _diskStores[cacheFile] = store;
    }
    return RunByteStore(
      disk: store,
      mode: .disk,
      diskPath: cacheFile,
      memory: memory,
    );
  } on Exception {
    return RunByteStore(
      disk: null,
      mode: .memoryFallback,
      diskPath: null,
      memory: memory,
    );
  }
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

/// Removes legacy `EvictingFileByteStore` 2-hex shard directories and stray
/// `-temp-<pid>` files inside [dir].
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
    } else if (entry is File && _legacyTempFile.hasMatch(name)) {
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
    try {
      store.close();
    } on FileSystemException {
      // Teardown cannot recover from a failing final flush.
    }
  }
}
