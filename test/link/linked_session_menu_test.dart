import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:baocode/chat/chat_session.dart' show ComposerMessage;
import 'package:baocode/ide/ide_commands.dart' show ideUsesMacKeys;
import 'package:baocode/ide/ide_spinning.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/icons/project_icon.dart';
import 'package:baocode/icons/project_icon_picker.dart';
import 'package:baocode/link/desktop_link.dart';
import 'package:baocode/link/link_host.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/sidebar/thread_tag_picker.dart';
import 'package:baocode/sidebar/thread_tag_view.dart';
import 'package:baocode/workspace/agent_title.dart';
import 'package:baocode/workspace/thread_tag.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_link_platform.dart';

class _SharedPlatform extends FakeLinkPlatform {
  _SharedPlatform(this._network, this.name);

  final MemoryLinkNetwork _network;
  final String name;

  @override
  MemoryLinkNetwork get network => _network;

  @override
  Future<DeviceInfo> device() async =>
      DeviceInfo(name: name, kind: 'mac', system: 'macOS');
}

class _KeptCatalog implements SessionCatalog {
  _KeptCatalog(this.records);

  final List<SessionRecord> records;

  @override
  Future<List<ProjectRecord>> projects() async => [
    for (final path in {for (final r in records) r.cwd})
      ProjectRecord(
        path: path,
        sessions: [
          for (final r in records)
            if (r.cwd == path) r,
        ],
      ),
  ];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => const [];

  @override
  Future<void> delete(String id) async {}
}

KernelDescriptor _claude(List<SessionRecord> records) {
  late final KernelDescriptor claude;
  return claude = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    icon: Icons.auto_awesome_rounded,
    description: '',
    catalog: _KeptCatalog(records),
    create: (context) =>
        ClaudeCodeKernel(claude, context, start: MockClaudeCodeTransport.start),
  );
}

SessionRecord _kept(String id, int minutesAgo) => SessionRecord(
  id: id,
  title: 'Chat $id',
  updatedAt: DateTime.now().subtract(Duration(minutes: minutesAgo)),
  cwd: '/tmp/project',
);

/// Two computers paired over an in-memory network, the client's sidebar
/// listing the other's conversations.
class _Pair {
  _Pair(this.hostWorkspace, this.clientWorkspace, this.host, this.client);

  final Workspace hostWorkspace;
  final Workspace clientWorkspace;
  final LinkHost host;
  final LinkHost client;

  DesktopLink get link => client.desktops;

  AgentThread thread(String id) =>
      hostWorkspace.threads.firstWhere((one) => one.record?.id == id);

  Set<String> tagsOf(String id) => {
    for (final tag in hostWorkspace.tagsOf(thread(id))) tag.label,
  };
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
  await tester.pumpAndSettle();
}

Widget _sidebar(Workspace workspace, DesktopLink link) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.centerLeft,
      child: SizedBox(
        width: 320,
        height: 900,
        child: ListenableBuilder(
          listenable: link,
          builder: (context, _) => Sidebar(
            workspace: workspace,
            linkedDesktop: link,
            onNewLinkedChat: (_) {},
            onCollapse: () {},
          ),
        ),
      ),
    ),
  ),
);

void _view(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(ThreadTagPicker.close);
  addTearDown(ProjectIconPicker.close);
}

Future<_Pair> _pair(WidgetTester tester, {AgentTitler? titler}) async {
  _view(tester);
  final network = MemoryLinkNetwork();
  final hostWorkspace = Workspace(
    kernels: [
      _claude([_kept('a', 1), _kept('b', 2), _kept('c', 3)]),
    ],
    titler: titler,
  );
  final clientWorkspace = Workspace(kernels: [_claude(const [])]);
  await tester.runAsync(hostWorkspace.load);
  final host = LinkHost(
    workspace: hostWorkspace,
    platform: _SharedPlatform(network, 'Studio'),
  );
  final client = LinkHost(
    workspace: clientWorkspace,
    platform: _SharedPlatform(network, 'Laptop'),
  );
  await host.load();
  await client.load();
  addTearDown(() {
    client.dispose();
    host.dispose();
    clientWorkspace.dispose();
    hostWorkspace.dispose();
  });
  await tester.pump();
  final offer = (await host.beginDesktopPairing())!;
  final pairing = await client.desktops.beginPairing(offer.uri);
  host.approveDesktopPairing();
  await client.desktops.confirmPairing(pairing);
  await tester.pumpWidget(_sidebar(clientWorkspace, client.desktops));
  await _settle(tester);
  return _Pair(hostWorkspace, clientWorkspace, host, client);
}

Future<void> _close(WidgetTester tester, _Pair pair) async {
  ThreadTagPicker.close();
  await tester.pumpWidget(const SizedBox.shrink());
  pair.link.selectHost(null);
  unawaited(pair.host.setDesktopEnabled(false));
  await _settle(tester);
}

/// Its title alone, or with its project's name beside it.
Finder _row(String title) => find.descendant(
  of: find.byType(Sidebar),
  matching: find.textContaining(title, findRichText: true),
);

Future<void> _menu(WidgetTester tester, String title) async {
  await tester.tap(_row(title), buttons: kSecondaryMouseButton);
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String item) async {
  await tester.tap(find.text(item));
  await _settle(tester);
}

Future<void> _modifierTap(
  WidgetTester tester,
  String title, {
  bool shift = false,
}) async {
  final key = shift
      ? LogicalKeyboardKey.shiftLeft
      : ideUsesMacKeys
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(key);
  await tester.tap(_row(title));
  await tester.sendKeyUpEvent(key);
  await tester.pumpAndSettle();
}

Finder _semanticButton(Type scope, String label) => find.descendant(
  of: find.byType(scope),
  matching: find.byWidgetPredicate(
    (widget) =>
        widget is Semantics &&
        widget.properties.button == true &&
        widget.properties.label == label,
  ),
);

/// A host that only records what it is asked, for requests this computer's
/// own host does not answer yet.
class _FakeHost {
  _FakeHost(MemoryLinkNetwork network, this.name, this.titles)
    : identity = LinkIdentity.generate() {
    network.node(identity.id).incoming.listen((connection) async {
      await LinkPeer.accept(connection, onRequest: _answer);
    });
  }

  final String name;
  final LinkIdentity identity;
  final Map<String, String> titles;
  final requests = <(String, Map<String, Object?>)>[];

  /// Whether it answers nothing, as when the connection died.
  bool silent = false;

  /// Whether it says it takes its projects' menu, which it then refuses.
  bool projectMenu = false;

  Map<String, Object?> get _device =>
      DeviceInfo(name: name, kind: 'mac', system: 'macOS').toJson();

  Map<String, Object?> get json => {'id': identity.id, 'device': _device};

  Future<Object?> _answer(String method, Map<String, Object?> params) async {
    requests.add((method, params));
    if (silent) return Completer<Object?>().future;
    switch (method) {
      case LinkMethods.hello:
        return {
          'desktop': true,
          'device': _device,
          'sessionControls': true,
          'sessionMenu': true,
          'conversationActions': true,
          'projectMenu': projectMenu,
        };
      case LinkMethods.state:
        var minutes = 0;
        return LinkState(
          device: DeviceInfo.fromJson(_device),
          projects: const [ProjectInfo(id: '/p', name: 'p', path: '/p')],
          sessions: [
            for (final MapEntry(:key, :value) in titles.entries)
              SessionSummary(
                id: key,
                sessionId: key,
                project: '/p',
                title: value,
                updatedAt: DateTime.now().subtract(
                  Duration(minutes: ++minutes),
                ),
              ),
          ],
        ).toJson();
      case LinkMethods.fork:
        titles['copy'] = 'The copy';
        return {'session': 'copy'};
      case LinkMethods.archiveProject:
        throw const LinkRemoteException(LinkErrors.notFound, 'No project');
      default:
        return <String, Object?>{};
    }
  }
}

Future<DesktopLink> _fakeLink(
  WidgetTester tester,
  MemoryLinkNetwork network,
  List<_FakeHost> hosts,
) async {
  final identity = LinkIdentity.generate();
  final node = network.node(identity.id);
  final link = DesktopLink(
    connect: node.connect,
    identity: () => identity,
    device: () =>
        const DeviceInfo(name: 'Laptop', kind: 'mac', system: 'macOS'),
    save: () async {},
  );
  link.restore([for (final host in hosts) host.json]);
  addTearDown(link.dispose);
  return link;
}

void main() {
  testWidgets('tags a linked conversation, and several, on its computer', (
    tester,
  ) async {
    final pair = await _pair(tester);
    pair.hostWorkspace.createThreadTag(label: 'urgent', color: 'charts.red');
    await _settle(tester);

    await _menu(tester, 'Chat a');
    await tester.tap(_semanticButton(ThreadTagMenuSection, 'urgent'));
    await _settle(tester);
    expect(pair.tagsOf('a'), {'urgent'});
    expect(find.byType(ThreadTagStrip), findsOneWidget);

    // Picked together: those without it get it.
    await tester.tap(_row('Chat a'));
    await _settle(tester);
    await _modifierTap(tester, 'Chat b');
    await _menu(tester, 'Chat b');
    expect(find.text('Archive 2 Agents'), findsOneWidget);
    expect(find.text('Rename'), findsNothing);
    await tester.tap(_semanticButton(ThreadTagMenuSection, 'urgent'));
    await _settle(tester);
    expect(pair.tagsOf('b'), {'urgent'});
    expect(pair.tagsOf('c'), isEmpty);
    expect(find.byType(ThreadTagStrip), findsNWidgets(2));

    // And lose it once they all have it.
    await _menu(tester, 'Chat a');
    await tester.tap(_semanticButton(ThreadTagMenuSection, 'urgent'));
    await _settle(tester);
    expect(pair.tagsOf('a'), isEmpty);
    expect(pair.tagsOf('b'), isEmpty);
    expect(find.byType(ThreadTagStrip), findsNothing);
    await _close(tester, pair);
  });

  testWidgets('makes a new tag there, and the picker offers no editing', (
    tester,
  ) async {
    final pair = await _pair(tester);
    await _modifierTap(tester, 'Chat a');
    await _modifierTap(tester, 'Chat c', shift: true);
    await _menu(tester, 'Chat b');
    await _choose(tester, 'Add Tag…');
    expect(find.byType(ThreadTagPicker), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byType(ThreadTagPicker),
        matching: find.byType(TextField),
      ),
      'later',
    );
    await tester.tap(_semanticButton(ThreadTagPicker, 'Add'));
    await _settle(tester);
    expect(find.byType(ThreadTagPicker), findsNothing);
    expect(pair.hostWorkspace.threadTags.map((tag) => tag.label), ['later']);
    for (final id in ['a', 'b', 'c']) {
      expect(pair.tagsOf(id), {'later'});
    }

    await _menu(tester, 'Chat b');
    expect(_semanticButton(ThreadTagMenuSection, 'Edit Tags…'), findsNothing);
    await _close(tester, pair);
  });

  testWidgets('its computer takes only the tags it has', (tester) async {
    final pair = await _pair(tester);
    final host = pair.link.host?.id ?? pair.link.hosts.single.id;
    Future<String?> refused(Future<Object?> call) => call.then(
      (_) => null,
      onError: (Object error) => (error as LinkRemoteException).code,
    );
    expect(
      await refused(pair.link.tagSession(host, 'a', 'nope', true)),
      LinkErrors.notFound,
    );
    expect(
      await refused(
        pair.link.createTag(host, 'a', label: 'x' * 33, color: null),
      ),
      'bad',
    );
    expect(
      await refused(
        pair.link.createTag(host, 'a', label: 'x', color: 'charts.pink'),
      ),
      'bad',
    );
    expect(
      await refused(pair.link.createTag(host, 'gone', label: 'x')),
      LinkErrors.notFound,
    );
    expect(pair.hostWorkspace.threadTags, isEmpty);
    final color = ThreadTag.palette.first;
    final id = await pair.link.createTag(
      host,
      'a',
      label: ' ok ',
      color: color,
    );
    await _settle(tester);
    expect(pair.hostWorkspace.threadTags.single.id, id);
    expect(pair.tagsOf('a'), {'ok'});
    await _close(tester, pair);
  });

  testWidgets('titles a conversation on its computer, a failure told', (
    tester,
  ) async {
    final asked = <Completer<String?>>[];
    final pair = await _pair(
      tester,
      titler: (message, {model, location, session}) =>
          (asked..add(Completer<String?>())).last.future,
    );
    final thread = pair.thread('a');
    thread.session.attach();
    thread.session.send(const ComposerMessage(text: 'Fix the login'));
    await _settle(tester);

    await _menu(tester, 'Chat a');
    await _choose(tester, 'Summarize into a new title');
    expect(asked, hasLength(1));
    final spinner = find.descendant(
      of: find.byType(Sidebar),
      matching: find.byType(IdeSpinning),
    );
    expect(spinner, findsOneWidget);
    await _menu(tester, 'Chat a');
    expect(find.text('Summarizing…'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    asked.single.complete('Login fix');
    await _settle(tester);
    expect(thread.title, 'Login fix');
    expect(_row('Login fix'), findsOneWidget);
    expect(spinner, findsNothing);

    await _menu(tester, 'Login fix');
    await _choose(tester, 'Summarize into a new title');
    asked.last.complete(null);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('No title could be had. Try again'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await _close(tester, pair);
  });

  testWidgets('pins, archives and deletes those picked, and copies an id', (
    tester,
  ) async {
    final pair = await _pair(tester);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await _menu(tester, 'Chat c');
    await _choose(tester, 'Copy session ID');
    expect(copied, 'c');

    await _modifierTap(tester, 'Chat a');
    await _modifierTap(tester, 'Chat b');
    await _menu(tester, 'Chat a');
    await _choose(tester, 'Pin 2 Agents');
    expect(pair.thread('a').pinned, isTrue);
    expect(pair.thread('b').pinned, isTrue);
    expect(pair.thread('c').pinned, isFalse);

    await _menu(tester, 'Chat a');
    await _choose(tester, 'Delete 2 Agents');
    expect(find.text('Delete 2 agents on Studio?'), findsOneWidget);
    await _choose(tester, 'Delete');
    expect(find.text('Delete 2 agents on Studio?'), findsNothing);
    expect(
      [for (final thread in pair.hostWorkspace.threads) ?thread.record?.id],
      ['c'],
    );
    await _close(tester, pair);
  });

  testWidgets('a linked project has its menu, done on its computer', (
    tester,
  ) async {
    final pair = await _pair(tester);
    final host = pair.hostWorkspace;
    final link = pair.link;
    link.selectHost(link.hosts.single.id);
    await _settle(tester);
    final project = host.sidebarProjects.single;
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await _menu(tester, 'project');
    expect(find.text('New Chat Here'), findsOneWidget);
    await _choose(tester, 'Copy path');
    expect(copied, '/tmp/project');

    await _menu(tester, 'project');
    await _choose(tester, 'Pin');
    expect(host.isPinnedProject(project), isTrue);
    await _menu(tester, 'project');
    await _choose(tester, 'Unpin');
    expect(host.isPinnedProject(project), isFalse);

    await _menu(tester, 'project');
    await _choose(tester, 'Rename');
    await tester.enterText(find.byType(EditableText).last, 'Site');
    // The dialog's button, under its message.
    await tester.tap(find.text('Rename').last);
    await _settle(tester);
    expect(host.projectAt(project.path).name, 'Site');
    expect(_row('Site'), findsOneWidget);

    // Its icon; no picture of this computer's.
    await _menu(tester, 'Site');
    await _choose(tester, 'Change Icon…');
    expect(find.byType(ProjectIconPicker), findsOneWidget);
    expect(find.text('Custom'), findsNothing);
    ProjectIconPicker.close();
    final id = link.hosts.single.id;
    await link.setProjectIcon(
      id,
      project.path,
      const CodiconIcon('rocket').toJson(),
    );
    expect(host.iconOf(project), const CodiconIcon('rocket'));
    await expectLater(
      link.setProjectIcon(id, project.path, const LibraryIcon('x').toJson()),
      throwsA(isA<LinkRemoteException>().having((e) => e.code, 'code', 'bad')),
    );
    await link.setProjectIcon(id, project.path, null);
    expect(host.iconOf(project), isNull);

    // Off the list, and back.
    await _menu(tester, 'Site');
    await tester.tap(find.text('Remove from List'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(host.isHidden(project), isTrue);
    expect(_row('Chat a'), findsNothing);
    await tester.tap(find.text('Undo'));
    await _settle(tester);
    expect(host.isHidden(project), isFalse);
    expect(_row('Chat a'), findsOneWidget);

    await _menu(tester, 'Site');
    await _choose(tester, 'Archive All');
    for (final id in ['a', 'b', 'c']) {
      expect(pair.thread(id).archived, isTrue);
    }
    expect(host.sidebarProjects, isEmpty);
    expect(_row('Site'), findsNothing);
    await _close(tester, pair);
  });

  testWidgets('a computer from before the project menu offers what it can, and '
      'a failure is told', (tester) async {
    _view(tester);
    final network = MemoryLinkNetwork();
    final host = _FakeHost(network, 'Studio', {'a': 'Chat a'});
    final link = await _fakeLink(tester, network, [host]);
    final workspace = Workspace(kernels: [_claude(const [])]);
    addTearDown(workspace.dispose);
    await tester.pumpWidget(_sidebar(workspace, link));
    final id = host.identity.id;
    link.selectHost(id);
    await _settle(tester);
    await tester.tap(find.text('p'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy path'), findsOneWidget);
    expect(find.text('Rename'), findsNothing);
    expect(find.text('Archive All'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await link.forget(id);
    host.projectMenu = true;
    link.restore([host.json]);
    link.selectHost(id);
    await _settle(tester);
    await tester.tap(find.text('p'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await _choose(tester, 'Archive All');
    expect(find.text('Unable to change “p” on Studio.'), findsOneWidget);
    await _choose(tester, 'OK');
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester);
  });

  testWidgets('says how many of those picked could not be changed', (
    tester,
  ) async {
    final pair = await _pair(tester);
    await _modifierTap(tester, 'Chat a');
    await _modifierTap(tester, 'Chat b');
    await _menu(tester, 'Chat a');
    // Gone there before this computer hears of it.
    pair.hostWorkspace.delete(pair.thread('b'));
    await tester.tap(find.text('Archive 2 Agents'));
    await _settle(tester);
    expect(pair.thread('a').archived, isTrue);
    expect(
      find.text('Unable to change 1 of 2 conversations on Studio.'),
      findsOneWidget,
    );
    await _choose(tester, 'OK');
    await _close(tester, pair);
  });

  testWidgets('asks for a copy of any conversation, and opens it', (
    tester,
  ) async {
    _view(tester);
    final network = MemoryLinkNetwork();
    final host = _FakeHost(network, 'Studio', {'a': 'Chat a', 'b': 'Chat b'});
    final link = await _fakeLink(tester, network, [host]);
    final workspace = Workspace(kernels: [_claude(const [])]);
    addTearDown(workspace.dispose);
    await tester.pumpWidget(_sidebar(workspace, link));
    link.selectHost(host.identity.id);
    await _settle(tester);

    await _menu(tester, 'Chat b');
    await _choose(tester, 'Fork');
    expect(
      [
        for (final (method, params) in host.requests)
          if (method == LinkMethods.fork) params,
      ],
      [
        {'session': 'b'},
      ],
    );
    expect(link.session?.id, 'copy');
    expect(_row('The copy'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester);
  });

  testWidgets('a computer that was left stays connected for a while, and its '
      'list shows at once', (tester) async {
    _view(tester);
    final network = MemoryLinkNetwork();
    final host = _FakeHost(network, 'Studio', {'a': 'Chat a'});
    final link = await _fakeLink(tester, network, [host]);
    final workspace = Workspace(kernels: [_claude(const [])]);
    addTearDown(workspace.dispose);
    await tester.pumpWidget(_sidebar(workspace, link));
    final id = host.identity.id;
    int dials() =>
        host.requests.where((asked) => asked.$1 == LinkMethods.hello).length;

    link.selectHost(id);
    await _settle(tester);
    expect(_row('Chat a'), findsOneWidget);
    expect(dials(), 1);

    // Left: not listed or followed, but connected.
    link.selectHost(null);
    await _settle(tester);
    expect(_row('Chat a'), findsNothing);
    expect(link.isConnected(id), isTrue);
    expect(link.stateOf(id), isNull);
    await tester.pump(DesktopLink.lingerFor - const Duration(minutes: 1));
    link.selectHost(id);
    await tester.pump();
    expect(_row('Chat a'), findsOneWidget);
    expect(link.stateOf(id), isNotNull);

    // Shown again, it is not let go.
    await tester.pump(DesktopLink.lingerFor);
    expect(link.isConnected(id), isTrue);
    expect(dials(), 1);

    // Let go in the end; its last list shows until it is connected again.
    link.selectHost(null);
    await tester.pump(DesktopLink.lingerFor);
    await _settle(tester);
    expect(link.isConnected(id), isFalse);
    expect(dials(), 1);
    host
      ..titles['b'] = 'Chat b'
      ..silent = true;
    link.selectHost(id);
    await _settle(tester);
    expect(link.isConnected(id), isFalse);
    expect(_row('Chat a'), findsOneWidget);
    host.silent = false;
    // The dial it did not answer gives up, and the next one is.
    await tester.pump(const Duration(seconds: 30));
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(link.isConnected(id), isTrue);
    expect(_row('Chat b'), findsOneWidget);

    await link.forget(id);
    expect(link.lastStateOf(id), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester);
  });

  testWidgets('a kept connection that died is made again on going back', (
    tester,
  ) async {
    _view(tester);
    final network = MemoryLinkNetwork();
    final host = _FakeHost(network, 'Studio', {'a': 'Chat a'});
    final link = await _fakeLink(tester, network, [host]);
    final workspace = Workspace(kernels: [_claude(const [])]);
    addTearDown(workspace.dispose);
    await tester.pumpWidget(_sidebar(workspace, link));
    final id = host.identity.id;
    int dials() =>
        host.requests.where((asked) => asked.$1 == LinkMethods.hello).length;
    link.selectHost(id);
    await _settle(tester);
    link.selectHost(null);
    await _settle(tester);

    host.silent = true;
    link.selectHost(id);
    await tester.pump();
    expect(_row('Chat a'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(link.isConnected(id), isFalse);
    expect(_row('Chat a'), findsOneWidget);
    host.silent = false;
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(link.isConnected(id), isTrue);
    expect(dials(), 2);

    await link.forget(id);
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester);
  });

  testWidgets('picks of one computer at a time, never with this one\'s', (
    tester,
  ) async {
    _view(tester);
    final network = MemoryLinkNetwork();
    final studio = _FakeHost(network, 'Studio', {'a': 'Chat a', 'b': 'Chat b'});
    final mini = _FakeHost(network, 'Mini', {'c': 'Chat c'});
    final link = await _fakeLink(tester, network, [studio, mini]);
    final workspace = Workspace(
      kernels: [
        _claude([_kept('local', 1)]),
      ],
    );
    await tester.runAsync(workspace.load);
    workspace.sidebarAllHosts = true;
    addTearDown(workspace.dispose);
    await tester.pumpWidget(_sidebar(workspace, link));
    link.watchAll = true;
    await _settle(tester);

    await _modifierTap(tester, 'Chat a');
    await _modifierTap(tester, 'Chat b');
    await _menu(tester, 'Chat a');
    expect(find.text('Archive 2 Agents'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // Another computer's: picked alone.
    await _modifierTap(tester, 'Chat c');
    await _menu(tester, 'Chat c');
    expect(find.textContaining(' Agents'), findsNothing);
    expect(find.text('Rename'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // This computer's: those of the other are let go.
    await _modifierTap(tester, 'Chat a');
    await _modifierTap(tester, 'Chat b');
    await _modifierTap(tester, 'Chat local');
    await _menu(tester, 'Chat a');
    expect(find.text('Rename'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _menu(tester, 'Chat local');
    expect(find.text('Archive 2 Agents'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester);
  });
}
