import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'picture_bytes.dart';

PictureStore? storeIn(String folder) => PictureFolder(folder);

/// The pictures' files, in a folder of [root] for each run of the app. A
/// run holds the lock in its folder, and deletes it as it quits ([clear]):
/// one whose lock is free is of a run that is over (killed, say), and goes
/// as the next starts.
class PictureFolder implements PictureStore {
  PictureFolder(this.root) {
    // Before this run has its own, which its lock would not tell apart from
    // the others': a process is let take its own lock again.
    _opened = _clearOver().then((_) => _open());
  }

  final String root;

  /// The least worth a file.
  static const leastBytes = 16 * 1024;

  static const _lockName = 'lock';

  /// This run's folder; null where it could not be made: all stay in memory.
  late final Future<Directory?> _opened;

  /// Held as long as the app runs.
  RandomAccessFile? _lock;

  final Queue<PictureBytes> _waiting = Queue();
  final Set<PictureBytes> _waits = Set.identity();
  Future<void>? _writing;
  int _next = 0;
  bool _cleared = false;

  /// Deletes a picture's file once nothing has the picture.
  static final _gone = Finalizer<File>(
    (file) => file.delete().then((_) {}, onError: (Object _) {}),
  );

  @override
  void keep(PictureBytes picture) {
    if (_cleared ||
        picture.file != null ||
        picture.length < leastBytes ||
        !_waits.add(picture)) {
      return;
    }
    _waiting.add(picture);
    _writing ??= _write();
  }

  /// Completes once those given to [keep] so far are in their files.
  @visibleForTesting
  Future<void> get settled async => _writing;

  /// One at a time: a conversation opened gives hundreds at once.
  Future<void> _write() async {
    final folder = await _opened;
    while (_waiting.isNotEmpty) {
      final picture = _waiting.removeFirst();
      try {
        final bytes = picture.inMemory;
        if (folder == null || bytes == null) continue;
        final file = File(p.join(folder.path, '${_next++}'));
        try {
          await file.writeAsBytes(bytes);
        } on FileSystemException catch (error) {
          // The disk full, say: it stays in memory.
          debugPrint('Picture not moved to a file: $error');
          await file.delete().then((_) {}, onError: (Object _) {});
          continue;
        }
        picture.movedTo(_PictureOnDisk(file));
        _gone.attach(picture, file);
      } finally {
        _waits.remove(picture);
      }
    }
    _writing = null;
  }

  Future<Directory?> _open() async {
    try {
      final folder = Directory(
        p.join(root, '$pid-${DateTime.now().microsecondsSinceEpoch}'),
      );
      await folder.create(recursive: true);
      final lock = await File(p.join(folder.path, _lockName))
          .open(mode: FileMode.write);
      await lock.lock(FileLock.exclusive);
      _lock = lock;
      return folder;
    } on FileSystemException catch (error) {
      debugPrint('Pictures stay in memory: $error');
      return null;
    }
  }

  /// Deletes the folders of the runs that are over.
  Future<void> _clearOver() async {
    try {
      final folder = Directory(root);
      if (!await folder.exists()) return;
      await for (final run in folder.list(followLinks: false)) {
        try {
          if (run is Directory && await _isOver(run)) {
            await run.delete(recursive: true);
          }
        } on FileSystemException catch (error) {
          // Deleted by another starting with this one: the others still go.
          debugPrint('Pictures of a run before not deleted: $error');
        }
      }
    } on FileSystemException catch (error) {
      debugPrint('Pictures of the runs before not deleted: $error');
    }
  }

  @override
  Future<void> clear() async {
    _cleared = true;
    _waiting.clear();
    final folder = await _opened;
    // Its lock first: Windows does not delete a file held open.
    await close();
    try {
      await folder?.delete(recursive: true);
    } on FileSystemException catch (error) {
      debugPrint('Pictures not deleted: $error');
    }
  }

  static Future<bool> _isOver(Directory run) async {
    final lock = File(p.join(run.path, _lockName));
    // Just being made, by an app started at the same time; or left so.
    if (!await lock.exists()) {
      final made = (await run.stat()).modified;
      return DateTime.now().difference(made) > const Duration(hours: 1);
    }
    try {
      final open = await lock.open(mode: FileMode.append);
      try {
        await open.lock(FileLock.exclusive);
        return true;
      } finally {
        await open.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  /// Lets its lock go, as the run's end does.
  @visibleForTesting
  Future<void> close() async {
    await _opened;
    await settled;
    await _lock?.close();
    _lock = null;
  }
}

class _PictureOnDisk implements PictureFile {
  _PictureOnDisk(this._file);

  final File _file;

  @override
  Uint8List? readNow() {
    try {
      return _file.readAsBytesSync();
    } on FileSystemException catch (error) {
      debugPrint('Picture not read: $error');
      return null;
    }
  }

  @override
  Future<Uint8List?> read() async {
    try {
      return await _file.readAsBytes();
    } on FileSystemException catch (error) {
      debugPrint('Picture not read: $error');
      return null;
    }
  }
}
