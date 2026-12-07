import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:path/path.dart' as p;

import '../ide/file_service.dart';

const _unsupported = LinkRemoteException(
  LinkErrors.unsupported,
  'File previews need the desktop host',
);

/// The web doesn't host paired desktop connections.
Future<Map<String, Object?>> desktopFilePreview({
  required IdeFileService files,
  required p.Context paths,
  required List<(String name, String root)> roots,
  required String path,
  required bool stat,
  required Future<String> Function(Uint8List) encodeImage,
}) async => throw _unsupported;

/// The web doesn't host paired desktop connections.
Future<LinkPieces> desktopFileDownload({
  required IdeFileService files,
  required p.Context paths,
  required List<(String name, String root)> roots,
  required String path,
}) async => throw _unsupported;
