import 'dart:io';
import 'dart:typed_data';

const canUpload = true;

Future<({int size, Stream<Uint8List> bytes})?> readUpload(String path) async {
  final file = File(path);
  try {
    if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
      return null;
    }
    final size = await file.length();
    return (
      size: size,
      bytes: file.openRead().map(
        (chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
      ),
    );
  } on FileSystemException {
    return null;
  }
}
