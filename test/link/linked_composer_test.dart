import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bao_link/bao_link.dart';
import 'package:bao_markdown/bao_markdown.dart';
import 'package:bao_remote/local.dart' show runGit;
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart' show ComposerMessage;
import 'package:baocode/chat/composer/suggestion_menu.dart';
import 'package:baocode/chat/panels/mcp_servers_panel.dart';
import 'package:baocode/chat/panels/todo_panel.dart';
import 'package:baocode/ide/ide_switch.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart' hide TextPreview;
import 'package:baocode/link/link_host.dart';
import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/main.dart';
import 'package:baocode/orchestrator/orchestrator_board.dart'
    show orchestratorModeId;
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/settings/app_settings.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_link_platform.dart';

Finder _composer() => find.byType(MarkdownEditor);

void main() {
  setUpAll(() async {
    await runGit(const ['--version'], workingDirectory: Directory.current.path);
  });

  late LinkHost client;
  late LinkHost host;
  late Workspace clientWorkspace;
  late Workspace workspace;
  late AgentThread thread;
  late List<_Kernel> kernels;

  Future<void> openLinkedDesktop(WidgetTester tester) async {
    final network = MemoryLinkNetwork();
    kernels = [];
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'fixture',
      label: 'Fixture',
      description: '',
      icon: Icons.bolt,
      create: (context) {
        final kernel = _Kernel(
          descriptor,
          context.resume?.id ?? 'origin-${kernels.length}',
        );
        kernels.add(kernel);
        return kernel;
      },
    );
    workspace = Workspace(
      projects: const [Project('BaoCode', '/project')],
      kernels: [descriptor],
    );
    clientWorkspace = Workspace(projects: const [], kernels: [descriptor]);
    thread = workspace.startAgent(workspace.projects.first);
    thread.session.attach();
    thread.session.send(const ComposerMessage(text: 'First question'));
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
    await tester.pumpAndSettle();
    expect(client.desktops.session!.ready, isTrue);
  }

  Future<void> closeLinkedDesktop(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String text) async {
    tester.widget<MarkdownEditor>(_composer()).focusNode!.requestFocus();
    await tester.pump();
    tester.testTextInput.enterText(text);
    await tester.pump();
  }

  Future<void> submit(WidgetTester tester, String text) async {
    await type(tester, text);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
  }

  String draft(WidgetTester tester) =>
      tester.widget<MarkdownEditor>(_composer()).controller.text;

  List<AgentThread> copies() => [
    for (final other in workspace.threads)
      if (!identical(other, thread)) other,
  ];

  testWidgets('lists the app commands and asks beside with /btw', (
    tester,
  ) async {
    await openLinkedDesktop(tester);
    await type(tester, '/');
    await settle(tester);
    final menu = find.byType(SuggestionMenu);
    for (final name in ['btw', 'fork', 'mcp', 'review']) {
      expect(
        find.descendant(of: menu, matching: find.textContaining(name)),
        findsWidgets,
        reason: name,
      );
    }
    // The agent's own of the same name is not listed twice.
    expect(tester.widget<SuggestionMenu>(menu).matches.length, 4);

    await submit(tester, '/btw What about the tests?');
    final aside = copies().single;
    expect(workspace.parentOf(aside), same(thread));
    final asked = kernels.last.sent.single;
    expect(asked.text, 'What about the tests?');
    expect(asked.notes, contains(Workspace.asideNote));
    // Nothing was asked of the conversation itself, which stays open.
    expect(kernels.first.sent, hasLength(1));
    expect(client.desktops.session!.id, WorkspaceBridge.idOf(thread));
    expect(draft(tester), isEmpty);
    await closeLinkedDesktop(tester);
  });

  testWidgets('forks with /fork, opening the copy and sending there', (
    tester,
  ) async {
    await openLinkedDesktop(tester);
    await submit(tester, '/fork Try another way');
    final copy = copies().single;
    expect(kernels.first.forks, [null]);
    expect(kernels.last.sent.single.text, 'Try another way');
    final remote = client.desktops.session!;
    expect(remote.id, WorkspaceBridge.idOf(copy));
    expect(remote.ready, isTrue);
    expect(
      [
        for (var i = 0; i < remote.itemCount; i++)
          if (remote.itemAt(i) case final UserMessageItem item) item.text,
      ],
      ['Try another way'],
    );
    // The command does not stay in the composer it was written in.
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await settle(tester);
    expect(draft(tester), isEmpty);
    await closeLinkedDesktop(tester);
  });

  testWidgets(
    'forks from the sidebar, opening the copy, another shown or not',
    (tester) async {
      await openLinkedDesktop(tester);
      Future<void> forkRow() async {
        await tester.tap(
          find.descendant(
            of: find.byType(Sidebar),
            matching: find.text(thread.title),
          ),
          buttons: kSecondaryMouseButton,
        );
        await settle(tester);
        await tester.tap(find.text('Fork'));
        await settle(tester);
      }

      await forkRow();
      final first = copies().single;
      expect(kernels.first.forks, [null]);
      var remote = client.desktops.session!;
      expect(remote.id, WorkspaceBridge.idOf(first));
      expect(remote.ready, isTrue);
      expect(client.desktops.state!.sessions, hasLength(2));

      // The original again, from its row, while the copy is open.
      await forkRow();
      expect(kernels.first.forks, [null, null]);
      final second = copies().singleWhere((copy) => !identical(copy, first));
      remote = client.desktops.session!;
      expect(remote.id, WorkspaceBridge.idOf(second));
      expect(remote.ready, isTrue);
      // Nothing was written, nothing is sent.
      expect(kernels.last.sent, isEmpty);
      await closeLinkedDesktop(tester);
    },
  );

  testWidgets('forks from the end of a turn', (tester) async {
    await openLinkedDesktop(tester);
    thread.session.send(const ComposerMessage(text: 'Second question'));
    await settle(tester);
    final remote = client.desktops.session!;
    unawaited(client.desktops.fork(remote, index: 0));
    await settle(tester);
    expect(kernels.first.forks, [kernels.first.sent.last.id]);
    expect(client.desktops.session!.id, WorkspaceBridge.idOf(copies().single));
    // Nothing was written, nothing is sent.
    expect(kernels.last.sent, isEmpty);
    await closeLinkedDesktop(tester);
  });

  testWidgets('keeps the message where the copy cannot be made', (
    tester,
  ) async {
    await openLinkedDesktop(tester);
    kernels.first.forkFails = true;
    await submit(tester, '/fork Try another way');
    expect(
      find.text("Couldn't copy this conversation. The end of it says why."),
      findsOneWidget,
    );
    expect(draft(tester), '/fork Try another way');
    expect(copies(), isEmpty);
    await submit(tester, '/btw And this?');
    expect(draft(tester), '/btw And this?');

    // One that cannot be copied at all: said, and /btw asks it itself.
    kernels.first
      ..forkable = false
      ..changed();
    await settle(tester);
    await submit(tester, '/fork Try another way');
    expect(
      find.textContaining("This conversation can't be forked"),
      findsOneWidget,
    );
    expect(draft(tester), '/fork Try another way');
    await submit(tester, '/btw Right here then');
    expect(kernels.first.sent.last.text, 'Right here then');
    expect(draft(tester), isEmpty);
    expect(copies(), isEmpty);
    await closeLinkedDesktop(tester);
  });

  testWidgets('manages the host MCP servers from /mcp', (tester) async {
    await openLinkedDesktop(tester);
    // The first Enter takes the suggestion, as in the composer here.
    await submit(tester, '/mcp');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(find.byType(McpServersPanel), findsOneWidget);
    expect(kernels.first.sent, hasLength(1));
    expect(kernels.first.mcpLog, ['refresh']);
    expect(draft(tester), isEmpty);

    await tester.tap(find.byType(IdeSwitch).first);
    await settle(tester);
    expect(kernels.first.mcpLog.last, 'disable docs');
    expect(
      client.desktops.session!.mcpServers!.first.status,
      McpServerStatus.disabled,
    );
    await tester.tap(find.byType(IdeSwitch).first);
    await settle(tester);
    expect(kernels.first.mcpLog.last, 'enable docs');

    await tester.tap(find.text('Reconnect'));
    await settle(tester);
    expect(kernels.first.mcpLog.last, 'reconnect search');

    // Signing in opens a browser: only on the host.
    await tester.tap(find.text('Sign in'));
    await settle(tester);
    expect(find.text('Sign in to tracker on Studio.'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await settle(tester);
    expect(kernels.first.mcpLog, isNot(contains('authenticate tracker')));

    final remote = client.desktops.session!;
    for (final refused in [
      () => client.desktops.mcp(remote, 'enable', 'nope'),
      () => client.desktops.mcp(remote, 'authenticate', 'tracker'),
      () => client.desktops.fork(remote, index: 99),
    ]) {
      Object? error;
      unawaited(refused().catchError((Object e) => error = e));
      await settle(tester);
      expect(error, isA<LinkRemoteException>());
    }
    await closeLinkedDesktop(tester);
  });

  testWidgets('switches fast mode from the model menu', (tester) async {
    await openLinkedDesktop(tester);
    await tester.tap(find.text('Fixture Lite'));
    await settle(tester);
    // Its settings are beside the model, shown when it is pointed at.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.text('Fixture Lite').last));
    await settle(tester);
    expect(find.text('Fast'), findsOneWidget);
    await tester.tap(find.text('Fast'));
    await settle(tester);
    expect(kernels.first.fast.selected, 'fast');
    expect(find.text('Fixture Lite · Fast'), findsOneWidget);
    await closeLinkedDesktop(tester);
  });

  testWidgets('opens the pickers and goes round the modes by keyboard', (
    tester,
  ) async {
    await openLinkedDesktop(tester);
    Future<void> press(
      LogicalKeyboardKey key, [
      List<LogicalKeyboardKey> held = const [],
    ]) async {
      for (final modifier in held) {
        await tester.sendKeyDownEvent(modifier);
      }
      await tester.sendKeyEvent(key);
      for (final modifier in held.reversed) {
        await tester.sendKeyUpEvent(modifier);
      }
      await settle(tester);
    }

    await type(tester, '');
    const control = LogicalKeyboardKey.controlLeft;
    await press(LogicalKeyboardKey.period, [control]);
    expect(find.text('Plan'), findsOneWidget);
    await press(LogicalKeyboardKey.escape);
    await press(LogicalKeyboardKey.period, [
      control,
      LogicalKeyboardKey.altLeft,
    ]);
    expect(find.text('Fixture Pro'), findsOneWidget);
    await press(LogicalKeyboardKey.escape);

    final seen = <bool>[];
    final modes = <String?>[];
    for (var i = 0; i < 3; i++) {
      await type(tester, '');
      await press(LogicalKeyboardKey.tab, [LogicalKeyboardKey.shiftLeft]);
      modes.add(client.desktops.session!.choice('mode')!.selected);
      seen.add(thread.session.isOrchestratorMode);
    }
    expect(modes, ['plan', orchestratorModeId, 'agent']);
    expect(seen, [false, true, false]);
    await closeLinkedDesktop(tester);
  });

  testWidgets('docks the host todo list over the composer', (tester) async {
    await openLinkedDesktop(tester);
    kernels.first.reportTodos();
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.byType(TodoDock), findsOneWidget);
    expect(find.textContaining('Write the check'), findsWidgets);
    expect(
      tester.getBottomLeft(find.byType(TodoDock)).dy,
      lessThanOrEqualTo(tester.getTopLeft(_composer()).dy),
    );
    await closeLinkedDesktop(tester);
  });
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

class _Fast implements ModelSetting {
  _Fast(this.kernel);

  final _Kernel kernel;
  bool _on = false;

  @override
  bool get toggle => true;

  @override
  List<KernelOption> optionsFor(String model) => [
    if (model == 'lite') const KernelOption('fast', 'Fast', Icons.bolt, ''),
  ];

  @override
  String? get selected => _on ? 'fast' : 'standard';

  @override
  String? selectedFor(String model) => selected;

  @override
  void select(String model, String id) {
    _on = !_on;
    kernel.changed();
  }
}

class _Kernel
    implements
        AgentKernel,
        SelectsModel,
        SelectsMode,
        SelectsFast,
        ProvidesCommands,
        ForksConversation,
        ManagesMcpServers {
  _Kernel(this.descriptor, this.sessionId);

  @override
  final KernelDescriptor descriptor;

  final _events = StreamController<KernelEvent>.broadcast();
  int _seq = 0;
  final sent = <KernelTurn>[];

  void changed() => _events.add(KernelInfoChanged(++_seq));

  @override
  String? sessionId;

  bool forkable = true;
  bool forkFails = false;
  final forks = <String?>[];

  @override
  bool get canFork => forkable;

  @override
  Future<SessionRecord?> fork({String? before, required String title}) async {
    if (forkFails) return null;
    forks.add(before);
    return SessionRecord(
      id: 'copy-${forks.length}',
      title: title,
      updatedAt: DateTime.now(),
      cwd: '/project',
    );
  }

  final mcpLog = <String>[];
  final _servers = <String, McpServerStatus>{
    'docs': McpServerStatus.connected,
    'search': McpServerStatus.failed,
    'tracker': McpServerStatus.needsAuth,
  };

  @override
  List<McpServer>? get mcpServers => [
    for (final MapEntry(:key, :value) in _servers.entries)
      McpServer(name: key, status: value),
  ];

  @override
  void refreshMcpServers() => mcpLog.add('refresh');

  @override
  void setMcpServerEnabled(String name, bool enabled) {
    mcpLog.add('${enabled ? 'enable' : 'disable'} $name');
    _servers[name] = enabled
        ? McpServerStatus.connected
        : McpServerStatus.disabled;
    changed();
  }

  @override
  void reconnectMcpServer(String name) => mcpLog.add('reconnect $name');

  @override
  Future<Uri?> authenticateMcpServer(String name) async {
    mcpLog.add('authenticate $name');
    return null;
  }

  @override
  late final model = LocalChoice(const [
    KernelOption('lite', 'Fixture Lite', Icons.bolt, ''),
    KernelOption('pro', 'Fixture Pro', Icons.bolt, ''),
  ], onChanged: (_) => changed());

  @override
  late final fast = _Fast(this);

  @override
  late final mode = LocalChoice(const [
    KernelOption('agent', 'Agent', Icons.all_inclusive, ''),
    KernelOption('plan', 'Plan', Icons.checklist, ''),
  ], onChanged: (_) => changed());

  @override
  List<KernelCommand> get commands => const [
    KernelCommand('review', 'Review the changes', Icons.rate_review_outlined),
    KernelCommand('btw', 'The agent’s own', Icons.rate_review_outlined),
  ];

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);

  @override
  void send(KernelTurn turn) {
    sent.add(turn);
    _events
      ..add(TurnStarted(++_seq, turn.id))
      ..add(ItemUpserted(++_seq, turn.id, UserMessageItem(text: turn.text)))
      ..add(
        ItemUpserted(
          ++_seq,
          'reply:${turn.id}',
          const AssistantTextItem('Done.'),
        ),
      )
      ..add(TurnEnded(++_seq, turn.id));
  }

  /// A turn under way with a plan of its own.
  void reportTodos() {
    final turn = 'todo-${_seq + 1}';
    _events
      ..add(TurnStarted(++_seq, turn))
      ..add(
        ItemUpserted(
          ++_seq,
          turn,
          const ToolCallItem(
            kind: ToolKind.todo,
            target: '',
            tool: 'TodoWrite',
            status: ToolStatus.succeeded,
            input: {
              'todos': [
                {'content': 'Write the check', 'status': 'in_progress'},
                {'content': 'Run it', 'status': 'pending'},
              ],
            },
          ),
        ),
      );
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void cancel() {}

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release({bool force = false}) {}

  @override
  void dispose() => unawaited(_events.close());

  @override
  Future<void> get stopped => Future.value();
}
