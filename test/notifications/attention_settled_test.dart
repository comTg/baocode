import 'dart:async';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/notifications/attention_host.dart';
import 'package:baocode/notifications/attention_service.dart';
import 'package:baocode/notifications/attention_settings.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/foundation.dart' show Uint8List;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Told of as done once its work is: not while a subagent or another
/// conversation still works for it, and not by each of those.
void main() {
  late Workspace workspace;
  late _Host host;
  late List<_Kernel> kernels;

  setUp(() {
    kernels = [];
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'test',
      label: 'Test',
      icon: Icons.terminal,
      description: '',
      create: (_) {
        final kernel = _Kernel(descriptor, 's${kernels.length + 1}');
        kernels.add(kernel);
        return kernel;
      },
    );
    workspace = Workspace(
      kernels: [descriptor],
      projects: [Project('app', '/app')],
    );
    host = _Host();
    SessionToolsSetting.current = () => true;
  });

  tearDown(() {
    SessionTools.unregister();
    SessionToolsSetting.current = () => false;
    workspace.dispose();
  });

  void watch() {
    final service = AttentionService(
      workspace: workspace,
      host: host,
      settings: () => const AttentionSettings(),
      l10n: () => englishLocalizations,
      onOpen: (_) {},
      focused: () => false,
    )..start();
    addTearDown(service.dispose);
  }

  /// A conversation named [title], its first turn under way.
  (AgentThread, _Kernel) start(String title) {
    final thread = workspace.startAgent(workspace.projects.single);
    thread.session.send(const ComposerMessage(text: 'go'));
    workspace.rename(thread, title);
    return (thread, kernels.last);
  }

  /// Has [from] start a conversation named [title].
  Future<(AgentThread, _Kernel)> hand(_Kernel from, String title) async {
    await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {
        'name': 'session_new',
        'arguments': {'text': 'do it', 'title': title},
      },
    }, ClaudeSdkCall(cwd: '/app', sessionId: from.sessionId));
    return (
      workspace.threads.firstWhere((thread) => thread.title == title),
      kernels.last,
    );
  }

  group('a subagent in the background', () {
    testWidgets('its agent is done once it took up the report, with a sound', (
      tester,
    ) async {
      watch();
      final (_, kernel) = start('Lead');
      kernel.tasks([KernelTaskKind.agent]);
      await tester.pump();
      kernel.end();
      await tester.pump(const Duration(minutes: 5));
      expect(host.told, isEmpty);

      kernel.tasks([]);
      await tester.pump(const Duration(seconds: 1));
      expect(host.told, isEmpty);
      kernel.wake();
      await tester.pump(const Duration(minutes: 1));
      expect(host.told, isEmpty);
      kernel.end();
      await tester.pump();
      expect(host.told, ['Lead']);
      expect(host.sounds, 1);
      await tester.pump(const Duration(minutes: 1));
      expect(host.told, hasLength(1));
    });

    testWidgets('its agent not going on, it is done all the same', (
      tester,
    ) async {
      watch();
      final (_, kernel) = start('Lead');
      kernel.tasks([KernelTaskKind.agent]);
      await tester.pump();
      kernel.end();
      await tester.pump(const Duration(seconds: 10));
      kernel.tasks([]);
      await tester.pump(const Duration(seconds: 1));
      expect(host.told, isEmpty);
      await tester.pump(AttentionService.takesUp);
      expect(host.told, ['Lead']);
    });

    testWidgets('a command, which may run for good, is not waited for', (
      tester,
    ) async {
      watch();
      final (_, kernel) = start('Lead');
      kernel.tasks([KernelTaskKind.command, KernelTaskKind.agent]);
      await tester.pump();
      kernel.end();
      await tester.pump(const Duration(seconds: 10));
      expect(host.told, isEmpty);
      kernel.tasks([KernelTaskKind.command]);
      await tester.pump(AttentionService.takesUp);
      await tester.pump();
      expect(host.told, ['Lead']);
    });

    testWidgets('stopped by the user: not told of', (tester) async {
      watch();
      final (_, kernel) = start('Lead');
      kernel.tasks([KernelTaskKind.agent]);
      await tester.pump();
      kernel.end(interrupted: true);
      kernel.tasks([]);
      await tester.pump(const Duration(minutes: 1));
      expect(host.told, isEmpty);
    });
  });

  // Whichever of the two hears first that a turn is over.
  for (final reportsFirst in [true, false]) {
    group('work handed to other conversations '
        '(${reportsFirst ? 'reports' : 'notifications'} first)', () {
      void begin() {
        if (reportsFirst) SessionTools.register(workspace);
        watch();
        if (!reportsFirst) SessionTools.register(workspace);
      }

      testWidgets('told of once, as the agent that handed it is done', (
        tester,
      ) async {
        begin();
        final (_, lead) = start('Lead');
        await tester.pump();
        final (_, one) = await hand(lead, 'One');
        final (_, two) = await hand(lead, 'Two');
        await tester.pump();
        lead.end();
        await tester.pump(const Duration(minutes: 1));
        expect(host.told, isEmpty);

        // Reports: the lead takes it up, the other still at work.
        one.end();
        await tester.pump(const Duration(seconds: 10));
        expect(lead.sent, hasLength(2));
        lead.end();
        await tester.pump(const Duration(minutes: 1));
        expect(host.told, isEmpty);

        two.end();
        await tester.pump(const Duration(seconds: 10));
        expect(lead.sent, hasLength(3));
        expect(host.told, isEmpty);
        lead.end();
        await tester.pump();
        expect(host.told, ['Lead']);
        expect(host.sounds, 1);
      });

      testWidgets('a report taken up only after a while is waited for', (
        tester,
      ) async {
        begin();
        final (_, lead) = start('Lead');
        await tester.pump();
        final (_, one) = await hand(lead, 'One');
        lead
          ..end()
          ..slow = true;
        await tester.pump();
        one.end();
        await tester.pump(const Duration(minutes: 1));
        expect(lead.sent, hasLength(2));
        expect(host.told, isEmpty);
        lead.wake();
        await tester.pump();
        lead.end();
        await tester.pump();
        expect(host.told, ['Lead']);
      });

      testWidgets('one asking the user is told of; one they write to '
          'themselves, as it is done', (tester) async {
        begin();
        final (_, lead) = start('Lead');
        await tester.pump();
        final (thread, one) = await hand(lead, 'One');
        await tester.pump();
        one.ask();
        await tester.pump();
        expect(host.told, ['One']);
        one.answered();
        await tester.pump();
        one.end();
        await tester.pump(const Duration(seconds: 10));
        expect(host.told, ['One']);

        thread.session.send(const ComposerMessage(text: 'one more thing'));
        await tester.pump();
        one.end();
        await tester.pump();
        expect(host.told, ['One', 'One']);
      });

      testWidgets('the agent to tell archived: told of itself', (tester) async {
        begin();
        final (thread, lead) = start('Lead');
        await tester.pump();
        final (child, one) = await hand(lead, 'One');
        lead.end();
        await tester.pump();
        // Its own conversations go with it: this one taken back.
        workspace
          ..setArchived(thread, true)
          ..setArchived(child, false);
        await tester.pump();
        one.end();
        await tester.pump(const Duration(seconds: 10));
        expect(host.told, ['One']);
      });
    });
  }
}

/// A kernel that does what the test says.
class _Kernel implements AgentKernel, RunsBackgroundTasks {
  _Kernel(this.descriptor, this.sessionId);

  @override
  final KernelDescriptor descriptor;

  @override
  final String sessionId;

  final _events = StreamController<KernelEvent>.broadcast(sync: true);
  int _seq = 0;
  String _turn = '';

  final List<KernelTurn> sent = [];

  /// Whether a message is not taken up at once.
  bool slow = false;

  void end({bool interrupted = false}) =>
      _events.add(TurnEnded(++_seq, _turn, interrupted: interrupted));

  /// Goes on by itself.
  void wake() => _events.add(
    TurnStarted(++_seq, _turn = 'own${_seq + 1}', unprompted: true),
  );

  void tasks(List<KernelTaskKind> kinds) => _events.add(
    TasksReported(++_seq, [
      for (final kind in kinds)
        KernelTask(
          id: kind.name,
          description: kind.name,
          kind: kind,
          status: CommandStatus.running,
          startedAt: DateTime(2026),
          background: true,
        ),
    ]),
  );

  void ask() => _events.add(
    InteractionRequested(
      ++_seq,
      const QuestionRequest(id: 'q', title: 'Which one?', questions: []),
    ),
  );

  void answered() => _events.add(InteractionResolved(++_seq, 'q'));

  @override
  void send(KernelTurn turn) {
    sent.add(turn);
    if (!slow) _events.add(TurnStarted(++_seq, _turn = turn.id));
  }

  @override
  bool get interruptStopsBackgroundTasks => false;

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => KernelHealth.ready;

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void cancel() {}

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release() {}

  @override
  void stopTask(String taskId) {}

  @override
  void moveToBackground(String toolUseId) {}

  @override
  Future<void> get stopped => Future.value();

  @override
  void dispose() => unawaited(_events.close());
}

class _Host implements AttentionHost {
  /// Who was told of, by their titles.
  final List<String> told = [];
  int sounds = 0;

  @override
  Future<void> notify({
    required String id,
    required String title,
    required String body,
  }) async => told.add(title);

  @override
  Future<void> playSound({String? path, Uint8List? bytes}) async => sounds++;

  @override
  Future<void> requestAttention() async {}

  @override
  Future<void> setBadge(int count) async {}

  @override
  Future<bool> setTray(TrayState? state) async => true;

  @override
  Future<bool> ensureTray() async => true;

  @override
  Future<void> quit() async {}

  @override
  Future<String?> pickSound() async => null;

  @override
  set onOpen(void Function(String? id)? handler) {}
}
