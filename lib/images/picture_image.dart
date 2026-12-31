import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import 'picture_bytes.dart';

/// Shows [picture]. As a [MemoryImage] of its bytes would, but known by the
/// picture, not by them: the image cache holds what each of its images is
/// known by, and so held the bytes of every picture shown.
class PictureImage extends ImageProvider<PictureImage> {
  const PictureImage(this.picture);

  /// [picture], decoded to [width] or [height] where one is given.
  static ImageProvider sized(PictureBytes picture, {int? width, int? height}) =>
      ResizeImage.resizeIfNeeded(width, height, PictureImage(picture));

  final PictureBytes picture;

  @override
  Future<PictureImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    PictureImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: _load(decode).onError<Object>((error, stack) {
      // Not kept as failed: the next to show it asks again.
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
      Error.throwWithStackTrace(error, stack);
    }),
    scale: 1,
    debugLabel: 'PictureImage(${describeIdentity(picture)})',
  );

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final bytes = picture.inMemory ?? await picture.load();
    if (bytes.isEmpty) throw StateError('The picture is gone');
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) =>
      other is PictureImage && identical(other.picture, picture);

  @override
  int get hashCode => identityHashCode(picture);

  @override
  String toString() => 'PictureImage(${describeIdentity(picture)})';
}
