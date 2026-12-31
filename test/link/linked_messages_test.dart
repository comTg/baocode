import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:bao_markdown/bao_markdown.dart';
import 'package:baocode/chat/chat_find.dart';
import 'package:baocode/chat/chat_history_view.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart' show ComposerMessage;
import 'package:baocode/chat/composer/composer_controller.dart';
import 'package:baocode/chat/composer/composer_embeds.dart'
    show ComposerImageChip;
import 'package:baocode/chat/widgets/user_message_bubble.dart';
import 'package:baocode/ide/ide_hover.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/link/desktop_link.dart';
import 'package:baocode/link/link_host.dart';
import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/main.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/settings/app_settings.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_link_platform.dart';

/// A 1x1 PNG.
final _png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhg'
  'GAWjR9awAAAABJRU5ErkJggg==',
);

class _Kernel
    with KernelEventSource
    implements AgentKernel, RewindsConversation, AcceptsImages {
  _Kernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  final sent = <KernelTurn>[];
  int rewinds = 0;
  bool throwsOnRewind = false;
  String? active;

  @override
  KernelHealth get health => KernelHealth.ready;

  @override
  String? get sessionId => 'fixture-session';

  @override
  Future<void> get stopped => Future.value();

  @override
  void send(KernelTurn turn) {
    sent.add(turn);
    active = turn.id;
    emit(TurnStarted(nextSeq, turn.id));
    emit(
      ItemUpserted(
        nextSeq,
        turn.id,
        UserMessageItem(text: turn.text, images: turn.images),
      ),
    );
  }

  void reply(String text, {String? id}) => emit(
    ItemUpserted(
      nextSeq,
      id ?? 'reply-${sent.length}',
      AssistantTextItem(text),
    ),
  );

  void end({bool interrupted = false}) {
    final id = active;
    if (id == null) return;
    active = null;
    emit(
      TurnEnded(
        nextSeq,
        id,
        interrupted: interrupted,
        worked: const Duration(seconds: 1),
      ),
    );
  }

  @override
  void cancel() => end(interrupted: true);

  @override
  Future<bool> rewind({
    required String itemId,
    required int index,
    required int turns,
    String? lastSeen,
  }) async {
    if (throwsOnRewind) throw StateError('lost');
    rewinds++;
    emit(Rewound(nextSeq, itemId: itemId, index: index));
    return true;
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release({bool force = false}) {}

  @override
  void dispose() => closeEvents();
}

class _Platform extends FakeLinkPlatform {
  _Platform(this._network, this.name);

  final MemoryLinkNetwork _network;
  final String name;

  @override
  MemoryLinkNetwork get network => _network;

  @override
  Future<DeviceInfo> device() async =>
      DeviceInfo(name: name, kind: 'mac', system: 'macOS');
}

/// A link to a computer that takes it all, recording what it is asked to
/// fork.
class _SpyLink extends DesktopLink {
  _SpyLink()
    : super(
        connect: (_) => throw UnimplementedError(),
        identity: () => throw UnimplementedError(),
        device: () => throw UnimplementedError(),
        save: () async {},
      );

  DesktopSession? _shown;

  @override
  DesktopSession? get session => _shown;

  @override
  set session(DesktopSession? value) => _shown = value;

  final forked = <int?>[];

  @override
  bool get supportsControls => true;

  @override
  bool get supportsConversationActions => true;

  @override
  Future<void> fork(
    DesktopSession current, {
    int? index,
    String text = '',
    List<ImageAttachment> images = const [],
    List<String> mentions = const [],
    List<int> stashes = const [],
  }) async => forked.add(index);
}

void main() {
  late MemoryLinkNetwork network;
  late LinkHost client;
  late LinkHost host;
  late Workspace workspace;
  late Workspace clientWorkspace;
  late AgentThread thread;
  late _Kernel kernel;

  Future<void> setUpLinks() async {
    network = MemoryLinkNetwork();
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'fixture',
      label: 'Fixture',
      description: '',
      icon: Icons.bolt,
      create: (_) => kernel = _Kernel(descriptor),
    );
    workspace = Workspace(
      projects: const [Project('BaoCode', '/project')],
      kernels: [descriptor],
    );
    clientWorkspace = Workspace(projects: const [], kernels: [descriptor]);
    thread = workspace.startAgent(workspace.projects.first);
    thread.session.attach();
    host = LinkHost(
      workspace: workspace,
      platform: _Platform(network, 'Studio'),
    );
    client = LinkHost(
      workspace: clientWorkspace,
      platform: _Platform(network, 'Laptop'),
    );
    await host.load();
    await client.load();
    addTearDown(() {
      client.dispose();
      host.dispose();
      workspace.dispose();
    });
  }

  /// A turn of the host's conversation: asked [text], answered [reply].
  void turn(String text, String reply, {bool interrupted = false}) {
    thread.session.send(ComposerMessage(text: text));
    kernel.reply(reply);
    kernel.end(interrupted: interrupted);
  }

  Future<DesktopSession> openLinked(
    WidgetTester tester,
    void Function() talk,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await setUpLinks();
    talk();
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    // What large pictures take to send runs off the test clock.
    for (var i = 0; i < 500 && client.desktops.session?.ready != true; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    return client.desktops.session!;
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  }

  Finder hover(String message) => find.byWidgetPredicate(
    (widget) => widget is IdeHover && widget.message == message,
  );

  Finder bubble(String text) => find.byWidgetPredicate(
    (widget) => widget is UserMessageBubble && widget.text == text,
  );

  Future<void> hoverBubble(WidgetTester tester, String text) async {
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await gesture.moveTo(tester.getCenter(bubble(text).first));
    await tester.pumpAndSettle();
  }

  String composerText(WidgetTester tester) {
    final editor = tester.widget<MarkdownEditor>(
      find.byWidgetPredicate(
        (w) =>
            w is MarkdownEditor &&
            w.placeholder == 'Continue this conversation…',
      ),
    );
    return (editor.controller as ComposerController).text;
  }

  Future<void> enterDraft(WidgetTester tester, String text) async {
    final composer = find.byWidgetPredicate(
      (w) =>
          w is MarkdownEditor && w.placeholder == 'Continue this conversation…',
    );
    tester.widget<MarkdownEditor>(composer).focusNode!.requestFocus();
    await tester.pump();
    tester.testTextInput.enterText(text);
    await tester.pump();
  }

  List<String> hostSaid() => [
    for (var i = 0; i < thread.session.itemCount; i++)
      if (thread.session.itemAt(i) case UserMessageItem(:final text)) text,
  ];

  List<String> linkedSaid(DesktopSession session) => [
    for (var i = 0; i < session.itemCount; i++)
      if (session.itemAt(i) case UserMessageItem(:final text)) text,
  ];

  testWidgets('runs the stopped turn again on the linked computer', (
    tester,
  ) async {
    final session = await openLinked(tester, () {
      turn('first', 'one');
      turn('second', 'half', interrupted: true);
    });
    expect(session.lastTurnInterrupted, isTrue);
    await tester.tap(hover('Run this turn again'));
    await tester.pumpAndSettle();
    expect(kernel.rewinds, 1);
    expect(kernel.sent.map((turn) => turn.text), ['first', 'second', 'second']);
    expect(hostSaid(), ['first', 'second']);
    expect(linkedSaid(session), ['first', 'second']);
    expect(hover('Run this turn again'), findsNothing);
    await close(tester);
  });

  testWidgets('takes the conversation back and puts the message in the '
      'linked composer, after what was typed', (tester) async {
    final image = ImageAttachment(
      bytes: _png,
      mediaType: 'image/png',
      number: 1,
    );
    final session = await openLinked(tester, () {
      turn('first', 'one');
      thread.session.send(
        ComposerMessage(text: 'look [Image #1]', images: [image]),
      );
      kernel.reply('two');
      kernel.end();
    });
    await enterDraft(tester, 'typed ');

    await hoverBubble(tester, 'look [Image #1]');
    await tester.tap(hover('Rewind to here'));
    await tester.pumpAndSettle();
    expect(find.text('Rewind to this message?'), findsOneWidget);
    await tester.tap(find.text('Rewind to here'));
    await tester.pumpAndSettle();

    expect(kernel.rewinds, 1);
    expect(hostSaid(), ['first']);
    expect(linkedSaid(session), ['first']);
    expect(composerText(tester), startsWith('typed look '));
    expect(find.byType(ComposerImageChip), findsOneWidget);
    await close(tester);
  });

  testWidgets('offers no rewind while the linked turn is under way', (
    tester,
  ) async {
    await openLinked(tester, () {
      turn('first', 'one');
      thread.session.send(const ComposerMessage(text: 'working'));
    });
    await hoverBubble(tester, 'first');
    expect(hover('Rewind to here'), findsNothing);
    // And the host turns it down.
    await expectLater(
      client.desktops.rewind(client.desktops.session!, 0, 'first'),
      throwsA(isA<LinkRemoteException>().having((e) => e.code, 'code', 'busy')),
    );
    expect(kernel.rewinds, 0);
    await close(tester);
  });

  testWidgets('the host refuses what cannot be run again or given back', (
    tester,
  ) async {
    final big = ImageAttachment(
      bytes: Uint8List(LinkLimits.sendImages + 1),
      mediaType: 'image/png',
      number: 1,
    );
    final session = await openLinked(tester, () {
      thread.session.send(ComposerMessage(text: 'big', images: [big]));
      kernel.reply('one');
      kernel.end();
      turn('second', 'two');
    });
    // Too large to come at first: had by paging back.
    expect(linkedSaid(session), ['second']);
    expect(session.hasEarlier, isTrue);
    unawaited(client.desktops.earlier());
    for (var i = 0; i < 500 && linkedSaid(session).length < 2; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(linkedSaid(session), ['big', 'second']);
    Future<void> refused(Future<Object?> asked, String code) => expectLater(
      asked,
      throwsA(isA<LinkRemoteException>().having((e) => e.code, 'code', code)),
    );
    // Neither stopped nor failed.
    await refused(client.desktops.retry(session, 2, 'second'), 'bad');
    // Not a message of the user's, and none at all.
    await refused(
      client.desktops.retry(session, 1, 'one'),
      LinkErrors.notFound,
    );
    await refused(
      client.desktops.rewind(session, 40, 'big'),
      LinkErrors.notFound,
    );
    await refused(client.desktops.rewind(session, 0, 'big'), 'tooLarge');
    // Another message than the one meant.
    await refused(
      client.desktops.rewind(session, 2, 'big'),
      LinkErrors.notFound,
    );
    expect(kernel.rewinds, 0);
    expect(hostSaid(), ['big', 'second']);
    await close(tester);
  });

  testWidgets('a subagent’s large pictures are fetched as they are shown', (
    tester,
  ) async {
    final bytes = [
      for (var i = 0; i < 6; i++)
        Uint8List(300 * 1024)..buffer.asByteData().setUint32(0, i),
    ];
    final session = await openLinked(tester, () {
      thread.session.send(const ComposerMessage(text: 'check'));
      kernel.emit(
        ItemUpserted(
          kernel.nextSeq,
          'agent',
          AgentItem(
            description: 'checks',
            id: 'agent',
            children: [
              for (final (i, shot) in bytes.indexed)
                ToolCallItem(
                  kind: ToolKind.other,
                  target: 'shot $i',
                  images: [
                    ImageAttachment(bytes: shot, mediaType: 'image/png'),
                  ],
                ),
            ],
          ),
        ),
      );
      kernel.end();
    });
    List<ImageAttachment> shots() => [
      for (var i = 0; i < session.itemCount; i++)
        if (session.itemAt(i) case AgentItem(:final children))
          for (final child in children) ...(child as ToolCallItem).images,
    ];
    final came = shots();
    expect(came, hasLength(6));
    expect(came.map((image) => image.picture.length), everyElement(300 * 1024));
    // None came with the conversation.
    expect(came.map((image) => image.picture.inMemory), everyElement(isNull));

    final loads = Future.wait([for (final image in came) image.picture.load()]);
    var loaded = false;
    unawaited(loads.whenComplete(() => loaded = true));
    for (var i = 0; i < 500 && !loaded; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(await loads, bytes);

    // The conversation going on, they are the same, not fetched again.
    turn('more', 'done');
    await tester.pumpAndSettle();
    final after = shots();
    for (final (i, image) in after.indexed) {
      expect(image.picture, same(came[i].picture));
    }
    await close(tester);
  });

  testWidgets('goes back to the message meant while earlier turns are read', (
    tester,
  ) async {
    // The same words each time: only where a message is tells them apart.
    final session = await openLinked(tester, () {
      for (var i = 0; i < 100; i++) {
        turn('go on', 'answer $i');
      }
    });
    expect(session.itemCount, lessThan(200));
    final meant = session.itemCount - 10;
    expect(session.itemAt(meant), isA<UserMessageItem>());
    unawaited(client.desktops.earlier());
    final message = session.rewindToMessage(meant);
    await tester.pumpAndSettle();
    expect((await message)?.text, 'go on');
    expect(kernel.rewinds, 1);
    expect(hostSaid(), hasLength(95));
    await close(tester);
  });

  testWidgets('tells apart a rewind with no answer, keeping the message', (
    tester,
  ) async {
    await openLinked(tester, () {
      turn('first', 'one');
      turn('second', 'two');
    });
    kernel.throwsOnRewind = true;
    await hoverBubble(tester, 'second');
    await tester.tap(hover('Rewind to here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rewind to here'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('The conversation may have gone back'),
      findsOneWidget,
    );
    expect(composerText(tester), 'second');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await close(tester);
  });

  testWidgets('finds what is in turns not read yet, reading them as it goes, '
      'and stops when closed', (tester) async {
    final session = await openLinked(tester, () {
      turn('needle early', 'first answer');
      for (var i = 0; i < 160; i++) {
        turn('message $i', 'answer $i');
      }
    });
    expect(session.hasEarlier, isTrue);
    final read = session.itemCount;
    final history = find.byType(ChatHistoryView);

    ChatHistoryView.find(
      tester.widget<ChatHistoryView>(history).key! as GlobalKey,
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(ChatFindBar),
        matching: find.byType(EditableText),
      ),
      'needle',
    );
    await tester.pumpAndSettle();

    expect(session.hasEarlier, isFalse);
    expect(session.itemCount, greaterThan(read));
    final bar = tester.widget<ChatFindBar>(find.byType(ChatFindBar));
    expect(bar.find.matches, hasLength(1));
    expect(bar.find.current, 0);
    expect(find.text('needle early'), findsWidgets);
    await close(tester);
  });

  testWidgets('closing the find ends the reading', (tester) async {
    final session = await openLinked(tester, () {
      for (var i = 0; i < 300; i++) {
        turn('message $i', 'answer $i');
      }
    });
    final key =
        tester.widget<ChatHistoryView>(find.byType(ChatHistoryView)).key!
            as GlobalKey;
    ChatHistoryView.find(key);
    await tester.pump();
    final bar = tester.widget<ChatFindBar>(find.byType(ChatFindBar));
    bar.find.text.text = 'nowhere';
    await tester.pump();
    bar.find.hide();
    await tester.pumpAndSettle();
    // The page asked for comes in; no more follow it.
    expect(session.hasEarlier, isTrue);
    final read = session.itemCount;
    await tester.pumpAndSettle();
    expect(session.itemCount, read);
    await close(tester);
  });

  test('forks from the host item a turn footer is under', () {
    final link = _SpyLink();
    addTearDown(link.dispose);
    final session = DesktopSession('one', link: link);
    link.session = session;
    Map<String, Object?> user(String text) => {'t': 'user', 'text': text};
    Map<String, Object?> said(String text) => {'t': 'text', 'text': text};
    session.apply(
      LinkSessionUpdate(
        session: 'one',
        start: 0,
        // One this app has no item for: the host still counts it.
        items: [
          user('a'),
          {'t': 'newer'},
          said('b'),
          user('c'),
        ],
        count: 4,
        canFork: true,
      ),
    );
    expect(session.itemCount, 3);
    session.forkAfter(1)!();
    return Future<void>(() => expect(link.forked, [2]));
  });
}
