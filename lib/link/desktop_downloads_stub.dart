import 'package:bao_link/bao_link.dart';

const canSave = false;

Future<String?> saveDownload(
  String name,
  LinkPieces pieces, {
  String? folder,
  void Function(int received)? onProgress,
  Future<void>? cancel,
}) => throw UnsupportedError('No files to save downloads in');
