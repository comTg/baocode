import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/images/picture_bytes.dart';
import 'package:baocode/images/picture_image.dart';
import 'package:baocode/images/picture_store_io.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Bytes told apart by [seed], enough for a file.
Uint8List _bytes(int seed, [int length = 64 * 1024]) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + seed) & 255]);

/// Allocates until [done], as an app at work does: what nothing holds is
/// collected.
Future<bool> _collectUntil(bool Function() done) async {
  for (var i = 0; i < 400; i++) {
    if (done()) return true;
    for (var j = 0; j < 8; j++) {
      Uint8List(1 << 20)[j] = 1;
    }
    await Future<void>.delayed(Duration.zero);
  }
  return done();
}

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('pictures-test-'));
  tearDown(() => temp.deleteSync(recursive: true));

  PictureFolder folder() {
    final store = PictureFolder(temp.path);
    addTearDown(store.close);
    return store;
  }

  List<File> files() => [
    for (final entry in temp.listSync(recursive: true))
      if (entry is File && p.basename(entry.path) != 'lock') entry,
  ];

  test('a picture of another computer is fetched once, as it is shown, and '
      'again after a failure', () async {
    final store = folder();
    PictureStore.current = store;
    addTearDown(() => PictureStore.current = null);
    var asked = 0;
    var fails = true;
    final picture = PictureBytes.fetched(
      () async {
        asked++;
        if (fails) throw StateError('offline');
        return _bytes(3);
      },
      length: 64 * 1024,
      pixelSize: const Size(40, 30),
    );
    expect(picture.pixelSize, const Size(40, 30));
    expect(picture.now, isEmpty);
    expect(asked, 0);

    await expectLater(picture.load(), throwsStateError);
    fails = false;
    expect(await Future.wait([picture.load(), picture.load()]), [
      _bytes(3),
      _bytes(3),
    ]);
    expect(asked, 2);

    // Kept in a file here: not fetched again.
    await store.settled;
    expect(picture.file, isNotNull);
    expect(await _collectUntil(() => picture.inMemory == null), isTrue);
    expect(await picture.load(), _bytes(3));
    expect(picture.now, _bytes(3));
    expect(asked, 2);
  });

  test('a picture goes to a file, out of memory once unused, and reads the '
      'same', () async {
    final store = folder();
    final picture = PictureBytes(_bytes(1));
    store.keep(picture);
    expect(picture.now, _bytes(1));
    await store.settled;
    expect(picture.file, isNotNull);
    expect(files(), hasLength(1));

    expect(await _collectUntil(() => picture.inMemory == null), isTrue);
    expect(picture.length, 64 * 1024);
    expect(picture.now, _bytes(1));

    expect(await _collectUntil(() => picture.inMemory == null), isTrue);
    // Read by two at once: the same bytes for both.
    final (first, second) = await (picture.load(), picture.load()).wait;
    expect(first, _bytes(1));
    expect(identical(first, second), isTrue);
    // While someone has them, they are not read again.
    expect(identical(picture.now, first), isTrue);
  });

  testWidgets('one out of memory shows from its file', (tester) async {
    await tester.runAsync(() async {
      // Noise, for the PNG to be large enough for a file.
      const side = 128;
      final pixels = Uint8List(side * side * 4);
      var seed = 1;
      for (var i = 0; i < pixels.length; i++) {
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        pixels[i] = i % 4 == 3 ? 255 : seed >> 16 & 255;
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
      final codec = await ui.ImageDescriptor.raw(
        buffer,
        width: side,
        height: side,
        pixelFormat: ui.PixelFormat.rgba8888,
      ).instantiateCodec();
      final drawn = (await codec.getNextFrame()).image;
      Future<PictureBytes> png() async {
        final data = await drawn.toByteData(format: ui.ImageByteFormat.png);
        return PictureBytes(data!.buffer.asUint8List());
      }

      final picture = await png();
      final store = folder()..keep(picture);
      await store.settled;
      expect(picture.file, isNotNull);
      expect(await _collectUntil(() => picture.inMemory == null), isTrue);
      expect(picture.pixelSize, const Size(128, 128));
      expect(picture.inMemory, isNull);

      final shown = Completer<ui.Image>();
      PictureImage.sized(picture, width: 64)
          .resolve(ImageConfiguration.empty)
          .addListener(
            ImageStreamListener(
              (info, _) => shown.complete(info.image),
              onError: shown.completeError,
            ),
          );
      expect((await shown.future).width, 64);
    });
  });

  test('its file goes with it', () async {
    final store = folder();
    Future<void> keepOne() async {
      store.keep(PictureBytes(_bytes(2)));
      await store.settled;
      expect(files(), hasLength(1));
    }

    await keepOne();
    expect(await _collectUntil(() => files().isEmpty), isTrue);
  });

  test('a small one stays in memory, one kept twice has one file', () async {
    final store = folder();
    final small = PictureBytes(_bytes(3, 100));
    final large = PictureBytes(_bytes(4));
    store
      ..keep(small)
      ..keep(large)
      ..keep(large);
    await store.settled;
    store.keep(large);
    await store.settled;
    expect(small.file, isNull);
    expect(small.inMemory, _bytes(3, 100));
    expect(files(), hasLength(1));
  });

  test('one whose file is gone is empty, not an error', () async {
    final store = folder();
    final picture = PictureBytes(_bytes(5));
    store.keep(picture);
    await store.settled;
    files().single.deleteSync();
    expect(await _collectUntil(() => picture.inMemory == null), isTrue);
    expect(picture.now, isEmpty);
  });

  test('a read that failed is tried again, not kept empty', () async {
    final store = folder();
    final picture = PictureBytes(_bytes(12));
    store.keep(picture);
    await store.settled;
    final file = files().single;
    final moved = file.renameSync('${file.path}.moved');
    expect(await _collectUntil(() => picture.inMemory == null), isTrue);
    expect(picture.now, isEmpty);
    expect(picture.isGone, isTrue);
    expect(await picture.load(), isEmpty);

    moved.renameSync(file.path);
    expect(picture.now, _bytes(12));
    expect(picture.isGone, isFalse);
    expect(PictureBytes(Uint8List(0)).isGone, isFalse);
  });

  test('the run quitting deletes its files, and moves no more', () async {
    final store = folder();
    final picture = PictureBytes(_bytes(13));
    store.keep(picture);
    await store.settled;
    await store.clear();
    expect(temp.listSync(recursive: true), isEmpty);

    final late = PictureBytes(_bytes(14));
    store.keep(late);
    await store.settled;
    expect(late.file, isNull);
    expect(late.now, _bytes(14));
  });

  test('stays in memory where there can be no folder', () async {
    final file = File(p.join(temp.path, 'file'))..writeAsStringSync('');
    final store = PictureFolder(file.path);
    final picture = PictureBytes(_bytes(6));
    store.keep(picture);
    await store.settled;
    expect(picture.file, isNull);
    expect(picture.now, _bytes(6));
  });

  test('the folders of the runs over go as the next starts', () async {
    final before = PictureFolder(temp.path);
    final picture = PictureBytes(_bytes(7));
    before.keep(picture);
    await before.close();
    final left = files().single;
    // Just made by another, its lock not there yet.
    final making = Directory(p.join(temp.path, 'making'))..createSync();

    final next = folder()..keep(PictureBytes(_bytes(8)));
    await next.settled;
    expect(left.existsSync(), isFalse);
    expect(making.existsSync(), isTrue);
    expect(files(), hasLength(1));
  });

  test("a conversation's pictures are kept by the app's store, numbered ones "
      'the same picture', () async {
    final store = folder();
    PictureStore.current = store;
    addTearDown(() => PictureStore.current = null);
    final sent = ImageAttachment(bytes: _bytes(9), mediaType: 'image/png');
    final shot = ImageAttachment(bytes: _bytes(10), mediaType: 'image/png');
    final earlier = ImageAttachment(bytes: _bytes(11), mediaType: 'image/png');
    Transcript()
      ..apply(
        ItemUpserted(1, 'u', UserMessageItem(text: 'look', images: [sent])),
      )
      ..apply(
        ItemUpserted(
          2,
          't',
          ToolCallItem(kind: ToolKind.read, target: 'a.png', images: [shot]),
        ),
      )
      ..apply(
        HistoryPrepended(3, [
          ('e', UserMessageItem(text: 'before', images: [earlier])),
        ]),
      );
    await store.settled;
    for (final image in [sent, shot, earlier]) {
      expect(image.picture.file, isNotNull);
    }
    final numbered = sent.withNumber(3);
    expect(identical(numbered.picture, sent.picture), isTrue);
    expect(PictureImage(numbered.picture), PictureImage(sent.picture));
    expect(PictureImage(shot.picture), isNot(PictureImage(sent.picture)));
  });

  test("a subagent's pictures are kept too", () async {
    final store = folder();
    PictureStore.current = store;
    addTearDown(() => PictureStore.current = null);
    final shot = ImageAttachment(bytes: _bytes(15), mediaType: 'image/png');
    Transcript().apply(
      ItemUpserted(
        1,
        'a',
        AgentItem(
          description: 'look around',
          children: [
            ToolCallItem(kind: ToolKind.read, target: 'a.png', images: [shot]),
          ],
        ),
      ),
    );
    await store.settled;
    expect(shot.picture.file, isNotNull);
  });
}
