import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:path/path.dart' as p;

import '../ide/file_service.dart';

/// The web doesn't host paired desktop connections.
Future<Map<String, Object?>> desktopFilePreview({
  required IdeFileService files,
  required p.Context paths,
  required List<(String name, String root)> roots,
  required String path,
  required bool stat,
  required Future<String> Function(Uint8List) encodeImage,
  required bool Function(String path) sensitive,
}) async => throw const LinkRemoteException(
  LinkErrors.unsupported,
  'File previews need the desktop host',
);
