import 'dart:async';

import 'package:baocode/chat/chat_models.dart' show UserMessageItem;
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/link/phone_push.dart';
import 'package:baocode/notifications/attention_host.dart';
import 'package:baocode/notifications/attention_service.dart';
import 'package:baocode/notifications/attention_settings.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/foundation.dart' show Uint8List;
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

/// Told of as done once its work is: not while another conversation still
/// works for it, and not by each of those.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
      projects: [const Project('app', '/app')],
    );
    host = _Host();
    SessionToolsSetting.current = () => true;
    SessionTools.setStartLimiterForTesting(
      SessionStartLimiter(staggerDelay: Duration.zero),
    );
  });

  tearDown(() {
    SessionTools.unregister();
    SessionTools.setStartLimiterForTesting(null);
    SessionToolsSetting.current = () => false;
    workspace.dispose();
  });

  Future<void> settle() => pumpEventQueue(times: 50);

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
  Future<(AgentThread, _Kernel)> start(String title) async {
    final thread = workspace.startAgent(workspace.projects.single);
    thread.session.send(const ComposerMessage(text: 'go'));
    workspace.rename(thread, title);
    await settle();
    return (thread, kernels.last);
  }

  Future<void> tool(
    String name,
    Map<String, Object?> arguments,
    _Kernel from,
  ) async {
    await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {'name': name, 'arguments': arguments},
    }, ClaudeSdkCall(cwd: '/app', sessionId: from.sessionId));
    await settle();
  }

  /// Has [from] start a conversation named [title].
  Future<(AgentThread, _Kernel)> hand(_Kernel from, String title) async {
    await tool('session_new', {'text': 'do it', 'title': title}, from);
    return (
      workspace.threads.firstWhere((thread) => thread.title == title),
      kernels.last,
    );
  }

  /// Sends [text] in [thread] as the user writing it does.
  Future<void> write(AgentThread thread, String text) async {
    thread.session.send(
      ComposerMessage(text: text),
      from: UserPlace.computer,
      fromUser: true,
    );
    await settle();
  }

  Future<void> end(_Kernel kernel) async {
    kernel.end();
    await settle();
  }

  // Whichever of the two hears first that a turn is over.
  for (final reportsFirst in [true, false]) {
    group('work handed to other conversations '
        '(${reportsFirst ? 'reports' : 'notifications'} first)', () {
      void begin() {
        if (reportsFirst) SessionTools.register(workspace);
        watch();
        if (!reportsFirst) SessionTools.register(workspace);
      }

      test('told of once, as the agent that handed it is done', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (_, one) = await hand(lead, 'One');
        final (_, two) = await hand(lead, 'Two');
        await end(lead);
        expect(host.told, isEmpty);

        // Reports: the lead takes it up, the other still at work.
        await end(one);
        expect(lead.sent, hasLength(2));
        await end(lead);
        expect(host.told, isEmpty);

        await end(two);
        expect(lead.sent, hasLength(3));
        expect(host.told, isEmpty);
        await end(lead);
        expect(host.told, ['Lead']);
        expect(host.sounds, 1);
      });

      test('a report taken up only after a while is waited for', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (_, one) = await hand(lead, 'One');
        await end(lead);
        lead.slow = true;
        await end(one);
        expect(lead.sent, hasLength(2));
        expect(host.told, isEmpty);
        // Nor as something else changes meanwhile.
        await start('Elsewhere');
        expect(host.told, isEmpty);
        lead.slow = false;
        lead.begin();
        await settle();
        expect(host.told, isEmpty);
        await end(lead);
        expect(host.told, ['Lead']);
      });

      test('a report queued behind a turn under way is waited for', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (_, one) = await hand(lead, 'One');
        // It comes while the lead is still at work.
        lead.queues = true;
        await end(one);
        expect(lead.sent, hasLength(2));
        await end(lead);
        // Nor as something else changes meanwhile.
        await start('Elsewhere');
        expect(host.told, isEmpty);
        lead.begin();
        await settle();
        await end(lead);
        expect(host.told, ['Lead']);
      });

      test('one asking the user is told of; one they write to themselves, '
          'as it is done', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (thread, one) = await hand(lead, 'One');
        one.ask();
        await settle();
        expect(host.told, ['One']);
        one.answered();
        await end(one);
        expect(host.told, ['One']);

        await write(thread, 'one more thing');
        await end(one);
        expect(host.told, ['One', 'One']);

        // What the app sends there is not theirs.
        thread.session.send(const ComposerMessage(text: 'and this'));
        await settle();
        await end(one);
        expect(host.told, ['One', 'One']);
      });

      test('what the user writes to it while it works for another is told '
          'of as that turn is done', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (thread, one) = await hand(lead, 'One');
        await write(thread, 'meanwhile');
        await end(one);
        expect(host.told, ['One']);
      });

      test('a turn it takes up on its own after theirs is told of too, '
          'without a sound', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (thread, one) = await hand(lead, 'One');
        await end(one);
        await write(thread, 'one more thing');
        await end(one);
        expect(host.told, ['One']);
        expect(host.sounds, 1);
        one.wake();
        await settle();
        await end(one);
        expect(host.told, ['One', 'One']);
        expect(host.sounds, 1);
      });

      test('their message still theirs, sent again under another id', () async {
        begin();
        final (_, lead) = await start('Lead');
        final (thread, one) = await hand(lead, 'One');
        await end(one);
        one.slow = true;
        await write(thread, 'one more thing');
        one.replaced('again');
        await end(one);
        expect(host.told, ['One']);
      });

      test('handed work by session_send, a conversation of the user\'s own '
          'leaves it to the sender to tell', () async {
        begin();
        final (thread, other) = await start('Other');
        await end(other);
        final (_, lead) = await start('Lead');
        host.told.clear();

        await tool('session_send', {
          'session': thread.id,
          'text': 'and lint',
        }, lead);
        await end(lead);
        expect(host.told, isEmpty);
        await end(other);
        expect(host.told, isEmpty);
        expect(lead.sent, hasLength(2));
        await end(lead);
        expect(host.told, ['Lead']);

        // Their own turns there are told of as before.
        await write(thread, 'now this');
        await end(other);
        expect(host.told, ['Lead', 'Other']);
      });

      test('the sender archived: told of itself', () async {
        begin();
        final (thread, other) = await start('Other');
        await end(other);
        final (sender, lead) = await start('Lead');
        await tool('session_send', {
          'session': thread.id,
          'text': 'and lint',
        }, lead);
        await end(lead);
        workspace.setArchived(sender, true);
        await settle();
        host.told.clear();
        await end(other);
        expect(host.told, ['Other']);
      });

      test(
        'one it handed work deleted, it waits for that one no more',
        () async {
          begin();
          final (_, lead) = await start('Lead');
          final (child, _) = await hand(lead, 'One');
          await end(lead);
          expect(host.told, isEmpty);
          workspace.delete(child);
          await settle();
          expect(host.told, ['Lead']);
        },
      );

      test('the phones are told the same', () async {
        begin();
        final pushed = <String>[];
        final watcher = PushWatcher(
          workspace: workspace,
          bots: null,
          desktopId: () => 'desk',
          desktopName: () => 'Mac',
          away: () => const [
            PhonePush(
              token:
                  '0123456789abcdef0123456789abcdef0123456789abcdef0123456'
                  '789abcdef',
              needsInput: '{device} needs input',
              done: '{device} done',
            ),
          ],
          every: const Duration(milliseconds: 5),
          send: (_, message) async {
            pushed.add(message.title);
            return true;
          },
        )..start();
        addTearDown(watcher.dispose);
        Future<void> looked() async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await settle();
        }

        final (_, lead) = await start('Lead');
        await looked();
        final (thread, one) = await hand(lead, 'One');
        await looked();
        await end(lead);
        await looked();
        expect(pushed, isEmpty);
        await end(one);
        await looked();
        expect(pushed, isEmpty);
        await end(lead);
        await looked();
        expect(pushed, ['Lead']);

        await write(thread, 'one more thing');
        await looked();
        await end(one);
        await looked();
        expect(pushed, ['Lead', 'One']);
      });
    });
  }
}

/// A kernel that does what the test says, taking up what is sent while it
/// works as it comes.
class _Kernel implements AgentKernel, QueuesMessages {
  _Kernel(this.descriptor, this.sessionId);

  @override
  final KernelDescriptor descriptor;

  @override
  final String sessionId;

  final _events = StreamController<KernelEvent>.broadcast();
  int _seq = 0;
  String _turn = '';

  final List<KernelTurn> sent = [];

  /// Whether a message is not taken up at once.
  bool slow = false;

  /// Whether what is sent waits its turn, shown as queued.
  bool queues = false;

  /// Takes up the last message sent.
  void begin() {
    _events.add(TurnStarted(++_seq, _turn = sent.last.id));
    if (queues) _show(queued: false);
  }

  void _show({required bool queued}) => _events.add(
    ItemUpserted(
      ++_seq,
      sent.last.id,
      UserMessageItem(text: sent.last.text, queued: queued),
    ),
  );

  void end() => _events.add(TurnEnded(++_seq, _turn));

  /// Goes on by itself.
  void wake() => _events.add(
    TurnStarted(++_seq, _turn = 'own${_seq + 1}', unprompted: true),
  );

  /// The last message sent is taken up again under [id].
  void replaced(String id) {
    _events
      ..add(QueuedReplaced(++_seq, {sent.last.id: id}))
      ..add(TurnStarted(++_seq, _turn = id));
  }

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
    if (queues) {
      _show(queued: true);
    } else if (!slow) {
      begin();
    }
  }

  @override
  bool get holdsQueuedOnError => true;

  @override
  Future<bool> cancelQueued(String turnId) async => false;

  @override
  void sendQueuedNow(String turnId) {}

  @override
  void moveQueued(String turnId, int index) {}

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);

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
