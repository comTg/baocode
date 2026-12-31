import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:baocode/base/step_clock.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/composer/composer_embeds.dart'
    show CopiedComposerImages, FileImageChip, composerEmbedsIn;
import 'package:baocode/chat/side_panel/file_link_menu.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/chat/widgets/chat_item_view.dart' show defaultExpanded;
import 'package:baocode/chat/widgets/content_image.dart';
import 'package:baocode/chat/widgets/fold_line.dart';
import 'package:baocode/chat/widgets/image_thumbnails.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/chat/widgets/selectable_token.dart';
import 'package:baocode/chat/widgets/step_header.dart';
import 'package:baocode/chat/widgets/tool_call_row.dart';
import 'package:baocode/images/picture_image.dart';
import 'package:baocode/images/picture_store_io.dart';
import 'package:baocode/kernel/claude_code/claude_code_translator.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/workspace/editor_launcher.dart' show debugOpenExternal;
import 'package:baocode/workspace/temp_folder_io.dart';
import 'package:baocode/workspace/window_controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// A 1×1 PNG.
const _pixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

/// A PNG [width] by [height].
Future<Uint8List> _png(int width, int height) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFF336699),
  );
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// A PNG [side] by [side] of noise, large enough to go to a file.
Future<Uint8List> _noise(int side) async {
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
  final image = (await codec.getNextFrame()).image;
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// Lets the images on screen be decoded.
Future<void> _decode(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await tester.pump();
}

void main() {
  test(
    'the file image cache evicts the oldest large read before the count limit',
    () async {
      ChatFileImageCache.clear();
      addTearDown(ChatFileImageCache.clear);
      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      final bytes = Uint8List(12 << 20);
      final files = FileOpenScope(
        root: '/p',
        existence: existence,
        onOpen: (_) {},
        readBytes: (_) async => bytes,
        child: const SizedBox(),
      );
      final first = ChatFileImageCache.readOf(files, '/p/a.png');
      await first.future;
      final second = ChatFileImageCache.readOf(files, '/p/b.png');
      await second.future;
      await ChatFileImageCache.readOf(files, '/p/c.png').future;
      expect(ChatFileImageCache.readOf(files, '/p/b.png'), same(second));
      final reloaded = ChatFileImageCache.readOf(files, '/p/a.png');
      expect(reloaded, isNot(same(first)));
      await reloaded.future;
    },
  );

  testWidgets(
    'tool thumbnails read only visible, permitted files and reuse the cache',
    (tester) async {
      ChatFileImageCache.clear();
      final bytes = (await tester.runAsync(() => _png(120, 60)))!;
      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      final read = <String>[];
      Future<Uint8List> load(String path) async {
        read.add(path);
        return bytes;
      }

      Widget panel(bool shown) => MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: FileOpenScope(
            root: '/p',
            onOpen: (_) {},
            existence: existence,
            readBytes: load,
            child: StepFileThumbnails(
              shown: shown,
              max: 2,
              files: const [
                '/outside/private.png',
                '/p/text.txt',
                '/p/1.png',
                'file:///p/1.png',
                '/p/2.png',
                '/p/3.png',
              ],
            ),
          ),
        ),
      );
      await tester.pumpWidget(panel(false));
      expect(read, isEmpty);
      await tester.pumpWidget(panel(true));
      await _decode(tester);
      await tester.pumpWidget(panel(true));
      await tester.pumpAndSettle();
      expect(read, ['/p/1.png', '/p/2.png']);
      expect(find.text('+1'), findsOneWidget);
      final files = tester.widget<FileOpenScope>(find.byType(FileOpenScope));
      expect(await files.image('/p/1.png', maxBytes: 1), isNull);
    },
  );

  group('a tool’s pictures', () {
    late Transcript transcript;
    late ClaudeTranslator translator;

    void call(String id, String name, Map<String, Object?> input) =>
        translator.translate({
          'type': 'assistant',
          'message': {
            'id': 'm$id',
            'role': 'assistant',
            'content': [
              {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
            ],
          },
        });

    void answer(String id, List<Object?> content) => translator.translate({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'tool_result', 'tool_use_id': id, 'content': content},
        ],
      },
    });

    final picture = {
      'type': 'image',
      'source': {'type': 'base64', 'data': _pixel, 'media_type': 'image/png'},
    };

    setUp(() {
      transcript = Transcript();
      var seq = 0;
      translator = ClaudeTranslator(
        emit: transcript.apply,
        nextSeq: () => ++seq,
      );
    });

    test('an image file read keeps it', () {
      call('r1', 'Read', {'file_path': '/p/shot.png'});
      answer('r1', [picture]);
      final step = transcript.itemAt(0) as ToolCallItem;
      expect(step.kind, ToolKind.read);
      expect(step.images.single.bytes, base64Decode(_pixel));
    });

    test('where the CLI saved it is not said: it shows', () {
      call('s1', 'mcp__baocode__browser_screenshot', {'tabId': 1});
      answer('s1', [
        picture,
        {
          'type': 'text',
          'text': '[Image: source: /u/.claude/projects/p/tool-results/a.png]',
        },
      ]);
      final step = transcript.itemAt(0) as ToolCallItem;
      expect(step.images, hasLength(1));
      expect(step.output ?? '', isEmpty);
    });

    test('keeps where the CLI saved it, a file of the session', () {
      call('s1', 'mcp__baocode__browser_screenshot', {'tabId': 1});
      answer('s1', [
        picture,
        {'type': 'text', 'text': '[Image: source: /u/tool-results/a.png]'},
      ]);
      final step = transcript.itemAt(0) as ToolCallItem;
      expect(step.imageFiles, ['/u/tool-results/a.png']);
    });

    test('a step with a picture stays closed: it shows small', () {
      final image = ImageAttachment(
        bytes: base64Decode(_pixel),
        mediaType: 'image/png',
      );
      expect(
        defaultExpanded(
          ToolCallItem(kind: ToolKind.read, target: 'a.png', images: [image]),
        ),
        isFalse,
      );
    });

    test('an MCP tool’s are kept', () {
      call('m1', 'mcp__shots__take', {'url': 'https://example.com'});
      answer('m1', [picture]);
      final step = transcript.itemAt(0) as ToolCallItem;
      expect(step.kind, ToolKind.mcp);
      expect(step.images, hasLength(1));
    });
  });

  group('imagePixelSize', () {
    Uint8List bytes(List<int> list) => Uint8List.fromList(list);
    List<int> le16(int v) => [v & 0xFF, v >> 8];
    List<int> le32(int v) => [for (var i = 0; i < 4; i++) v >> (8 * i) & 0xFF];
    List<int> be16(int v) => [v >> 8, v & 0xFF];

    test('reads a PNG’s', () async {
      expect(imagePixelSize(await _png(1200, 300)), const Size(1200, 300));
    });

    test('reads a GIF’s, a BMP’s, a WebP’s', () {
      expect(
        imagePixelSize(
          bytes([...'GIF89a'.codeUnits, ...le16(64), ...le16(32)]),
        ),
        const Size(64, 32),
      );
      expect(
        imagePixelSize(
          bytes([
            ...'BM'.codeUnits,
            ...List.filled(16, 0),
            ...le32(40),
            ...le32(-30),
          ]),
        ),
        const Size(40, 30),
        reason: 'drawn from the top',
      );
      expect(
        imagePixelSize(
          bytes([
            ...'RIFF'.codeUnits,
            0,
            0,
            0,
            0,
            ...'WEBP'.codeUnits,
            ...'VP8X'.codeUnits,
            10,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            ...[799 & 0xFF, 799 >> 8, 0],
            ...[599 & 0xFF, 599 >> 8, 0],
          ]),
        ),
        const Size(800, 600),
      );
    });

    test('reads a JPEG’s, turned as its EXIF turns it', () {
      List<int> jpeg({int? orientation}) => [
        0xFF,
        0xD8,
        if (orientation != null) ...[
          0xFF,
          0xE1,
          ...be16(2 + 6 + 8 + 2 + 12 + 4),
          ...'Exif'.codeUnits,
          0,
          0,
          ...'MM'.codeUnits,
          0,
          42,
          0,
          0,
          0,
          8,
          0,
          1,
          0x01,
          0x12,
          0,
          3,
          0,
          0,
          0,
          1,
          ...be16(orientation),
          0,
          0,
          0,
          0,
          0,
          0,
        ],
        0xFF,
        0xC0,
        ...be16(17),
        8,
        ...be16(100),
        ...be16(200),
        ...List.filled(12, 0),
      ];
      expect(imagePixelSize(bytes(jpeg())), const Size(200, 100));
      expect(imagePixelSize(bytes(jpeg(orientation: 1))), const Size(200, 100));
      expect(imagePixelSize(bytes(jpeg(orientation: 6))), const Size(100, 200));
    });

    test('tells none of what is not a picture', () {
      expect(imagePixelSize(bytes(utf8.encode('hello'))), isNull);
      expect(imagePixelSize(bytes(const [0x89, 0x50, 0x4E, 0x47])), isNull);
    });
  });

  group('ContentImage', () {
    testWidgets('keeps its place till it shows, a light sweeping in it once '
        'it is long in coming', (tester) async {
      final bytes = (await tester.runAsync(() => _png(1200, 300)))!;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: ContentImage(
                image: ImageAttachment(bytes: bytes, mediaType: 'image/png'),
                onOpen: () {},
                menu: ImageMenu(
                  ImageAttachment(bytes: bytes, mediaType: 'image/png'),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(ImageShimmer), findsOneWidget);
      expect(
        tester.getSize(find.byType(ContentImage)),
        const Size(contentImageMaxWidth, contentImageMaxWidth / 4),
      );
      // The band of light, gone across on the shared clock's frames.
      final sweep = find.descendant(
        of: find.byType(ImageShimmer),
        matching: find.byType(DecoratedBox),
      );
      await tester.pump(StepClock.frame);
      expect(sweep, findsNothing, reason: 'still at first');
      await tester.pump(ImageShimmer.delay);
      await tester.pump(StepClock.frame);
      expect(sweep, findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse, reason: 'not every vsync');

      await _decode(tester);
      await tester.pumpAndSettle();
      expect(find.byType(ImageShimmer), findsNothing);
      expect(
        tester.getSize(find.byType(ContentImage)),
        const Size(contentImageMaxWidth, contentImageMaxWidth / 4),
        reason: 'where it was kept',
      );
    });
  });

  group('a fold', () {
    final image = ImageAttachment(
      bytes: base64Decode(_pixel),
      mediaType: 'image/png',
    );

    test('shows its steps’ pictures, not a failed one’s', () {
      expect(
        foldImages([
          ToolCallItem(kind: ToolKind.mcp, target: '', images: [image]),
          ToolCallItem(
            kind: ToolKind.mcp,
            target: '',
            status: ToolStatus.failed,
            images: [image],
          ),
          const ToolCallItem(kind: ToolKind.read, target: 'a.dart'),
        ]),
        [(image: image, file: null)],
      );
    });

    testWidgets('closed, shows them small: a click on one shows them whole, '
        'not the steps', (tester) async {
      var toggled = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: WorkFoldLine(
              worked: const Duration(seconds: 15),
              edits: (files: 0, added: 0, removed: 0),
              images: List.filled(5, (image: image, file: null)),
              expanded: false,
              onToggle: () => toggled++,
            ),
          ),
        ),
      );
      final thumbnails = find.descendant(
        of: find.byType(StepThumbnails),
        matching: find.byType(Image),
      );
      expect(thumbnails, findsNWidgets(4));
      expect(find.text('+1'), findsOneWidget);

      await tester.tap(thumbnails.at(1));
      await tester.pumpAndSettle();
      expect(find.text('2 / 5'), findsOneWidget);
      expect(toggled, 0, reason: 'the picture’s click, not the line’s');
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('15'));
      expect(toggled, 1);
    });
  });

  group('a tool’s picture shown whole', () {
    final a = ImageAttachment(
      bytes: base64Decode(_pixel),
      mediaType: 'image/png',
    );
    final b = ImageAttachment(
      bytes: base64Decode(_pixel),
      mediaType: 'image/png',
    );
    final c = ImageAttachment(
      bytes: base64Decode(_pixel),
      mediaType: 'image/png',
    );

    testWidgets('goes on to the chat’s others', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: ChatImages(
              all: () => [
                for (final image in [a, b, c]) (image: image, file: null),
              ],
              child: ToolImages(images: [(image: c, file: null)]),
            ),
          ),
        ),
      );
      await _decode(tester);
      await tester.tap(find.byType(ContentImage));
      await tester.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget, reason: 'where it is');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
    });

    testWidgets('has its file’s menu, a screenshot’s saved copy too', (
      tester,
    ) async {
      const saved = '/u/.claude/tool-results/shot.png';
      late BuildContext context;
      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: FileOpenScope(
            root: '/p',
            onOpen: (_) {},
            existence: existence,
            inPanel: true,
            onOpenInIde: (_) {},
            seen: const [saved],
            readBytes: (_) async => base64Decode(_pixel),
            child: Builder(
              builder: (c) {
                context = c;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      final menu = imageMenu(context, a, saved);
      expect(menu, isA<FileLinkMenu>());
      menu as FileLinkMenu;
      expect(menu.path, saved);
      expect(menu.onOpen, isNotNull, reason: 'in the side panel');
      expect(menu.onOpenInIde, isNotNull);
      expect(
        imageMenu(context, a, '/u/elsewhere.png'),
        isA<FileLinkMenu>(),
        reason: 'out of the project, the file all the same',
      );
      expect(imageMenu(context, a, null), isA<ImageMenu>());
    });
  });

  group('ToolCallRow', () {
    testWidgets('a step about a file that opens to more has one chevron: '
        'its click toggles', (tester) async {
      var (opened, toggled) = (0, 0);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StepHeader(
              verb: 'Read',
              object: 'a.png',
              expanded: true,
              onOpen: () => opened++,
              onToggle: () => toggled++,
            ),
          ),
        ),
      );
      expect(find.byIcon(Icons.chevron_right_rounded), findsOneWidget);
      await tester.tap(find.text('Read a.png', findRichText: true));
      expect((opened, toggled), (0, 1));
    });

    testWidgets('opens to the picture read, at most so wide', (tester) async {
      final bytes = (await tester.runAsync(() => _png(1200, 300)))!;
      Widget row({required bool expanded}) => MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ToolCallRow(
            kind: ToolKind.read,
            target: 'shot.png',
            path: '/p/shot.png',
            images: [ImageAttachment(bytes: bytes, mediaType: 'image/png')],
            expanded: expanded,
            onToggle: () {},
          ),
        ),
      );
      await tester.pumpWidget(row(expanded: false));
      expect(find.byType(ContentImage), findsNothing);
      expect(
        tester.getSize(find.byType(StepThumbnails)),
        const Size(
          StepThumbnails.gap + StepThumbnails.width,
          StepThumbnails.height,
        ),
        reason: 'small after its line while closed',
      );

      await tester.pumpWidget(row(expanded: true));
      await _decode(tester);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(StepThumbnails),
          matching: find.byType(Image),
        ),
        findsNothing,
        reason: 'gone as it opens',
      );
      expect(
        tester.getSize(find.byType(StepThumbnails)).width,
        0,
        reason: 'the space before it gone with it',
      );
      final size = tester.getSize(
        find.descendant(
          of: find.byType(ContentImage),
          matching: find.byType(Image),
        ),
      );
      expect(size.width, contentImageMaxWidth);
      expect(size.height, contentImageMaxWidth / 4, reason: 'its proportions');
    });

    testWidgets(
      'loads Read image file from disk when inline images are absent',
      (tester) async {
        ChatFileImageCache.clear();
        final bytes = (await tester.runAsync(() => _png(120, 60)))!;
        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        Widget row({required bool expanded}) => MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: FileOpenScope(
              root: '/p',
              onOpen: (_) {},
              existence: existence,
              readBytes: (_) async => bytes,
              child: ToolCallRow(
                kind: ToolKind.read,
                target: 'hero.webp',
                path: '/p/hero.webp',
                expanded: expanded,
                onToggle: () {},
              ),
            ),
          ),
        );
        await tester.pumpWidget(row(expanded: false));
        await _decode(tester);
        await _decode(tester);
        expect(find.byType(StepFileThumbnails), findsOneWidget);
        expect(find.byType(ContentImage), findsNothing);

        await tester.pumpWidget(row(expanded: true));
        await _decode(tester);
        await _decode(tester);
        await tester.pumpAndSettle();
        expect(find.byType(ToolFileImages), findsOneWidget);
        expect(find.byType(ContentImage), findsOneWidget);
      },
    );
  });

  group('an image in a message', () {
    late List<String> read;

    Future<void> pump(
      WidgetTester tester,
      String markdown, {
      List<String> seen = const [],
      List<String> shownRoots = const [],
      String root = '/p',
      List<String> roots = const [],
      Future<bool> Function(String)? exists,
      String? host,
      bool allowLocal = true,
      ValueChanged<FileOpenRequest>? onOpen,
      Future<Object?> Function(String path)? fileStamp,
      Future<Uint8List> Function(String path)? readBytes,
    }) async {
      read = [];
      final bytes = base64Decode(_pixel);
      final existence = FileExistence(exists ?? (_) async => true);
      addTearDown(existence.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: FileOpenScope(
              root: root,
              roots: roots,
              host: host,
              local: host == null,
              allowLocal: allowLocal,
              onOpen: onOpen ?? (_) {},
              existence: existence,
              seen: seen,
              shownRoots: shownRoots,
              fileStamp: fileStamp,
              readBytes:
                  readBytes ??
                  (path) async {
                    read.add(path);
                    return bytes;
                  },
              child: SingleChildScrollView(child: MarkdownView(markdown)),
            ),
          ),
        ),
      );
      // Read, then decoded.
      await _decode(tester);
      await _decode(tester);
    }

    testWidgets('of the project shows', (tester) async {
      await pump(tester, '看这张：\n\n![首页](shots/home.png)');
      expect(read, ['/p/shots/home.png']);
      expect(find.byType(ContentImage), findsOneWidget);
    });

    testWidgets('keeps a place while it is read', (tester) async {
      final reading = Completer<Uint8List>();
      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: FileOpenScope(
              root: '/p',
              onOpen: (_) {},
              existence: existence,
              readBytes: (path) => reading.future,
              child: MarkdownView('![a](a.png)'),
            ),
          ),
        ),
      );
      expect(find.byType(ImageShimmer), findsOneWidget);
      final place = tester.getSize(find.byType(ImageShimmer));
      expect(place.width / place.height, closeTo(16 / 9, .01));
      reading.complete(base64Decode(_pixel));
      await _decode(tester);
      await _decode(tester);
      await tester.pumpAndSettle();
      expect(find.byType(ImageShimmer), findsNothing);
      expect(find.byType(ContentImage), findsOneWidget);
    });

    testWidgets('a screenshot saved outside the project is its tag', (
      tester,
    ) async {
      const shot = '/u/.claude/projects/p/s/tool-results/shot.png';
      await pump(tester, '存在 [shot.png]($shot)', seen: [shot]);
      expect(find.byType(FileImageChip), findsOneWidget);
      expect(read, [shot]);
    });

    testWidgets('another file outside the project is no link', (tester) async {
      await pump(tester, '看 [钥匙](/u/.ssh/id.png) 和 ![](/u/a.png)');
      expect(find.byType(FileImageChip), findsNothing);
      expect(find.byType(ContentImage), findsNothing);
      expect(read, isEmpty);
    });

    testWidgets('files outside the project are not read automatically', (
      tester,
    ) async {
      await pump(tester, '![](/u/a.png)');
      expect(find.byType(ContentImage), findsNothing);
      expect(read, isEmpty);
      // A link to it, which a click reads.
      expect(find.text('a.png'), findsOneWidget);
      expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    });

    testWidgets('a screenshot in a sibling project opens only on click', (
      tester,
    ) async {
      const shot = '/Volumes/Work 1/other/dist/shots/地图-浅色.png';
      await pump(
        tester,
        '![测试画面](<$shot>)\n\n![](/other/private.png)',
        seen: ['/tmp/shot.png'],
      );
      final link = find.text('测试画面');
      expect(link, findsOneWidget);
      final menu = fileLinkMenuAt(tester.element(link), tester.getCenter(link));
      expect((menu as FileLinkMenu).path, shot);
      expect(menu.onPreview, isNotNull);
      expect(read, isEmpty);

      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(read, [shot], reason: 'no gallery prefetch of other files');
      expect(find.byType(InteractiveViewer), findsOneWidget);
    });

    testWidgets('a picture in a web link opens the link alone', (tester) async {
      final web = <String>[];
      debugOpenExternal = (target) async {
        web.add(target);
        return true;
      };
      addTearDown(() => debugOpenExternal = null);
      await pump(
        tester,
        '[![outside](/other/a.png)](https://example.com/1)\n\n'
        '[![missing](gone.png)](https://example.com/2)\n\n'
        '[![inside](a.png)](https://example.com/3)\n\n'
        '[![badge](https://img.example.com/b.svg)](https://example.com/4)',
        readBytes: (path) async {
          read.add(path);
          if (path.endsWith('gone.png')) throw const FileSystemException();
          return base64Decode(_pixel);
        },
      );
      read.clear();
      for (final (i, target) in [
        find.text('outside'),
        find.text('missing'),
        find.byType(ContentImage),
        find.text('[badge]'),
      ].indexed) {
        await tester.tapAt(tester.getCenter(target));
        await tester.pumpAndSettle();
        expect(web, ['https://example.com/${i + 1}']);
        web.clear();
        expect(read, isEmpty);
        expect(find.byType(InteractiveViewer), findsNothing);
      }
      // Its own menu still.
      final image = find.byType(ContentImage);
      final menu = fileLinkMenuAt(
        tester.element(image),
        tester.getCenter(image),
      );
      expect((menu as FileLinkMenu).path, '/p/a.png');
    });

    testWidgets('a picture linking to itself opens one preview', (
      tester,
    ) async {
      // A file link shows as the file's tag, not the picture.
      await pump(tester, '[![shot](/other/a.png)](/other/a.png)');
      await tester.tapOnText(find.textRange.ofSubstring('a.png'));
      await tester.pumpAndSettle();
      expect(read, ['/other/a.png']);
      expect(
        find.byType(InteractiveViewer, skipOffstage: false),
        findsOneWidget,
      );
    });

    testWidgets('SVG opens in the file viewer only on click', (tester) async {
      final opened = <FileOpenRequest>[];
      await pump(
        tester,
        '![icon](icon.svg)\n\n![plan](</other/Plan 1.SVG>)\n\n'
        '![page](index.html)',
        onOpen: opened.add,
      );
      expect(opened, isEmpty);
      expect(find.byType(ContentImage), findsNothing);
      await tester.tap(find.text('icon'));
      await tester.tap(find.text('plan'));
      await tester.tap(find.text('[page]'));
      await tester.pumpAndSettle();
      expect(opened.map((r) => r.path), ['/p/icon.svg', '/other/Plan 1.SVG']);
      expect(read, isEmpty);
    });

    testWidgets('a local: image in an SSH chat opens on the viewer only', (
      tester,
    ) async {
      final opened = <FileOpenRequest>[];
      await pump(
        tester,
        '![local](<local:/Downloads/a b.png>)',
        host: 'devbox',
        onOpen: opened.add,
      );
      expect(opened, isEmpty);
      await tester.tap(find.text('local'));
      expect(opened.single.path, '/Downloads/a b.png');
      expect(opened.single.local, isTrue);
      expect(opened.single.readOnly, isTrue);
      expect(read, isEmpty);
    });

    testWidgets("another computer's conversation opens no file of this one", (
      tester,
    ) async {
      // As DesktopFileLinks has it, but with a reader to see what it reads.
      final opened = <FileOpenRequest>[];
      await pump(
        tester,
        '![marked](local:/etc/marked.png)\n\n'
        '![absolute](/etc/absolute.png)\n\n'
        '![url](file:///etc/url.png)\n\n'
        '[![linked](local:/etc/linked.png)](local:/etc/linked.png)\n\n'
        '[text](local:/etc/text.png)',
        root: '.',
        host: 'other',
        allowLocal: false,
        onOpen: opened.add,
      );
      expect(find.byType(ContentImage), findsNothing);
      for (final label in ['[marked]', '[absolute]', '[url]', '[linked]']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      await tester.tapOnText(find.textRange.ofSubstring('text'));
      await tester.pumpAndSettle();
      expect(read, isEmpty, reason: 'nothing read here');
      expect(find.byType(InteractiveViewer), findsNothing);
      // Only what is not marked asks its host, never for a file of this one.
      expect(
        [for (final request in opened) (request.path, request.local)],
        [('/etc/absolute.png', false), ('/etc/url.png', false)],
      );
    });

    testWidgets('an image that was not ready can be retried in place', (
      tester,
    ) async {
      var attempts = 0;
      await pump(
        tester,
        '![later](later.png)',
        readBytes: (_) async {
          if (++attempts == 1) throw Exception('not ready');
          return base64Decode(_pixel);
        },
      );
      expect(attempts, 1);
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      await tester.tap(find.text('later'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.byType(ContentImage), findsOneWidget);
    });

    testWidgets('retry finds a new image in another workspace folder', (
      tester,
    ) async {
      const shot = '/b/shots/late.png';
      var ready = false;
      final opened = <FileOpenRequest>[];
      await pump(
        tester,
        '![late](shots/late.png)\n\n![other](/a/other.png)',
        roots: ['/a', '/b'],
        // A cached directory listing can lag behind the actual files.
        exists: (_) async => false,
        onOpen: opened.add,
        fileStamp: (_) async => 1,
        readBytes: (path) async {
          read.add(path);
          if (path == '/a/other.png' || (ready && path == shot)) {
            return base64Decode(_pixel);
          }
          throw const FileSystemException('not found');
        },
      );
      expect(find.text('late'), findsOneWidget);
      ready = true;
      read.clear();
      await tester.tap(find.text('late'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(read, ['/a/shots/late.png', shot]);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.byType(ContentImage), findsNWidgets(2));
      final first = find.byType(ContentImage).first;
      final menu = tester.widget<ContentImage>(first).menu as FileLinkMenu;
      expect(menu.path, shot);
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
      expect(read, ['/a/shots/late.png', shot]);
    });

    testWidgets('retry skips paths that leave the workspace', (tester) async {
      final listing = Completer<bool>();
      await pump(
        tester,
        '![late](../late.png)',
        roots: ['/p/sub', '/outside/sub', '/b/sub', '/b'],
        exists: (_) => listing.future,
        readBytes: (path) async {
          read.add(path);
          if (path == '/b/late.png') return base64Decode(_pixel);
          throw const FileSystemException();
        },
      );
      final link = find.text('late');
      final menu = fileLinkMenuAt(tester.element(link), tester.getCenter(link));
      (menu as FileLinkMenu).onPreview!();
      await tester.pumpAndSettle();
      // An older directory listing finishing late must not undo the retry.
      listing.complete(false);
      await tester.pumpAndSettle();
      expect(read, ['/p/late.png', '/p/late.png', '/b/late.png']);
      expect(find.byType(ContentImage), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      final files = tester.widget<FileOpenScope>(find.byType(FileOpenScope));
      expect(files.resolveShown('../late.png'), '/b/late.png');
    });

    testWidgets('a still missing image falls back to opening its file', (
      tester,
    ) async {
      final opened = <FileOpenRequest>[];
      await pump(
        tester,
        '![](shots/gone.png)',
        readBytes: (_) async => throw const FileSystemException('gone'),
        onOpen: opened.add,
      );
      expect(opened, isEmpty);
      await tester.tap(find.text('gone.png'));
      await tester.pumpAndSettle();
      expect(opened.single.path, '/p/shots/gone.png');
      expect(find.byType(InteractiveViewer), findsNothing);
    });

    testWidgets('a tool’s saved picture not read yet can be read again', (
      tester,
    ) async {
      var attempts = 0;
      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: FileOpenScope(
              root: '/p',
              onOpen: (_) {},
              existence: existence,
              readBytes: (_) async {
                if (++attempts == 1) throw Exception('not ready');
                return base64Decode(_pixel);
              },
              child: const ToolFileImages(files: ['/p/late.png']),
            ),
          ),
        ),
      );
      await _decode(tester);
      await _decode(tester);
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      await tester.tap(find.text('late.png'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.byType(ContentImage), findsOneWidget);
    });

    testWidgets('a picture whose file is gone shows broken, not an error', (
      tester,
    ) async {
      final folder = Directory.systemTemp.createTempSync('image-gone-');
      addTearDown(() => folder.deleteSync(recursive: true));
      // Its files are real ones: made and written outside the fake clock.
      final attachment = (await tester.runAsync(() async {
        final store = PictureFolder(folder.path);
        addTearDown(store.close);
        final attachment = ImageAttachment(
          bytes: await _noise(128),
          mediaType: 'image/png',
        );
        store.keep(attachment.picture);
        await store.settled;
        folder
            .listSync(recursive: true)
            .whereType<File>()
            .singleWhere((file) => !file.path.endsWith('lock'))
            .deleteSync();
        for (var i = 0; attachment.picture.inMemory != null && i < 400; i++) {
          Uint8List(8 << 20)[0] = 1;
          await Future<void>.delayed(Duration.zero);
        }
        return attachment;
      }))!;
      expect(attachment.picture.inMemory, isNull);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: ContentImage(
              image: attachment,
              onOpen: () {},
              menu: ImageMenu(attachment),
            ),
          ),
        ),
      );
      await _decode(tester);
      await _decode(tester);
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      // As big as it was.
      final size = tester.getSize(find.byType(ContentImage));
      expect(size.width, size.height);
      expect(tester.takeException(), isNull);
    });

    test('a picture too large to show inline is not kept for it', () async {
      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      var reads = 0;
      final files = FileOpenScope(
        root: '/p',
        onOpen: (_) {},
        existence: existence,
        readBytes: (_) async {
          reads++;
          return base64Decode(_pixel);
        },
        child: const SizedBox.shrink(),
      );
      await ChatFileImageCache.update(
        files,
        '/p/large.png',
        ImageAttachment(
          bytes: Uint8List(ChatFileImageCache.maxBytes + 1),
          mediaType: 'image/png',
        ),
      );
      final kept = await ChatFileImageCache.readOf(
        files,
        '/p/large.png',
      ).future;
      expect(reads, 1, reason: 'read for itself, not the large one');
      expect(kept!.bytes.length, lessThan(ChatFileImageCache.maxBytes));
    });

    testWidgets('of the web is not fetched: a link', (tester) async {
      await pump(tester, '![logo](https://example.com/logo.png?d=secret)');
      expect(find.byType(ContentImage), findsNothing);
      expect(find.byType(Image), findsNothing);
      expect(find.text('[logo]'), findsOneWidget);
    });

    testWidgets('shows whole on a click, the others an arrow away', (
      tester,
    ) async {
      await pump(tester, '![a](a.png)\n\n![b](b.png)');
      expect(find.byType(ContentImage), findsNWidgets(2));
      await tester.tap(find.byType(ContentImage).last);
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('image-previous')));
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
    });

    testWidgets(
      'angle-bracketed spaced images under shownRoots render without being in seen',
      (tester) async {
        const brainDir =
            '/Users/leokun/Library/Application Support/baocode/antigravity/home/antigravity-cli/brain';
        const dark =
            '$brainDir/737cda3c-a6f8-4c9c-9b28-b70646d10f87/scratch/shots/kernel-switch-inline-dark.png';
        const light =
            '$brainDir/737cda3c-a6f8-4c9c-9b28-b70646d10f87/scratch/shots/kernel-switch-inline-light.png';
        const message =
            '抱歉，刚才复用了同名文件路径，聊天窗口直接命中的是旧图缓存。换了新文件名展示新版极简效果：\n\n'
            '**暗色主题（Bao Dark）**\n'
            '![新版暗色主题预览](<$dark>)\n\n'
            '**亮色主题（Bao Light）**\n'
            '![新版亮色主题预览](<$light>)';
        await pump(tester, message, shownRoots: const [brainDir]);
        expect(read, [dark, light]);
        expect(find.byType(ContentImage), findsNWidgets(2));
      },
    );

    testWidgets(
      'unclosed angle-bracket spaced links and images under shownRoots still render',
      (tester) async {
        const brainDir =
            '/Users/leokun/Library/Application Support/baocode/antigravity/home/antigravity-cli/brain';
        const hero =
            '$brainDir/25f96d45-05bd-4255-a8a7-d80a3b3d213d/scratch/baocode-brand-kit/baocode-hero.webp';
        const peek =
            '$brainDir/25f96d45-05bd-4255-a8a7-d80a3b3d213d/scratch/baocode-brand-kit/baocode-peek.webp';
        const message =
            '- **主视觉坐姿**：[baocode-hero.webp](<$hero)\n\n'
            '![趴边预览](<$peek)';
        await pump(tester, message, shownRoots: const [brainDir]);
        expect(read, [hero, peek]);
        expect(find.byType(FileImageChip), findsOneWidget);
        expect(find.byType(ContentImage), findsOneWidget);
      },
    );

    testWidgets('reloads a cached image when its file stamp changes on disk', (
      tester,
    ) async {
      final v1 = (await tester.runAsync(() => _png(100, 50)))!;
      final v2 = (await tester.runAsync(() => _png(200, 50)))!;
      var version = 1;
      var reads = 0;
      Future<Uint8List> readBytes(String path) async {
        reads++;
        return version == 1 ? v1 : v2;
      }

      Future<Object?> stamp(String path) async => version;

      final existence = FileExistence((_) async => true);
      addTearDown(existence.dispose);
      Future<void> mount(Key key) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: FileOpenScope(
                root: '/p',
                onOpen: (_) {},
                existence: existence,
                readBytes: readBytes,
                fileStamp: stamp,
                child: MarkdownView(key: key, '![shot](shots/same.png)'),
              ),
            ),
          ),
        );
        await _decode(tester);
        await _decode(tester);
      }

      await mount(const ValueKey('first'));
      expect(reads, 1);
      expect(
        tester.widget<ContentImage>(find.byType(ContentImage)).image.bytes,
        v1,
      );

      // Same stamp: reuses cache without re-reading.
      await mount(const ValueKey('second'));
      expect(reads, 1);
      expect(
        tester.widget<ContentImage>(find.byType(ContentImage)).image.bytes,
        v1,
      );

      // Overwritten on disk: detects new stamp and reloads v2.
      version = 2;
      await mount(const ValueKey('third'));
      expect(reads, 2);
      expect(
        tester.widget<ContentImage>(find.byType(ContentImage)).image.bytes,
        v2,
      );
    });

    testWidgets(
      'retries a previously failed image read instead of caching null',
      (tester) async {
        final bytes = base64Decode(_pixel);
        var available = false;
        Future<Uint8List> readBytes(String path) async {
          if (!available) throw Exception('not ready yet');
          return bytes;
        }

        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        Future<void> mount(Key key) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: Scaffold(
                body: FileOpenScope(
                  root: '/p',
                  onOpen: (_) {},
                  existence: existence,
                  readBytes: readBytes,
                  child: MarkdownView(key: key, '![later](shots/later.png)'),
                ),
              ),
            ),
          );
          await _decode(tester);
          await _decode(tester);
        }

        await mount(const ValueKey('missing'));
        expect(find.byType(ContentImage), findsNothing);
        expect(find.text('later'), findsOneWidget);

        available = true;
        await mount(const ValueKey('present'));
        expect(find.byType(ContentImage), findsOneWidget);
      },
    );

    testWidgets(
      'Windows temp directory image with forward slashes renders inline',
      (tester) async {
        final readPaths = <String>[];
        final bytes = base64Decode(_pixel);
        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        const tempRoot = r'C:\Users\XPENG_USER\AppData\Local\Temp';
        const message =
            '飞书 CLI 的登录已过期，请扫码：\n\n'
            '![飞书授权二维码](C:/Users/XPENG_USER/AppData/Local/Temp/locany-feishu-6ZLip26s/feishu-qr.png)';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: FileOpenScope(
                root: r'D:\work\proj',
                paths: p.windows,
                onOpen: (_) {},
                existence: existence,
                shownRoots: const [tempRoot],
                readBytes: (path) async {
                  readPaths.add(path);
                  return bytes;
                },
                child: SingleChildScrollView(child: MarkdownView(message)),
              ),
            ),
          ),
        );
        await _decode(tester);
        await _decode(tester);
        expect(readPaths, [
          r'C:\Users\XPENG_USER\AppData\Local\Temp\locany-feishu-6ZLip26s\feishu-qr.png',
        ]);
        expect(find.byType(ContentImage), findsOneWidget);
      },
    );

    testWidgets('system temp image renders inline through tempFolderRoots', (
      tester,
    ) async {
      final tempImage = p.join(
        Directory.systemTemp.path,
        'locany-feishu-test',
        'feishu-qr.png',
      );
      await pump(tester, '![飞书授权二维码]($tempImage)', shownRoots: tempFolderRoots);
      expect(read, [p.normalize(tempImage)]);
      expect(find.byType(ContentImage), findsOneWidget);
    });

    testWidgets(
      'seen images match tilde and Git Bash Windows paths in resolveShown',
      (tester) async {
        final readPaths = <String>[];
        final bytes = base64Decode(_pixel);
        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        const target = r'C:\Users\XPENG_USER\Desktop\qr.png';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: FileOpenScope(
                root: r'D:\work\proj',
                paths: p.windows,
                home: r'C:\Users\XPENG_USER',
                onOpen: (_) {},
                existence: existence,
                seen: const [target],
                readBytes: (path) async {
                  readPaths.add(path);
                  return bytes;
                },
                child: SingleChildScrollView(
                  child: MarkdownView(
                    '![a](~/Desktop/qr.png)\n\n![b](/c/Users/XPENG_USER/Desktop/qr.png)',
                  ),
                ),
              ),
            ),
          ),
        );
        await _decode(tester);
        await _decode(tester);
        expect(readPaths, [target]);
        expect(find.byType(ContentImage), findsNWidgets(2));
      },
    );

    testWidgets(
      'opening preview and copying refreshes overwritten image and updates mounted views',
      (tester) async {
        ChatFileImageCache.clear();
        final v1 = (await tester.runAsync(() => _png(100, 50)))!;
        final v2 = (await tester.runAsync(() => _png(200, 50)))!;
        var version = 1;
        Future<Uint8List> readBytes(String path) async =>
            version == 1 ? v1 : v2;
        Future<Object?> stamp(String path) async => version;

        final copied = <Uint8List>[];
        const channel = MethodChannel('baocode/window');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'writePasteboardImage') {
                final args = call.arguments as Map<Object?, Object?>;
                copied.add(args['bytes']! as Uint8List);
                return true;
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: FileOpenScope(
                root: '/p',
                onOpen: (_) {},
                existence: existence,
                readBytes: readBytes,
                fileStamp: stamp,
                child: const MarkdownView('![shot](shots/overwrite.png)'),
              ),
            ),
          ),
        );
        await _decode(tester);
        await _decode(tester);
        expect(
          tester.widget<ContentImage>(find.byType(ContentImage)).image.bytes,
          v1,
        );

        // Overwrite on disk while the existing MarkdownImage stays mounted.
        version = 2;
        await tester.tap(find.byType(ContentImage));
        await _decode(tester);
        await _decode(tester);

        // Preview shows v2, and the still-mounted inline MarkdownImage updated to v2.
        final previewImage = tester.widget<Image>(
          find.descendant(
            of: find.byType(InteractiveViewer),
            matching: find.byType(Image),
          ),
        );
        // Shown by the picture, not by its bytes (see PictureImage).
        expect((previewImage.image as PictureImage).picture.now, v2);
        expect(
          tester.widget<ContentImage>(find.byType(ContentImage)).image.bytes,
          v2,
        );

        // Copying from preview via shortcut copies v2, not cached v1.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
        expect(copied, [v2]);
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'FileImageChip refreshes cached image and copies updated bytes when file changes',
      (tester) async {
        ChatFileImageCache.clear();
        CopiedComposerImages.clear();
        final v1 = (await tester.runAsync(() => _png(60, 40)))!;
        final v2 = (await tester.runAsync(() => _png(120, 40)))!;
        var version = 1;
        Future<Uint8List> readBytes(String path) async =>
            version == 1 ? v1 : v2;
        Future<Object?> stamp(String path) async => version;

        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        Future<void> pumpChips(int count) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: Scaffold(
                body: FileOpenScope(
                  root: '/p',
                  onOpen: (_) {},
                  existence: existence,
                  readBytes: readBytes,
                  fileStamp: stamp,
                  child: Column(
                    children: [
                      for (var i = 0; i < count; i++)
                        MarkdownView(
                          key: ValueKey('msg-$i'),
                          '[shot](shots/chip.png)',
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await _decode(tester);
          await _decode(tester);
        }

        await pumpChips(1);
        final firstToken = tester.widget<SelectableToken>(
          find.byType(SelectableToken),
        );
        final copiedV1 = CopiedComposerImages.decode(
          composerEmbedsIn(firstToken.richText!()).single.embed.data,
        ).image;
        expect(copiedV1?.bytes, v1);

        // Overwrite on disk and mount a second message referencing the same path.
        version = 2;
        await pumpChips(2);

        // Both the older mounted chip and the newer chip must now copy v2.
        final tokens = tester
            .widgetList<SelectableToken>(find.byType(SelectableToken))
            .toList();
        expect(tokens, hasLength(2));
        for (final token in tokens) {
          final decoded = CopiedComposerImages.decode(
            composerEmbedsIn(token.richText!()).single.embed.data,
          ).image;
          expect(decoded?.bytes, v2);
        }
      },
    );

    testWidgets(
      'ToolImages right-click copy uses the displayed snapshot instead of a modified disk file',
      (tester) async {
        final snapshotBytes = (await tester.runAsync(() => _png(40, 40)))!;
        final diskBytes = (await tester.runAsync(() => _png(80, 40)))!;
        final snapshot = ImageAttachment(
          bytes: snapshotBytes,
          mediaType: 'image/png',
          name: 'snap.png',
        );

        final copied = <Uint8List>[];
        const channel = MethodChannel('baocode/window');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'writePasteboardImage') {
                final args = call.arguments as Map<Object?, Object?>;
                copied.add(args['bytes']! as Uint8List);
                return true;
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        final existence = FileExistence((_) async => true);
        addTearDown(existence.dispose);
        late ChatItemMenu menu;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: FileOpenScope(
                root: '/p',
                onOpen: (_) {},
                existence: existence,
                readBytes: (_) async => diskBytes,
                child: Builder(
                  builder: (context) {
                    menu = imageMenu(context, snapshot, '/p/snap.png');
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        );
        expect(menu, isA<FileLinkMenu>());
        (menu as FileLinkMenu).onCopyImage!.call();
        await tester.pump();
        expect(copied, [snapshotBytes]);
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'writePasteboardImage transcodes to PNG when native rejects non-PNG format',
      (tester) async {
        final pngBytes = (await tester.runAsync(() => _png(16, 16)))!;
        final calls = <(String, Uint8List)>[];
        const channel = MethodChannel('baocode/window');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'writePasteboardImage') {
                final args = call.arguments as Map<Object?, Object?>;
                final type = args['type']! as String;
                final bytes = args['bytes']! as Uint8List;
                calls.add((type, bytes));
                return type == 'image/png';
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        final wrote = await tester.runAsync(
          () => WindowControls.writePasteboardImage(
            ImageAttachment(bytes: pngBytes, mediaType: 'image/webp'),
          ),
        );
        expect(wrote, isTrue);
        expect(calls.map((c) => c.$1), ['image/webp', 'image/png']);
        // PNG signature on the fallback write.
        expect(calls.last.$2.take(4), [0x89, 0x50, 0x4E, 0x47]);
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );
  });
}
