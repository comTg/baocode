import 'dart:io';

import 'package:flutter/foundation.dart';

/// Held by the one copy of the app that runs the scheduled tasks: two may
/// run on one data folder (a build from the source beside the installed
/// app), and each task is to run once.
abstract interface class TaskLock {
  /// Whether it is held here, now or already.
  Future<bool> acquire();
  Future<void> release();
}

/// For one that is alone.
class NoTaskLock implements TaskLock {
  const NoTaskLock();

  @override
  Future<bool> acquire() async => true;

  @override
  Future<void> release() async {}
}

/// A lock of the system's on the file at [path], let go of with the
/// process however that ends.
class FileTaskLock implements TaskLock {
  FileTaskLock(this.path);

  final String path;
  RandomAccessFile? _held;
  bool _told = false;

  @override
  Future<bool> acquire() async {
    if (_held != null) return true;
    RandomAccessFile? file;
    try {
      await File(path).parent.create(recursive: true);
      file = await File(path).open(mode: FileMode.append);
      await file.lock();
      _held = file;
      return true;
    } on FileSystemException catch (error) {
      if (!_told) debugPrint('Scheduled tasks run elsewhere: $error');
      _told = true;
      await file?.close().catchError((Object _) {});
      return false;
    }
  }

  @override
  Future<void> release() async {
    final held = _held;
    _held = null;
    await held?.close().catchError((Object _) {});
  }
}
