import 'dart:typed_data';
import 'dart:ui' show Size;

/// The size in pixels of the picture in [bytes], as its header says
/// (PNG, JPEG, GIF, WebP, BMP), turned as a JPEG's orientation turns it;
/// null for another kind, or a header it cannot read.
Size? imagePixelSize(Uint8List bytes) =>
    (_sizes[bytes] ??= (_pixelSize(bytes),)).$1;

/// Each picture's size, read once.
final _sizes = Expando<(Size?,)>();

Size? _pixelSize(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  bool at(int offset, List<int> signature) {
    if (bytes.length < offset + signature.length) return false;
    for (final (i, byte) in signature.indexed) {
      if (bytes[offset + i] != byte) return false;
    }
    return true;
  }

  Size? size(int width, int height) => width > 0 && height > 0
      ? Size(width.toDouble(), height.toDouble())
      : null;
  try {
    if (at(0, const [0x89, 0x50, 0x4E, 0x47])) {
      return size(data.getUint32(16), data.getUint32(20));
    }
    if (at(0, 'GIF8'.codeUnits)) {
      return size(
        data.getUint16(6, Endian.little),
        data.getUint16(8, Endian.little),
      );
    }
    if (at(0, 'BM'.codeUnits)) {
      // Drawn from the top when its height is negative.
      return size(
        data.getInt32(18, Endian.little),
        data.getInt32(22, Endian.little).abs(),
      );
    }
    if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) {
      int u24(int offset) =>
          bytes[offset] | bytes[offset + 1] << 8 | bytes[offset + 2] << 16;
      return switch (String.fromCharCodes(bytes, 12, 16)) {
        'VP8 ' => size(
          data.getUint16(26, Endian.little) & 0x3FFF,
          data.getUint16(28, Endian.little) & 0x3FFF,
        ),
        'VP8L' => switch (data.getUint32(21, Endian.little)) {
          final bits => size((bits & 0x3FFF) + 1, (bits >> 14 & 0x3FFF) + 1),
        },
        'VP8X' => size(u24(24) + 1, u24(27) + 1),
        _ => null,
      };
    }
    if (at(0, const [0xFF, 0xD8])) return _jpegSize(bytes, data);
  } on RangeError {
    return null;
  }
  return null;
}

/// A JPEG's size, from its frame's header (SOFn), turned a quarter when
/// its EXIF orientation (5 to 8) turns it.
Size? _jpegSize(Uint8List bytes, ByteData data) {
  var turned = false;
  var i = 2;
  while (i + 9 < bytes.length) {
    if (bytes[i] != 0xFF) return null;
    final marker = bytes[i + 1];
    // Filling.
    if (marker == 0xFF) {
      i++;
      continue;
    }
    // Markers with no length.
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9)) {
      i += 2;
      continue;
    }
    final length = data.getUint16(i + 2);
    if (marker == 0xE1) turned = _exifTurned(data, i + 4, length - 2);
    if (marker >= 0xC0 &&
        marker <= 0xCF &&
        marker != 0xC4 &&
        marker != 0xC8 &&
        marker != 0xCC) {
      final height = data.getUint16(i + 5);
      final width = data.getUint16(i + 7);
      if (width == 0 || height == 0) return null;
      return turned
          ? Size(height.toDouble(), width.toDouble())
          : Size(width.toDouble(), height.toDouble());
    }
    i += 2 + length;
  }
  return null;
}

/// Whether the EXIF of an APP1 segment ([length] bytes at [start]) has the
/// picture turned a quarter (orientation 5 to 8).
bool _exifTurned(ByteData data, int start, int length) {
  // `Exif\0\0`, then a TIFF header.
  if (length < 14 || data.getUint32(start) != 0x45786966) return false;
  final tiff = start + 6;
  final endian = switch (data.getUint16(tiff)) {
    0x4949 => Endian.little,
    0x4D4D => Endian.big,
    _ => null,
  };
  if (endian == null) return false;
  final ifd = tiff + data.getUint32(tiff + 4, endian);
  final count = data.getUint16(ifd, endian);
  for (var entry = 0; entry < count; entry++) {
    final at = ifd + 2 + entry * 12;
    if (data.getUint16(at, endian) == 0x0112) {
      return data.getUint16(at + 8, endian) >= 5;
    }
  }
  return false;
}
