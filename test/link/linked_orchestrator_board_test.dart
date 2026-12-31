import 'dart:async';
import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:bao_markdown/bao_markdown.dart';
import 'package:baocode/chat/agent_view.dart' show SubagentHeader;
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart' show ComposerMessage;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/link/desktop_link.dart' show DesktopSession;
import 'package:baocode/link/link_host.dart';
import 'package:baocode/link/linked_orchestrator_board.dart';
import 'package:baocode/link/orchestrator_board_codec.dart';
import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/main.dart';
import 'package:baocode/orchestrator/orchestrator_runtime.dart';
import 'package:baocode/orchestrator/ui/orchestrator_running_bar.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/settings/app_settings.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_link_platform.dart';

Finder _composer() => find.byWidgetPredicate(
  (widget) =>
      widget is MarkdownEditor &&
      widget.placeholder == 'Continue this conversation…',
);

void main() {
  late MemoryLinkNetwork network;
  late _Platform clientPlatform;
  late _Platform hostPlatform;
  late LinkHost client;
  late LinkHost host;
  late Workspace clientWorkspace;
  late Workspace workspace;
  late AgentThread thread;
  late List<_Kernel> kernels;
  late _Members members;

  Future<void> setUpLinks({bool disposeClientWorkspace = true}) async {
    network = MemoryLinkNetwork();
    hostPlatform = _Platform(network, 'Studio');
    clientPlatform = _Platform(network, 'Laptop');
    kernels = [];
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'fixture',
      label: 'Fixture',
      description: '',
      icon: Icons.bolt,
      create: (_) {
        final kernel = _Kernel(descriptor);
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
    thread.session.send(const ComposerMessage(text: 'Coordinate the work'));
    host = LinkHost(workspace: workspace, platform: hostPlatform);
    client = LinkHost(workspace: clientWorkspace, platform: clientPlatform);
    await host.load();
    await client.load();
    addTearDown(() {
      client.dispose();
      host.dispose();
      if (disposeClientWorkspace) clientWorkspace.dispose();
      workspace.dispose();
    });
  }

  void useFakeMembers() {
    members = _Members();
    OrchestratorRuntime.defaultHostBuilder = ({sessionId, cwd}) => members;
    addTearDown(() => OrchestratorRuntime.defaultHostBuilder = null);
  }

  Future<void> spawn(String name) async {
    await thread.session.orchestrator.recordSpawn(
      name: name,
      sessionId: name,
      agent: 'fixture',
      model: 'lite',
      brief: 'Check the links',
    );
    members.streaming.add(name);
    thread.session.orchestrator.notifyLiveChanged();
  }

  Future<void> pair() async {
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
  }

  /// Paired without the app: the coordinator open on the linked computer.
  Future<DesktopSession> openCoordinator() async {
    await pair();
    await pumpEventQueue();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await pumpEventQueue();
    return client.desktops.session!;
  }

  test('a board comes whole, then by what is new of it', () async {
    await setUpLinks();
    useFakeMembers();
    thread.session.enterOrchestratorMode();
    await spawn('worker-1');
    final runtime = thread.session.orchestrator;
    // More than one message takes, each post longer than any is sent.
    for (var i = 0; i < 40; i++) {
      await runtime.postMessage(from: 'worker-1', text: '$i ' * 20000);
    }
    final all = runtime.snapshot.messages.length;

    final remote = await openCoordinator();
    final board = remote.orchestratorBoard;
    await _until(() => board.snapshot.messages.length == all, 'whole');
    expect(board.isEnabled, isTrue);
    expect(board.snapshot.members.single.name, 'worker-1');
    expect(board.snapshot.stoppableRunningCount, 1);
    expect(
      board.snapshot.messages.last.text.length,
      OrchestratorBoardCodec.maxText + 1,
    );
    expect(
      [for (final post in board.snapshot.messages) post.seq],
      [for (final post in runtime.snapshot.messages) post.seq],
    );

    final first = board.snapshot.messages.first;
    final revision = board.structureRevision;
    await runtime.postMessage(from: 'worker-1', text: 'Half done');
    await _until(() => board.snapshot.messages.length == all + 1, 'new');
    expect(board.snapshot.messages.last.text, 'Half done');
    // What was there is not sent nor read again.
    expect(board.snapshot.messages.first, same(first));
    expect(board.structureRevision, greaterThan(revision));

    // Asked for again over a connection made anew.
    await host.setDesktopEnabled(false);
    await pumpEventQueue();
    await runtime.postMessage(from: 'worker-1', text: 'While away');
    await host.setDesktopEnabled(true);
    client.desktops.reconnect();
    await _until(
      () => board.snapshot.messages.lastOrNull?.text == 'While away',
      'reconnected',
    );
    expect(client.desktops.session, same(remote));
    expect(board.snapshot.messages.length, all + 2);
  });

  test('a board is paused and resumed from the linked computer', () async {
    await setUpLinks();
    useFakeMembers();
    thread.session.enterOrchestratorMode();
    await spawn('worker-1');
    final remote = await openCoordinator();
    final board = remote.orchestratorBoard;
    await _until(() => board.snapshot.members.isNotEmpty);

    await board.pauseMember('worker-1');
    expect(members.pauses, ['worker-1']);
    await _until(() => board.snapshot.members.single.paused);
    await board.resumeMember('worker-1');
    await _until(() => !board.snapshot.members.single.paused);
    await board.pauseWorkers();
    await _until(() => board.snapshot.members.single.paused);
    await board.resumeWorkers();
    await _until(() => !board.snapshot.members.single.paused);
    expect(members.resumes, ['worker-1', 'worker-1']);

    await expectLater(
      board.pauseMember('nobody'),
      throwsA(isA<OrchestratorGateException>()),
    );
  });

  test('a member takes a message, an answer and a stop from the other '
      'computer, and no more', () async {
    await setUpLinks();
    useFakeMembers();
    thread.session.enterOrchestratorMode();
    await spawn('worker-1');
    final offer = (await host.beginDesktopPairing())!;
    final node = hostPlatform.phone(LinkIdentity.generate());
    addTearDown(node.close);
    final desktop = await LinkPeer.connect(await node.connect(offer.address));
    addTearDown(desktop.close);
    await desktop.call(LinkMethods.hello, {
      'client': desktopLinkClient,
      'name': 'Desktop',
      'token': encodeKey(offer.token),
    });
    host.approveDesktopPairing();
    await desktop.call(LinkMethods.confirm);
    final coordinator = WorkspaceBridge.idOf(thread);
    Matcher refused(String code) =>
        throwsA(isA<LinkRemoteException>().having((e) => e.code, 'code', code));
    final notFound = refused(LinkErrors.notFound);

    await desktop.call(LinkMethods.open, {'session': coordinator});
    expect(
      await desktop.call(LinkMethods.watchBoard, {'session': coordinator}),
      isA<Map<String, Object?>>(),
    );
    for (final (control, code) in <(Map<String, Object?>, String)>[
      ({'action': 'pause', 'member': 'nobody'}, LinkErrors.notFound),
      ({'action': 'pause', 'member': 'all'}, LinkErrors.notFound),
      ({'action': 'pause', 'member': 5}, 'bad'),
      ({'action': 'kill', 'member': 'worker-1'}, 'bad'),
    ]) {
      await expectLater(
        desktop.call(LinkMethods.boardControl, {
          'session': coordinator,
          ...control,
        }),
        refused(code),
        reason: '$control',
      );
    }
    expect(members.pauses, isEmpty);

    // Off the list, as here.
    await desktop.call(LinkMethods.open, {'session': 'worker-1'});
    final sessions = LinkState.fromJson(
      await desktop.call(LinkMethods.state) as Map<String, Object?>,
    ).sessions;
    expect(sessions.map((s) => s.id), [coordinator]);
    await desktop.call(LinkMethods.send, {
      'session': 'worker-1',
      'text': 'Skip the slow ones',
    });
    expect(kernels.last.sent.single.text, contains('Skip the slow ones'));
    kernels.last.ask(
      const ApprovalRequest(id: 'go', title: 'Go on?', toolName: 'Shell'),
    );
    await pumpEventQueue();
    await desktop.call(LinkMethods.answer, {
      'session': 'worker-1',
      'request': 'go',
      'answer': {'t': 'approval', 'decision': 'allowOnce'},
    });
    expect(kernels.last.answered, ['go']);
    await desktop.call(LinkMethods.stop, {'session': 'worker-1'});

    for (final (method, params) in <(String, Map<String, Object?>)>[
      (LinkMethods.delete, {}),
      (LinkMethods.archive, {}),
      (LinkMethods.pin, {'pinned': true}),
      (LinkMethods.rename, {'title': 'Mine'}),
      (LinkMethods.choose, {'kind': 'mode', 'option': 'plan'}),
      (LinkMethods.edit, {'index': 0, 'text': 'Else'}),
      (LinkMethods.keep, {}),
      (LinkMethods.undo, {}),
      (LinkMethods.startPlan, {}),
      (LinkMethods.watchBoard, {}),
      (LinkMethods.boardControl, {'action': 'pause'}),
    ]) {
      await expectLater(
        desktop.call(method, {'session': 'worker-1', ...params}),
        notFound,
        reason: method,
      );
    }
    final member = workspace.threads.singleWhere(
      (other) => other.id == 'worker-1',
    );
    expect(member.archived, isFalse);
    expect(member.pinned, isFalse);

    // Only a member of a conversation that is listed.
    await expectLater(
      desktop.call(LinkMethods.open, {'session': 'stranger'}),
      notFound,
    );
    // The phone's way to the boards is not another computer's.
    for (final method in [
      WorkspaceBridge.orchestratorSnapshotMethod,
      WorkspaceBridge.orchestratorStopMemberMethod,
      WorkspaceBridge.orchestratorRetryCoordinatorMethod,
    ]) {
      await expectLater(
        desktop.call(method, {'session': coordinator}),
        refused('unknown'),
        reason: method,
      );
    }
    workspace.setArchived(thread, true);
    await expectLater(
      desktop.call(LinkMethods.send, {'session': 'worker-1', 'text': 'On'}),
      notFound,
    );
    // Nor by any other id it goes by.
    for (final id in {coordinator, ?thread.id, ?thread.record?.id}) {
      await expectLater(
        desktop.call(LinkMethods.open, {'session': id}),
        notFound,
        reason: id,
      );
    }
  });

  testWidgets('shows the linked board, and opens a member and back', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1600, 1000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await setUpLinks(disposeClientWorkspace: false);
    await tester.pump();
    await pair();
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
    // In place of the app's own, put there as it starts.
    useFakeMembers();
    final remote = client.desktops.session!;
    // The members' loaders never settle.
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    thread.session.enterOrchestratorMode();
    await spawn('worker-1');
    await settle();
    expect(remote.orchestratorBoard.snapshot.members, hasLength(1));

    await tester.tap(find.byType(OrchestratorRunningBar));
    await settle();
    expect(
      find.byKey(const ValueKey('orchestrator-side-panel')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('orchestrator-tab-agents')));
    await settle();
    final row = find.byKey(const ValueKey('orchestrator-member-worker-1'));
    expect(row, findsOneWidget);

    await tester.tap(row);
    await settle();
    final opened = client.desktops.session!;
    expect(opened.id, 'worker-1');
    expect(opened.memberOf, remote.id);
    expect(opened.ready, isTrue);
    expect(find.byType(SubagentHeader), findsOneWidget);
    // Still its own as the list changes.
    thread.session.orchestrator.notifyLiveChanged();
    workspace.rename(thread, 'Coordinator');
    await settle();
    expect(client.desktops.session, same(opened));

    tester.widget<MarkdownEditor>(_composer()).focusNode!.requestFocus();
    await tester.pump();
    tester.testTextInput.enterText('Report now');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle();
    expect(kernels.last.sent.single.text, contains('Report now'));
    expect(find.text('Report now'), findsWidgets);

    await tester.tap(
      find.descendant(
        of: find.byType(SubagentHeader),
        matching: find.text('Coordinator'),
      ),
    );
    await settle();
    expect(client.desktops.session!.id, remote.id);
    expect(find.byType(SubagentHeader), findsNothing);
    expect(find.byType(OrchestratorRunningBar), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  test('the rest of a long board, told before its first part is taken, is '
      'kept', () async {
    Map<String, Object?> part(int revision, int start, {String epoch = 'b'}) =>
        {
          'epoch': epoch,
          'revision': revision,
          'start': start,
          'messages': [
            {'seq': start + 1, 'ts': 0, 'from': 'a', 'text': 'Post $start'},
          ],
          'snapshot': <String, Object?>{},
        };
    final peer = _AskedPeer();
    final board = LinkedOrchestratorBoard('coordinator');
    addTearDown(board.dispose);
    List<int> posts() => [for (final post in board.snapshot.messages) post.seq];

    board.sync(peer, wanted: true);
    // An earlier watch's, late, is in the answer already.
    board
      ..receive(peer, part(9, 4, epoch: 'a'))
      ..receive(peer, part(2, 1))
      ..receive(peer, part(3, 2));
    expect(posts(), isEmpty);
    peer.asked.removeLast().complete({'board': part(1, 0)});
    await pumpEventQueue();
    expect(posts(), [1, 2, 3]);
    expect(peer.asked, isEmpty);

    // One missed while asked for: all of it is asked for again.
    board.receive(peer, part(5, 4));
    board.receive(peer, part(3, 2, epoch: 'c'));
    peer.asked.removeLast().complete({'board': part(1, 0, epoch: 'c')});
    await pumpEventQueue();
    expect(peer.asked, hasLength(1));
  });

  test('a board is read back as it was written', () {
    final snapshot = OrchestratorSnapshot(
      title: 'Links',
      head: 3,
      closed: true,
      coordinatorPaused: true,
      members: [
        OrchestratorMemberView(
          name: 'worker-1',
          sessionId: 's1',
          agent: 'claude-code',
          agentLabel: 'Claude Code',
          model: 'opus',
          effort: 'high',
          worktreeBranch: 'links',
          worktreePath: '/trees/links',
          projectPath: '/project',
          filesOwned: ['lib/a.dart'],
          brief: 'Check the links',
          status: OrchestratorLiveStatus.working,
          paused: true,
          taskDone: true,
          merged: true,
          adopted: true,
          waitingOnUser: true,
          postsCount: 1,
          lastPostSeq: 2,
          lastPostAt: DateTime.utc(2026, 1, 2),
          lastReadSeq: 1,
          unreadCount: 1,
          stepsCount: 4,
          currentActivity: 'Reading',
          failure: 'Quota',
          failureIsQuota: true,
          fallbackCount: 1,
          failedOverFrom: 'sonnet',
        ),
      ],
      messages: [
        OrchestratorBoardMessage(
          seq: 2,
          ts: DateTime.utc(2026, 1, 2),
          from: 'worker-1',
          text: '@指挥官 done',
          mentions: [orchestratorCoordinatorName],
          isAll: true,
          isDone: true,
          broadcastTargets: const [],
        ),
        OrchestratorBoardMessage(
          seq: 3,
          ts: DateTime.utc(2026, 1, 3),
          from: orchestratorCoordinatorName,
          text: 'Brief',
          isBrief: true,
          isClose: true,
        ),
      ],
      edges: const [
        OrchestratorEdge(from: 'worker-1', to: '指挥官', directCount: 1),
      ],
      stallAlert: OrchestratorStallAlert(
        seq: 3,
        reason: 'Idle',
        targetName: 'worker-1',
        createdAt: DateTime.utc(2026, 1, 4),
      ),
      coordinatorBlock: OrchestratorCoordinatorBlock(
        kind: OrchestratorCoordinatorBlockKind.quota,
        reason: 'Limit',
        resetsAt: DateTime.utc(2026, 1, 5),
        modelId: 'opus',
        detectedAt: DateTime.utc(2026, 1, 4),
      ),
    );
    Object? wire(Object? json) => jsonDecode(jsonEncode(json));
    final read = OrchestratorBoardCodec.decodeSnapshot(
      wire(OrchestratorBoardCodec.snapshot(snapshot)),
      messages: OrchestratorBoardCodec.decodeMessages(
        wire([
          for (final post in snapshot.messages)
            OrchestratorBoardCodec.message(post),
        ]),
      ),
    );
    expect(read, snapshot);

    // A later version's, or a broken one: what can be read of it.
    final partly = OrchestratorBoardCodec.decodeSnapshot({
      'members': [
        {'name': 'a', 'status': 'dreaming', 'steps': 'many'},
        {'agent': 'codex'},
        5,
      ],
      'block': {'kind': 'weather'},
      'edges': [
        {'from': 'a'},
      ],
      'stall': 'yes',
    });
    expect(partly.members.single.status, OrchestratorLiveStatus.stopped);
    expect(partly.coordinatorBlock, isNull);
    expect(partly.edges, isEmpty);
    expect(partly.stallAlert, isNull);
    expect(OrchestratorBoardCodec.decodeSnapshot(null).members, isEmpty);
    expect(OrchestratorBoardCodec.decodeMessages([{}, 'x']), isEmpty);
  });
}

Future<void> _until(bool Function() done, [String? reason]) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue, reason: reason);
}

class _AskedPeer implements LinkPeer {
  final asked = <Completer<Object?>>[];

  @override
  Future<Object?> call(String method, [Object? params, Duration? timeout]) {
    final reply = Completer<Object?>();
    if (method == LinkMethods.watchBoard) asked.add(reply);
    return reply.future;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Members extends NoopOrchestratorHostDelegate {
  final streaming = <String>{};
  final pauses = <String>[];
  final resumes = <String>[];

  @override
  OrchestratorLiveProbe probeMember(String name, String? sessionId) =>
      OrchestratorLiveProbe(
        isOpen: true,
        isStreaming: streaming.contains(name),
      );

  @override
  Future<void> pauseMember(OrchestratorMemberView member) async {
    pauses.add(member.name);
    streaming.remove(member.name);
  }

  @override
  Future<void> resumeMember({
    required OrchestratorMemberView member,
    String? text,
  }) async {
    resumes.add(member.name);
    streaming.add(member.name);
  }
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

/// Answers each message at once.
class _Kernel implements AgentKernel {
  _Kernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  final sent = <KernelTurn>[];
  final _events = StreamController<KernelEvent>.broadcast();
  int _seq = 0;

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);

  @override
  String? sessionId;

  @override
  void send(KernelTurn turn) {
    sent.add(turn);
    _events.add(TurnStarted(++_seq, turn.id));
    _events.add(
      ItemUpserted(++_seq, turn.id, UserMessageItem(text: turn.text)),
    );
    _events.add(TurnEnded(++_seq, turn.id));
  }

  final answered = <String>[];

  void ask(InteractionRequest request) =>
      _events.add(InteractionRequested(++_seq, request));

  @override
  void answer(String requestId, InteractionAnswer answer) {
    answered.add(requestId);
    _events.add(InteractionResolved(++_seq, requestId));
  }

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
