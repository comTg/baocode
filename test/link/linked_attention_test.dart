import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart' show Icons, SizedBox;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart' show ComposerMessage;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/link/link_host.dart';
import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/main.dart';
import 'package:baocode/notifications/attention_host.dart';
import 'package:baocode/notifications/attention_service.dart';
import 'package:baocode/notifications/attention_settings.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/settings/app_settings.dart';
import 'package:baocode/workspace/workspace.dart';

import 'fake_link_platform.dart';

/// A conversation on a linked computer, told of on this one.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MemoryLinkNetwork network;
  late LinkHost client;
  late LinkHost host;
  late Workspace clientWorkspace;
  late Workspace workspace;
  late AgentThread thread;
  late _Kernel kernel;

  Future<void> setUpLinks({bool disposeClientWorkspace = true}) async {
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
    clientWorkspace = Workspace(
      projects: const [Project('Here', '/here')],
      kernels: [descriptor],
    );
    thread = workspace.startAgent(workspace.projects.first);
    thread.session.attach();
    thread.session.send(const ComposerMessage(text: 'Ship it'));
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
      if (disposeClientWorkspace) clientWorkspace.dispose();
      workspace.dispose();
    });
  }

  Future<void> pair() async {
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
  }

  test('tells of a question and a turn done on the linked computer', () async {
    await setUpLinks();
    await pair();
    final system = _Host();
    final opened = <(String, String)>[];
    final service = AttentionService(
      workspace: clientWorkspace,
      host: system,
      settings: () => const AttentionSettings(),
      l10n: () => englishLocalizations,
      onOpen: (_) => fail('not one of this computer'),
      link: client.desktops,
      onOpenLinked: (host, session) => opened.add((host, session)),
      focused: () => true,
    )..start();
    addTearDown(service.dispose);
    final id = WorkspaceBridge.idOf(thread);
    Future<void> until(bool Function() ready) async {
      for (var i = 0; i < 500 && !ready(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(ready(), isTrue);
    }

    SessionSummary summary() =>
        client.desktops.stateOf(host.id)!.sessions.single;
    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 400));

    await until(() => client.desktops.stateOf(host.id) != null);
    expect(summary().status, LinkSessionStatus.running);
    kernel.say('Looking at the tests.');
    await settle();
    // Nothing to say of it while it works.
    expect(summary().excerpt, isNull);
    expect(system.notifications, isEmpty);

    kernel.ask(
      const QuestionRequest(
        id: 'q',
        title: 'Question',
        questions: [Question(prompt: 'Which branch?', options: [])],
      ),
    );
    await until(() => system.notifications.length == 1);
    expect(system.notifications.single.title, 'Ship it · Studio');
    expect(
      system.notifications.single.body,
      'Needs your input · Which branch?',
    );
    expect(system.badge, 1);

    thread.session.answer(const QuestionAnswer([]));
    await until(() => summary().status == LinkSessionStatus.running);
    // A command left running keeps it listed as running: done all the same.
    kernel.tasks([
      KernelTask(
        id: 'server',
        description: 'npm run dev',
        kind: KernelTaskKind.command,
        status: CommandStatus.running,
        startedAt: DateTime(2026),
      ),
    ]);
    kernel.say('The **server** is up.');
    kernel.finish();
    await until(() => system.notifications.length == 2);
    expect(summary().status, LinkSessionStatus.running);
    expect(system.notifications.last.body, 'Finished · The server is up.');
    kernel.tasks(const []);
    await until(() => summary().status == LinkSessionStatus.idle);
    expect(system.notifications, hasLength(2));

    // The connection lost and found again: nothing told twice.
    await host.setDesktopEnabled(false);
    await until(() => client.desktops.stateOf(host.id) == null);
    await host.setDesktopEnabled(true);
    client.desktops.reconnect();
    await until(() => client.desktops.stateOf(host.id) != null);
    await settle();
    expect(system.notifications, hasLength(2));

    // Stopped by the user on its computer: nothing to tell.
    thread.session.send(const ComposerMessage(text: 'Once more'));
    await until(() => summary().status == LinkSessionStatus.running);
    thread.session.stop();
    await until(() => summary().status == LinkSessionStatus.idle);
    await settle();
    expect(summary().quiet, isTrue);
    expect(system.notifications, hasLength(2));

    system.openHandler!(system.notifications.first.id);
    expect(opened, [(host.id, id)]);
  });

  testWidgets(
    'a clicked notification shows the linked conversation, over the IDE too',
    (tester) async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('baocode/attention');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call);
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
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
      clientWorkspace.layout = WorkspaceLayout.ide;
      await tester.pumpAndSettle();

      kernel.ask(
        const ApprovalRequest(
          id: 'approval',
          title: 'Run the tests?',
          toolName: 'Shell',
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      final notified = calls.singleWhere((call) => call.method == 'notify');
      final arguments = notified.arguments as Map<Object?, Object?>;
      expect(arguments['body'], 'Needs your input · Run the tests?');
      expect(client.desktops.session, isNull);

      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('open', arguments['id'])),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(clientWorkspace.layout, WorkspaceLayout.chat);
      expect(client.desktops.session?.id, WorkspaceBridge.idOf(thread));
      expect(find.text('Run the tests?'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      client.desktops.selectHost(null);
      unawaited(host.setDesktopEnabled(false));
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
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

class _Host implements AttentionHost {
  final notifications = <({String id, String title, String body})>[];
  int? badge;
  void Function(String? id)? openHandler;

  @override
  Future<void> notify({
    required String id,
    required String title,
    required String body,
  }) async => notifications.add((id: id, title: title, body: body));

  @override
  Future<void> playSound({String? path, Uint8List? bytes}) async {}

  @override
  Future<void> requestAttention() async {}

  @override
  Future<void> setBadge(int count) async => badge = count;

  @override
  Future<bool> setTray(TrayState? state) async => true;

  @override
  Future<bool> ensureTray() async => true;

  @override
  Future<void> quit() async {}

  @override
  Future<String?> pickSound() async => null;

  @override
  set onOpen(void Function(String? id)? handler) => openHandler = handler;
}

/// Works until told what next.
class _Kernel implements AgentKernel, RunsBackgroundTasks {
  _Kernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  final _events = StreamController<KernelEvent>.broadcast();
  int _seq = 0;
  String _turn = '';

  void say(String text) => _events.add(
    ItemUpserted(++_seq, 'reply-$_turn', AssistantTextItem(text)),
  );

  void ask(InteractionRequest request) =>
      _events.add(InteractionRequested(++_seq, request));

  void tasks(List<KernelTask> tasks) =>
      _events.add(TasksReported(++_seq, tasks));

  void finish({bool interrupted = false}) =>
      _events.add(TurnEnded(++_seq, _turn, interrupted: interrupted));

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);

  @override
  String? get sessionId => null;

  @override
  void send(KernelTurn turn) {
    _turn = turn.id;
    _events.add(TurnStarted(++_seq, turn.id));
    _events.add(
      ItemUpserted(++_seq, turn.id, UserMessageItem(text: turn.text)),
    );
  }

  @override
  void answer(String requestId, InteractionAnswer answer) =>
      _events.add(InteractionResolved(++_seq, requestId));

  @override
  void cancel() => finish(interrupted: true);

  @override
  bool get interruptStopsBackgroundTasks => false;

  @override
  void stopTask(String taskId) {}

  @override
  void moveToBackground(String toolUseId) {}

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
