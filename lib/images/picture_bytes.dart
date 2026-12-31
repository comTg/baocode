import 'dart:typed_data';
import 'dart:ui' show Size;

import 'picture_store_stub.dart'
    if (dart.library.io) 'picture_store_io.dart'
    as platform;
import 'pixel_size.dart';

/// A picture's bytes: in memory, or, once a [PictureStore] keeps them, in a
/// file, and in memory only while something uses them. A conversation has
/// hundreds of screenshots of hundreds of KB, and stays open as long as the
/// app runs: held, they were most of its memory.
class PictureBytes {
  PictureBytes(Uint8List bytes)
    : _held = bytes,
      length = bytes.length,
      _fetch = null;

  /// Those of a picture another computer has: got with [fetch] once
  /// something shows it ([load]), not in memory till then.
  PictureBytes.fetched(
    Future<Uint8List> Function() fetch, {
    required this.length,
    Size? pixelSize,
  }) : _fetch = fetch,
       _pixelSize = (pixelSize,);

  final Future<Uint8List> Function()? _fetch;
  Future<Uint8List>? _fetching;

  /// How many there are.
  final int length;

  /// Them, until [file] has them.
  Uint8List? _held;

  /// As last read from [file], while still used somewhere.
  WeakReference<Uint8List>? _used;

  /// The file they are in; null while they are in memory only.
  PictureFile? get file => _file;
  PictureFile? _file;

  /// Them, where they are in memory now.
  Uint8List? get inMemory => _held ?? _used?.target;

  /// Them, read at once where they are not in memory; empty when their file
  /// is gone or cannot be read, or they are not fetched yet. [load] reads off
  /// the UI thread.
  Uint8List get now => inMemory ?? _use(_file?.readNow());

  /// [now], read off the UI thread, or fetched: an error where that fails, to
  /// be asked for again.
  Future<Uint8List> load() async {
    if (inMemory case final bytes?) return bytes;
    if ((_file, _fetch) case (null, final fetch?)) {
      return _fetching ??= () async {
        try {
          final fetched = _held = await fetch();
          PictureStore.current?.keep(this);
          return fetched;
        } finally {
          _fetching = null;
        }
      }();
    }
    final read = await _file!.read();
    // Read by another meanwhile: the same for both.
    return inMemory ?? _use(read);
  }

  /// Whether there were some and they can no longer be read: not to be sent
  /// anywhere as an empty picture.
  bool get isGone => length > 0 && now.isEmpty;

  /// Nothing is kept of a failed read: the next asks again.
  Uint8List _use(Uint8List? read) {
    if (read == null) return Uint8List(0);
    _used = WeakReference(read);
    return read;
  }

  /// Their size in pixels, as their header says (see [imagePixelSize]).
  Size? get pixelSize => (_pixelSize ??= (imagePixelSize(now),)).$1;
  (Size?,)? _pixelSize;

  /// They are in [file] from here on, not held here.
  void movedTo(PictureFile file) {
    final held = _held;
    if (held == null) return;
    // Asked for by each build of what shows it: not to be read for.
    pixelSize;
    _file = file;
    _used = WeakReference(held);
    _held = null;
  }
}

/// A file with a picture's bytes in it.
abstract interface class PictureFile {
  /// Null where it is gone.
  Uint8List? readNow();
  Future<Uint8List?> read();
}

/// Keeps the pictures of the conversations out of memory (see
/// [PictureBytes]).
abstract interface class PictureStore {
  /// The app's: none, all held in memory, until main() gives it its folder.
  static PictureStore? current;

  /// In files of [folder], which are gone with the pictures they are of, or
  /// as the app next starts. None where there are no files (the web).
  static PictureStore? inFolder(String folder) => platform.storeIn(folder);

  /// Moves [picture] to a file, in a while; one too small to matter, or
  /// moved already, is left as it is.
  void keep(PictureBytes picture);

  /// Deletes this run's files, the app going: pictures no longer in memory
  /// are gone after it, and none goes to a file from then on.
  Future<void> clear();
}
