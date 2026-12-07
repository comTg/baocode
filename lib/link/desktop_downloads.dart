import 'package:bao_link/bao_link.dart';

import 'desktop_downloads_stub.dart'
    if (dart.library.io) 'desktop_downloads_io.dart'
    as platform;

/// Whether a file of a linked desktop can be saved here (not on the web).
bool get canSaveDownloads => platform.canSave;

/// [pieces], the bytes of a linked desktop's file named [name], saved here
/// as they come: in [folder] (the user's Downloads folder unless given),
/// under [name] or `name (2).ext` and so on where it is taken. Where it
/// went; null once [cancel] completes first, nothing of it left. Nothing
/// is left of one that fails either.
Future<String?> saveDownload(
  String name,
  LinkPieces pieces, {
  String? folder,
  void Function(int received)? onProgress,
  Future<void>? cancel,
}) => platform.saveDownload(
  name,
  pieces,
  folder: folder,
  onProgress: onProgress,
  cancel: cancel,
);
