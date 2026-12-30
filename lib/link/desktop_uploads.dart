import 'dart:typed_data';

import 'desktop_uploads_stub.dart'
    if (dart.library.io) 'desktop_uploads_io.dart'
    as platform;

/// Whether files of this machine can be sent to a linked desktop (not on
/// the web).
bool get canUpload => platform.canUpload;

/// The file at [path], to send to a linked desktop: its size, and its bytes
/// as they are read; null where it cannot be read (a folder, gone).
Future<({int size, Stream<Uint8List> bytes})?> readUpload(String path) =>
    platform.readUpload(path);
