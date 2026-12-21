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

    test('speculative entries stay invisible to another store', () {
      final dir = tempDir('cache_spec_iso');
      addTearDown(closeDiskStores);
      final mem = freshMemory();

      final storeA =
          openRunByteStore(
              persist: true,
              ephemeral: false,
              cacheDir: dir.path,
              memory: mem,
            )
            ..speculative = true
            ..beginWave()
            ..putGet('spec.linked', bytes('trial'));
      check(storeA.get('spec.linked'))
          .isA<Uint8List>()
          .deepEquals(bytes('trial'));
      final wave = storeA.endWave();
      check(wave).contains('spec.linked');

      final storeB = openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: mem,
      );
      check(storeB.get('spec.linked')).isNull;
      storeA.finish();
      storeB.finish();
    });

    test('promote(toDisk: false) hits memory only; toDisk: true hits disk', () {
      final dir = tempDir('cache_promote');
      addTearDown(closeDiskStores);
      final sharedMem = freshMemory();

      final store =
          openRunByteStore(
              persist: true,
              ephemeral: false,
              cacheDir: dir.path,
              memory: sharedMem,
            )
            ..speculative = true
            ..beginWave()
            ..putGet('mem_only.linked', bytes('m'))
            ..putGet('on_disk.linked', bytes('d'))
            ..putGet('unpromoted.linked', bytes('u'))
            ..endWave()
            ..promote({'mem_only.linked'}, toDisk: false);
      check(store.stats().promoted).equals(0);
      store.promote({'on_disk.linked'}, toDisk: true);
      check(store.stats().promoted).equals(1);
      store
        ..clearSpeculative()
        ..finish();

      final memObserver = openRunByteStore(
        persist: false,
        ephemeral: false,
        memory: sharedMem,
      );
      check(memObserver.get('mem_only.linked'))
          .isA<Uint8List>()
          .deepEquals(bytes('m'));
      check(memObserver.get('on_disk.linked'))
          .isA<Uint8List>()
          .deepEquals(bytes('d'));
      check(memObserver.get('unpromoted.linked')).isNull;

      closeDiskStores();

      final diskObserver = openRunByteStore(
        persist: true,
        ephemeral: false,
        cacheDir: dir.path,
        memory: freshMemory(),
      );
      check(diskObserver.get('mem_only.linked')).isNull;
      check(diskObserver.get('unpromoted.linked')).isNull;
      check(diskObserver.get('on_disk.linked'))
          .isA<Uint8List>()
          .deepEquals(bytes('d'));
      check(diskObserver.stats().diskHits).equals(1);
      diskObserver.finish();
    });

    test(
      'shared store serves unflushed writes and survives concurrent close',
      () {
        final dir = tempDir('cache_shared_degrade');
        addTearDown(closeDiskStores);

        final storeA = openRunByteStore(
          persist: true,
          ephemeral: false,
          cacheDir: dir.path,
          memory: freshMemory(),
        );
        final storeB = openRunByteStore(
          persist: true,
          ephemeral: false,
          cacheDir: dir.path,
          memory: freshMemory(),
        );
        check(storeA.stats().mode).equals(CacheMode.disk);
        check(storeB.stats().mode).equals(CacheMode.disk);

        storeA.putGet('s.linked', bytes('shared'));
        check(storeB.get('s.linked'))
            .isA<Uint8List>()
            .deepEquals(bytes('shared'));
        check(storeB.stats().diskHits).equals(1);

        storeB
          ..speculative = true
          ..putGet('z.linked', bytes('spec'));

        // Simulate a concurrent run degrading and closing the shared store.
        closeDiskStores();

        check(storeB.get('x.linked')).isNull;
        storeB
          ..putGet('y.linked', bytes('after'))
          ..promote({'z.linked'}, toDisk: true)
          ..finish();
        check(storeB.stats().mode).equals(CacheMode.memoryFallback);

        final storeC = openRunByteStore(
          persist: true,
          ephemeral: false,
          cacheDir: dir.path,
          memory: freshMemory(),
        );
        check(storeC.stats().mode).equals(CacheMode.disk);
        storeC.finish();
      },
    );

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
      final dir = tempDir('cache_fail_get');
      final file = File(p.join(dir.path, 'store.bin'))
          .openSync(mode: FileMode.append);
      addTearDown(file.closeSync);
      final storage = _FailingStorage(FileStorage(file));
      final disk = SingleFileByteStore(
        storage,
        filePageCountLog2: 11,
        tableSlotCountLog2: 7,
        bufferPoolCapacityLog2: 4,
        maxPendingValueBytes: 1 << 20,
        maxPendingEntryCount: 64,
      );
      addTearDown(disk.close);

      final store = RunByteStore(
        disk: disk,
        mode: .disk,
        diskPath: file.path,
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

    test('storageFailure on promote and finish degrades to memoryFallback', () {
      final promoteDir = tempDir('cache_fail_promote');
      final promoteFile = File(p.join(promoteDir.path, 'promote.bin'))
          .openSync(mode: FileMode.append);
      addTearDown(promoteFile.closeSync);
      final promoteStorage = _FailingStorage(FileStorage(promoteFile));
      final promoteDisk = SingleFileByteStore(
        promoteStorage,
        filePageCountLog2: 11,
        tableSlotCountLog2: 7,
        bufferPoolCapacityLog2: 4,
        maxPendingValueBytes: 1 << 20,
        maxPendingEntryCount: 1,
      );
      addTearDown(promoteDisk.close);

      final promoteStore =
          RunByteStore(
              disk: promoteDisk,
              mode: .disk,
              diskPath: promoteFile.path,
              memory: freshMemory(),
            )
            ..speculative = true
            ..beginWave()
            ..putGet('p.linked', bytes('promo'))
            ..endWave();
      promoteStorage.fail = true;
      promoteStore.promote({'p.linked'}, toDisk: true);
      check(promoteStore.stats().promoted).equals(0);
      check(promoteStore.stats().mode).equals(CacheMode.memoryFallback);

      final finishDir = tempDir('cache_fail_finish');
      final finishFile = File(p.join(finishDir.path, 'finish.bin'))
          .openSync(mode: FileMode.append);
      addTearDown(finishFile.closeSync);
      final finishStorage = _FailingStorage(FileStorage(finishFile));
      final finishDisk = SingleFileByteStore(
        finishStorage,
        filePageCountLog2: 11,
        tableSlotCountLog2: 7,
        bufferPoolCapacityLog2: 4,
        maxPendingValueBytes: 1 << 20,
        maxPendingEntryCount: 64,
      );
      addTearDown(finishDisk.close);

      final finishStore = RunByteStore(
        disk: finishDisk,
        mode: .disk,
        diskPath: finishFile.path,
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
