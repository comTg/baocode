import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:path/path.dart' as p;

const canSave = true;

Future<String?> saveDownload(
  String name,
  LinkPieces pieces, {
  String? folder,
  void Function(int received)? onProgress,
  Future<void>? cancel,
}) async {
  final into = folder ?? _downloads();
  await Directory(into).create(recursive: true);
  final target = _free(p.join(into, _safe(name)));
  // Under its own name only once all of it came.
  final partial = File('$target.download');
  final sink = partial.openWrite();
  final done = Completer<bool>();
  var received = 0;
  final subscription = pieces.bytes.listen(
    (Uint8List piece) {
      sink.add(piece);
      received += piece.length;
      onProgress?.call(received);
    },
    onError: (Object error, StackTrace stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: () {
      if (!done.isCompleted) done.complete(true);
    },
    cancelOnError: true,
  );
  unawaited(
    cancel?.then((_) {
      if (done.isCompleted) return;
      unawaited(subscription.cancel());
      done.complete(false);
    }),
  );
  try {
    final whole = await done.future;
    await sink.close();
    if (!whole) {
      await _delete(partial);
      return null;
    }
    if (received != pieces.size) {
      throw StateError('$received of ${pieces.size} bytes');
    }
    // Another may have taken the name meanwhile (its partial file is ours).
    final saved =
        FileSystemEntity.typeSync(target) == FileSystemEntityType.notFound
        ? target
        : _free(target);
    return (await partial.rename(saved)).path;
  } on Object {
    try {
      await sink.close();
    } on Object {
      // Its error is the one thrown.
    }
    await _delete(partial);
    rethrow;
  }
}

String _downloads() {
  final home =
      Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  if (home == null || home.isEmpty) return Directory.systemTemp.path;
  return p.join(home, 'Downloads');
}

/// [name] as one to keep a file by here: no folders, nothing Windows
/// refuses.
String _safe(String name) {
  final last = name.split(RegExp(r'[/\\]')).last;
  final kept = last.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_').trim();
  if (kept.isEmpty || kept == '.' || kept == '..') return 'download';
  return kept;
}

/// [path], or `name (2).ext` and so on beside it where it is taken.
String _free(String path) {
  bool taken(String path) =>
      FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound ||
      FileSystemEntity.typeSync('$path.download') !=
          FileSystemEntityType.notFound;
  if (!taken(path)) return path;
  final dir = p.dirname(path);
  final stem = p.basenameWithoutExtension(path);
  final extension = p.extension(path);
  for (var n = 2; ; n++) {
    final next = p.join(dir, '$stem ($n)$extension');
    if (!taken(next)) return next;
  }
}

Future<void> _delete(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // Not there.
  }
}
