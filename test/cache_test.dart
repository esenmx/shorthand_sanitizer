import 'dart:io';
import 'dart:typed_data';

import 'package:analyzer/src/dart/analysis/byte_store.dart';
import 'package:analyzer/src/dart/analysis/single_file_byte_store.dart';
import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:shorthand_sanitizer/src/cache.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  MemoryCachingByteStore freshMemory() =>
      MemoryCachingByteStore(NullByteStore(), 1 << 20);

  Uint8List bytes(String s) => Uint8List.fromList(s.codeUnits);

  ({SingleFileByteStore disk, _FailingStorage storage}) failingDisk(
    String name, {
    int maxPendingEntryCount = 64,
  }) {
    final file = File(p.join(tempDir(name).path, 'store.bin'))
        .openSync(mode: FileMode.append);
    addTearDown(file.closeSync);
    final storage = _FailingStorage(FileStorage(file));
    final disk = SingleFileByteStore(
      storage,
      filePageCountLog2: 11,
      tableSlotCountLog2: 7,
      bufferPoolCapacityLog2: 4,
      maxPendingValueBytes: 1 << 20,
      maxPendingEntryCount: maxPendingEntryCount,
    );
    addTearDown(disk.close);
    return (disk: disk, storage: storage);
  }

  group('RunByteStore and disk cache', () {
    test('persists across closeDiskStores() and reopen with diskHits', () {
      final dir = tempDir('cache_persist');
      addTearDown(closeDiskStores);

      final storeA = openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      check(storeA.stats().mode).equals(CacheMode.disk);
      check(storeA.stats().path).isNotNull()
        ..has('dir', p.dirname).equals(p.normalize(p.absolute(dir.path)))
        ..endsWith('.bin')
        ..has('exists', (path) => File(path).existsSync()).isTrue;
      storeA
        ..putGet('k.linked', bytes('hello'))
        ..finish();

      closeDiskStores();

      final storeB = openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      check(storeB.get('k.linked')).isA<Uint8List>().deepEquals(bytes('hello'));
      check(storeB.stats().diskHits).equals(1);
      check(storeB.stats().hits).equals(1);
      storeB.finish();
    });

    test('a second run reuses every entry of a 120 MB app', () {
      final dir = tempDir('cache_large_app');
      addTearDown(closeDiskStores);
      RunByteStore open() => openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      const entries = 11500;
      final bundle = Uint8List(10500);

      final firstRun = open();
      for (var i = 0; i < entries; i++) {
        firstRun.putGet('$i.linked', bundle);
      }
      firstRun.finish();
      closeDiskStores();

      final secondRun = open();
      for (var i = 0; i < entries; i++) {
        secondRun.get('$i.linked');
      }
      check(secondRun.stats().diskHits).equals(entries);
    });

    test('ephemeral skips disk unless cacheDir is provided', () {
      final eph = openRunByteStore(
        persist: true,
        ephemeral: true,
        memory: freshMemory(),
      );
      check(eph.stats().mode).equals(CacheMode.ephemeral);
      check(eph.stats().path).isNull;
      eph.putGet('e.linked', bytes('val'));
      check(eph.get('e.linked')).isA<Uint8List>().deepEquals(bytes('val'));
      eph.finish();

      final dir = tempDir('cache_eph_dir');
      addTearDown(closeDiskStores);
      final withDir = openRunByteStore(
        persist: true,
        ephemeral: true,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      check(withDir.stats().mode).equals(CacheMode.disk);
      check(withDir.stats().path).isNotNull()
        ..endsWith('.bin')
        ..has('exists', (path) => File(path).existsSync()).isTrue;
      withDir.finish();
    });

    test('persist: false uses notPersisted and creates no cache file', () {
      final dir = tempDir('cache_no_persist');
      final store = openRunByteStore(
        persist: false,
        ephemeral: false,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      check(store.stats().mode).equals(CacheMode.notPersisted);
      check(store.stats().path).isNull;
      store.putGet('np.linked', bytes('mem'));
      check(store.get('np.linked')).isA<Uint8List>().deepEquals(bytes('mem'));
      store.finish();
      check(dir.listSync()).isEmpty;
    });

    test('trial bundles reach neither another run nor the disk', () async {
      final dir = tempDir('cache_trial');
      addTearDown(closeDiskStores);
      RunByteStore open(MemoryCachingByteStore memory) => openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: memory,
      );
      final memory = freshMemory();
      final storeA = open(memory);
      final storeB = open(memory);

      await storeA.trial(() async {
        storeA.putGet('t.linked', bytes('trial'));
        check(storeA.get('t.linked'))
            .isA<Uint8List>()
            .deepEquals(bytes('trial'));
        check(storeB.get('t.linked')).isNull;
      });

      check(storeA.get('t.linked')).isNull;
      storeA.finish();
      closeDiskStores();
      check(open(freshMemory()).get('t.linked')).isNull;
    });

    test('a trial that throws drops its bundles', () async {
      final store = RunByteStore(mode: .ephemeral, memory: freshMemory());
      await check(
        store.trial(() async {
          store.putGet('t.linked', bytes('trial'));
          throw StateError('trial failed');
        }),
      ).throws<StateError>();

      check(store.get('t.linked')).isNull;
      store.putGet('k.linked', bytes('kept'));
      check(store.get('k.linked')).isA<Uint8List>().deepEquals(bytes('kept'));
    });

    test('shared store serves unflushed writes', () {
      final dir = tempDir('cache_shared');
      addTearDown(closeDiskStores);

      RunByteStore open() => openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      final storeA = open();
      final storeB = open();

      storeA.putGet('s.linked', bytes('shared'));
      check(storeB.get('s.linked'))
          .isA<Uint8List>()
          .deepEquals(bytes('shared'));
      check(storeB.stats().diskHits).equals(1);
    });

    test('a run outlives a storage failure in a concurrent run', () {
      final (:disk, :storage) = failingDisk('cache_shared_fail');
      final storeA = RunByteStore(
        disk: disk,
        mode: .disk,
        memory: freshMemory(),
      );
      final storeB = RunByteStore(
        disk: disk,
        mode: .disk,
        memory: freshMemory(),
      );

      storage.fail = true;
      check(storeA.get('missing.linked')).isNull;

      check(storeB.stats().mode).equals(CacheMode.memoryFallback);
      check(storeB.get('x.linked')).isNull;
      storeB
        ..putGet('y.linked', bytes('after'))
        ..finish();
      check(storeB.get('y.linked')).isA<Uint8List>().deepEquals(bytes('after'));
    });

    test(
      'pruneLegacyShards deletes hex dirs, temp files, and legacy cache.bin',
      () {
        final dir = tempDir('cache_prune');
        addTearDown(closeDiskStores);

        Directory(p.join(dir.path, '00')).createSync();
        File(p.join(dir.path, '00', 'stale')).writeAsStringSync('x');
        Directory(p.join(dir.path, 'ff')).createSync();
        Directory(p.join(dir.path, 'keep')).createSync();
        Directory(p.join(dir.path, '0g')).createSync();
        File(p.join(dir.path, 'abc-temp-123')).writeAsStringSync('t');
        File(p.join(dir.path, 'cache.bin')).writeAsStringSync('legacy');
        File(p.join(dir.path, 'notes.txt')).writeAsStringSync('keep');

        final store = openRunByteStore(
          persist: true,
          ephemeral: false,
          cacheDir: dir.path,
          memory: freshMemory(),
        );
        check(store.stats().mode).equals(CacheMode.disk);
        store.finish();

        check(Directory(p.join(dir.path, '00')).existsSync()).isFalse;
        check(Directory(p.join(dir.path, 'ff')).existsSync()).isFalse;
        check(File(p.join(dir.path, 'abc-temp-123')).existsSync()).isFalse;
        check(File(p.join(dir.path, 'cache.bin')).existsSync()).isFalse;
        check(Directory(p.join(dir.path, 'keep')).existsSync()).isTrue;
        check(Directory(p.join(dir.path, '0g')).existsSync()).isTrue;
        check(File(p.join(dir.path, 'notes.txt')).existsSync()).isTrue;
        check(store.stats().path).isNotNull()
          ..endsWith('.bin')
          ..has('exists', (path) => File(path).existsSync()).isTrue;
      },
    );

    test('storageFailure on get degrades RunByteStore to memoryFallback', () {
      final (:disk, :storage) = failingDisk('cache_fail_get');

      final store = RunByteStore(
        disk: disk,
        mode: .disk,
        memory: freshMemory(),
      );
      storage.fail = true;

      check(store.get('missing.linked')).isNull;
      check(store.stats().mode).equals(CacheMode.memoryFallback);
      check(store.stats().path).isNull;
      check(store.stats().misses).equals(1);

      store.putGet('mem.linked', bytes('ok'));
      check(store.get('mem.linked')).isA<Uint8List>().deepEquals(bytes('ok'));
    });

    test('storageFailure on put and finish degrades to memoryFallback', () {
      final (disk: putDisk, storage: putStorage) = failingDisk(
        'cache_fail_put',
        maxPendingEntryCount: 1,
      );
      final putStore = RunByteStore(
        disk: putDisk,
        mode: .disk,
        memory: freshMemory(),
      );
      putStorage.fail = true;
      putStore.putGet('p.linked', bytes('v'));
      check(putStore.stats().mode).equals(CacheMode.memoryFallback);

      final (disk: finishDisk, storage: finishStorage) = failingDisk(
        'cache_fail_finish',
      );

      final finishStore = RunByteStore(
        disk: finishDisk,
        mode: .disk,
        memory: freshMemory(),
      )..putGet('k.linked', bytes('v'));
      finishStorage.fail = true;
      finishStore.finish();
      check(finishStore.stats().mode).equals(CacheMode.memoryFallback);
    });

    test('unwritable cache directory degrades to memoryFallback', () {
      final parent = tempDir('cache_unwritable');
      addTearDown(closeDiskStores);
      final locked = Directory(p.join(parent.path, 'locked'))..createSync();
      Process.runSync('chmod', ['555', locked.path]);
      addTearDown(() => Process.runSync('chmod', ['755', locked.path]));

      final store = openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: p.join(locked.path, 'nested'),
        memory: freshMemory(),
      );
      check(store.stats().mode).equals(CacheMode.memoryFallback);
      check(store.stats().path).isNull;
      store.putGet('fb.linked', bytes('mem'));
      check(store.get('fb.linked')).isA<Uint8List>().deepEquals(bytes('mem'));
      store.finish();
    }, testOn: '!windows');
  });
}

final class _FailingStorage(final FileStorage _inner) implements Storage {
  bool fail = false;

  @override
  int get length => _inner.length;

  @override
  void flush() {
    if (fail) throw const FileSystemException('simulated');
    _inner.flush();
  }

  @override
  Uint8List read(int offset, int length) {
    if (fail) throw const FileSystemException('simulated');
    return _inner.read(offset, length);
  }

  @override
  void readInto(int offset, Uint8List buffer) {
    if (fail) throw const FileSystemException('simulated');
    _inner.readInto(offset, buffer);
  }

  @override
  void truncate(int length) {
    if (fail) throw const FileSystemException('simulated');
    _inner.truncate(length);
  }

  @override
  T withExclusiveAccess<T>(T Function() action) {
    if (fail) throw const FileSystemException('simulated');
    return _inner.withExclusiveAccess(action);
  }

  @override
  void write(int offset, Uint8List bytes) {
    if (fail) throw const FileSystemException('simulated');
    _inner.write(offset, bytes);
  }
}
