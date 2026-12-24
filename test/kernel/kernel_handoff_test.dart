import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/codex/codex_agent_setting.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/queued_messages.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final root in ['claude-code', 'codex']) {
    test(
      '$root conversation keeps both native sessions, history and draft',
      () async {
        final other = root == 'codex' ? 'claude-code' : 'codex';
        final first = _Catalog(root)..addTerminalTurn();
        final second = _Catalog(other);
        final state = MemoryPreferenceStore(), drafts = MemoryPreferenceStore();
        Workspace open() => Workspace(
          kernels: [second.descriptor, first.descriptor],
          preferences: state,
          drafts: drafts,
        );
        var workspace = open();
        addTearDown(() => workspace.dispose());
        await workspace.load();
        var thread = workspace.threads.singleWhere((t) => t.id == first.id);
        workspace.select(thread);
        var chat = thread.session..attach();
        await pumpEventQueue();
        final image = ImageAttachment(
          bytes: Uint8List.fromList([1, 2, 3]),
          mediaType: 'image/png',
        );
        const selection = TextSelection(baseOffset: 1, extentOffset: 4);
        chat.draft.save('my draft', selection, [image]);
        chat.setKernel(second.descriptor);
        expect(chat.draft.content, 'my draft');
        expect(chat.draft.selection, selection);
        expect(chat.draft.images.single.bytes, image.bytes);
        expect(thread.id, first.id);
        expect(second.turns, isEmpty);
        expect(_lines(chat), ['terminal', 'terminal answer']);

        // Changing one's mind in the picker alone creates no history.
        chat.setKernel(first.descriptor);
        chat.setKernel(second.descriptor);
        chat.send(const ComposerMessage(text: 'second question'));
        chat.setKernel(first.descriptor);
        expect(
          chat.kernel,
          second.descriptor,
          reason: 'A running turn keeps its kernel',
        );
        expect(second.turns.last.notes.single, contains('terminal answer'));
        second.finish();
        chat.send(const ComposerMessage(text: 'second follow-up'));
        expect(second.turns.last.notes, isEmpty);
        second.finish();
        chat.setKernel(first.descriptor);
        expect(chat.sessionId, first.id);
        chat.send(const ComposerMessage(text: 'first again'));
        final context = first.turns.last.notes.single;
        expect(context, contains('reply to second follow-up'));
        expect(context, isNot(contains('terminal answer')));
        first.finish();
        chat.setKernel(second.descriptor);
        chat.send(const ComposerMessage(text: 'second again'));
        expect(
          second.turns.last.notes.single,
          contains('reply to first again'),
        );
        expect(
          second.turns.last.notes.single,
          isNot(contains('terminal answer')),
        );
        second.finish();
        final expected = [
          'terminal',
          'terminal answer',
          '$root>$other',
          'second question',
          'reply to second question',
          'second follow-up',
          'reply to second follow-up',
          '$other>$root',
          'first again',
          'reply to first again',
          '$root>$other',
          'second again',
          'reply to second again',
        ];
        expect(_lines(chat), expected);
        expect(chat.sessionId, second.id);
        expect(thread.id, first.id);
        await workspace.refresh();
        expect(workspace.threads.where((t) => t.id != null), [thread]);

        workspace.dispose();
        // Make all restoration go through the same JSON shapes as on disk.
        state.preferences =
            jsonDecode(jsonEncode(state.preferences)) as Map<String, Object?>;
        workspace = open();
        await workspace.load();
        thread = workspace.threads.singleWhere((t) => t.id != null);
        expect(thread.id, first.id);
        expect(thread.kernel, second.descriptor);
        workspace.select(thread);
        chat = thread.session..attach();
        await pumpEventQueue();
        expect(chat.draft.content, 'my draft');
        expect(chat.draft.selection, selection);
        expect(chat.draft.images.single.bytes, image.bytes);
        expect(_lines(chat), expected);
        expect(first.opened.last.resume?.id, first.id);
        expect(second.opened.last.resume?.id, second.id);
        chat.setKernel(first.descriptor);
        chat.send(const ComposerMessage(text: 'after reopening'));
        expect(
          first.turns.last.notes.single,
          contains('reply to second again'),
        );
        expect(
          first.turns.last.notes.single,
          isNot(contains('reply to second follow-up')),
        );
        first.finish(interrupted: true);
        chat.send(const ComposerMessage(text: 'retry'));
        expect(
          first.turns.last.notes.single,
          contains('reply to second again'),
        );
        first.finish();

        // Deleting the one sidebar row deletes each of the two native records.
        // Each is told the folder it ran in, as a remote host's are found by.
        workspace.delete(thread);
        await workspace.finishPendingDeletes();
        expect(first.deleted, [first.id]);
        expect(second.deleted, [second.id]);
        expect(
          [...first.deletedIn, ...second.deletedIn],
          ['/project', '/project'],
        );
        await workspace.refresh();
        expect(workspace.threads.where((t) => t.id != null), isEmpty);
      },
    );
  }

  test(
    'a new chat chosen on Codex keeps its stable sidebar and image-only draft',
    () async {
      final claude = _Catalog('claude-code');
      final codex = _Catalog('codex');
      final state = MemoryPreferenceStore(), drafts = MemoryPreferenceStore();
      Workspace open() => Workspace(
        kernels: [claude.descriptor, codex.descriptor],
        preferences: state,
        drafts: drafts,
      );
      var workspace = open();
      addTearDown(() => workspace.dispose());
      await workspace.load();
      final thread = await workspace.openFolder('/project');
      final session = thread.session;
      session.setKernel(codex.descriptor);
      session.send(const ComposerMessage(text: 'started here'));
      codex.finish();
      session.setKernel(claude.descriptor);
      final image = ImageAttachment(
        bytes: Uint8List.fromList([42]),
        mediaType: 'image/png',
      );
      session.draft.save('', const TextSelection.collapsed(offset: 0), [image]);
      expect(session.sessionId, isNull);
      expect(thread.id, codex.id);
      await workspace.refresh();
      workspace.reload(thread);
      expect(thread.kernel, claude.descriptor);
      expect(thread.session.draft.images.single.bytes, image.bytes);
      await pumpEventQueue();
      expect(_lines(thread.session), ['started here', 'reply to started here']);
      workspace.dispose();
      workspace = open();
      await workspace.load();
      final restored = workspace.threads.singleWhere((t) => t.id == codex.id);
      expect(restored.kernel, claude.descriptor);
      final chat = restored.session;
      await pumpEventQueue();
      expect(chat.draft.images.single.bytes, image.bytes);
      chat.send(const ComposerMessage(text: 'on Claude'));
      claude.finish();
      await workspace.refresh();
      expect(workspace.threads.where((t) => t.id != null), [restored]);
      expect(_lines(chat), [
        'started here',
        'reply to started here',
        'codex>claude-code',
        'on Claude',
        'reply to on Claude',
      ]);
    },
  );

  test(
    'Codex opt-in skips discovery without losing kept chats or handoffs',
    () async {
      final dir = await Directory.systemTemp.createTemp('baocode-codex-agent');
      addTearDown(() => dir.delete(recursive: true));
      final settings = UserSettings('${dir.path}/settings.json');
      addTearDown(settings.dispose);
      await settings.load();

      const saved = 'saved-codex-chat';
      final claude = _Catalog('claude-code')..addTerminalTurn();
      final codex = _Catalog('codex')..others.add(saved);
      final state = MemoryPreferenceStore({
        'kernel': 'codex',
        'sidebar': {
          'pinned': [saved],
        },
      });
      Future<Workspace> launch() async {
        final workspace = Workspace(
          userSettings: settings,
          kernels: [claude.descriptor, codex.descriptor],
          preferences: state,
        );
        addTearDown(workspace.dispose);
        await workspace.load();
        return workspace;
      }

      final workspace = await launch();
      expect(workspace.codexAgentEnabled, isFalse);
      expect(workspace.threadOfSession(saved), isNull);
      expect(workspace.create().kernel, claude.descriptor);
      final thread = workspace.threadOfSession(claude.id)!;
      final chat = thread.session;
      await pumpEventQueue();
      expect(chat.kernelChoice, isNull);
      chat.setKernel(codex.descriptor);
      expect(chat.kernel, claude.descriptor);
      expect(codex.opened, isEmpty);

      await settings.update(CodexAgentSetting.key, true);
      await pumpEventQueue();
      expect(workspace.threadOfSession(saved)?.pinned, isTrue);
      expect(workspace.preferredKernel, codex.descriptor);
      expect(chat.kernelChoice, isNotNull);
      chat.setKernel(codex.descriptor);
      expect(chat.send(const ComposerMessage(text: 'on Codex')), isNotNull);
      codex.finish();
      final history = _lines(chat);
      expect(history, contains('reply to on Codex'));

      await settings.update(CodexAgentSetting.key, null);
      expect(chat.send(const ComposerMessage(text: 'not sent')), isNull);
      expect(chat.kernelChoice, isNull);
      expect(_lines(chat), history);
      expect(workspace.create().kernel, claude.descriptor);
      await pumpEventQueue();

      final reopened = await launch();
      final restored = reopened.threadOfSession(claude.id)!.session;
      await pumpEventQueue();
      expect(restored.kernel, codex.descriptor);
      expect(restored.canSend, isFalse);
      expect(_lines(restored), history);
    },
  );

  group('a Claude Code chat handed to Codex', () {
    late _Catalog claude, codex;
    late MemoryPreferenceStore state;
    late Workspace workspace;

    Future<void> launch() async {
      workspace = Workspace(
        kernels: [claude.descriptor, codex.descriptor],
        preferences: state,
        drafts: MemoryPreferenceStore(),
      );
      await workspace.load();
    }

    Future<void> relaunch() async {
      await pumpEventQueue();
      workspace.dispose();
      // Through the same JSON shapes as on disk.
      state.preferences =
          jsonDecode(jsonEncode(state.preferences)) as Map<String, Object?>;
      await launch();
    }

    Future<ChatSession> openChat() async {
      final thread = workspace.threads.singleWhere((t) => t.id == claude.id);
      workspace.select(thread);
      final chat = thread.session..attach();
      await pumpEventQueue();
      return chat;
    }

    setUp(() async {
      claude = _Catalog('claude-code')..addTerminalTurn();
      codex = _Catalog('codex');
      state = MemoryPreferenceStore();
      await launch();
    });
    tearDown(() => workspace.dispose());

    test('tells each agent of the other\'s work once, with what its model '
        'reads; either session finds the chat', () async {
      final chat = await openChat();
      final thread = workspace.selected;
      chat.setKernel(codex.descriptor);
      // Handed over midway: a new chat still starts on Claude Code.
      expect(workspace.preferredKernel, claude.descriptor);
      // Codex takes no commands: its model reads this, and is told with it.
      chat.send(const ComposerMessage(text: '/review the crash'));
      expect(codex.turns.last.notes.single, contains('terminal answer'));
      // Queued behind the message telling it: not told again.
      final queued = chat.send(const ComposerMessage(text: 'queued question'));
      expect(codex.turns.last.text, 'queued question');
      expect(codex.turns.last.notes, isEmpty);
      expect(await chat.cancelQueued(queued!), isTrue);
      codex.finish();
      chat.send(const ComposerMessage(text: 'follow-up'));
      expect(codex.turns.last.notes, isEmpty);
      codex.finish();

      // The session tools and the usage find it by either agent's session.
      expect(thread.id, claude.id);
      expect(thread.nativeId, codex.id);
      expect(workspace.threadOfSession(codex.id), thread);
      expect(workspace.threadOfSession(claude.id), thread);
      expect(workspace.holdsSession(thread, codex.id), isTrue);
      expect(workspace.holdsSession(thread, 'elsewhere'), isFalse);

      // Claude Code takes `/compact` up itself: told with the next message.
      chat.setKernel(claude.descriptor);
      expect(chat.send(const ComposerMessage(text: '/compact')), isNotNull);
      expect(claude.turns.last.notes, isEmpty);
      claude.finish();
      chat.send(const ComposerMessage(text: 'back on claude'));
      expect(claude.turns.last.notes.single, contains('reply to follow-up'));
      claude.finish();
    });

    test(
      'finds where a turn began though its first message left no record',
      () async {
        final chat = await openChat();
        chat.setKernel(codex.descriptor);
        chat.send(const ComposerMessage(text: 'on codex'));
        codex.finish();
        chat.setKernel(claude.descriptor);
        chat.send(const ComposerMessage(text: 'back on claude'));
        claude.finish();
        chat.setKernel(codex.descriptor);
        // Failed before Codex kept it (not signed in, say), then sent again.
        codex.unkept.add('lost');
        chat.send(const ComposerMessage(text: 'lost'));
        codex.finish(interrupted: true);
        chat.send(const ComposerMessage(text: 'kept'));
        codex.finish();

        await relaunch();
        expect(_lines(await openChat()), [
          'terminal',
          'terminal answer',
          'claude-code>codex',
          'on codex',
          'reply to on codex',
          'codex>claude-code',
          'back on claude',
          'reply to back on claude',
          'claude-code>codex',
          'kept',
          'reply to kept',
        ]);
      },
    );

    test('waits on Codex\'s history only for what Claude Code was not told; '
        'the newest items move by all read before them', () async {
      var chat = await openChat();
      chat.setKernel(codex.descriptor);
      chat.send(const ComposerMessage(text: 'on codex'));
      codex.finish();
      chat.setKernel(claude.descriptor);
      chat.send(const ComposerMessage(text: 'back on claude'));
      expect(claude.turns.last.notes.single, contains('reply to on codex'));
      claude.finish();

      codex.loading = true;
      await relaunch();
      chat = await openChat();
      expect(chat.kernel, claude.descriptor);
      expect(chat.canSend, isTrue, reason: 'Codex has nothing new for it');
      expect(_lines(chat), [
        'terminal',
        'terminal answer',
        'claude-code>codex',
        'on codex',
        'reply to on codex',
        'codex>claude-code',
        'back on claude',
        'reply to back on claude',
      ]);
      expect(chat.prependedCount, chat.itemCount);

      // Handed to Codex and back without a word: Claude Code is yet to be
      // told of what Codex did.
      codex.loading = false;
      chat.setKernel(codex.descriptor);
      chat.send(const ComposerMessage(text: 'more on codex'));
      codex.finish();
      chat.setKernel(claude.descriptor);
      codex.loading = true;
      await relaunch();
      chat = await openChat();
      expect(chat.canSend, isFalse);
      codex.loading = false;
      codex.current.emitInfoChanged();
      expect(chat.canSend, isTrue);
    });

    test('lets a failed Codex go, and reads older history only where it '
        'was found', () async {
      final chat = await openChat();
      chat.setKernel(codex.descriptor);
      chat.send(const ComposerMessage(text: 'on codex'));
      codex.finish();
      chat.setKernel(claude.descriptor);

      // Not as handed back above: as it reopens, its history read and
      // its CLI failed (not signed in, say).
      codex.failed = true;
      codex.released = 0;
      await relaunch();
      await openChat();
      expect(codex.released, greaterThan(0));

      codex.failed = false;
      claude.earlier = codex.earlier = true;
      claude.searched.add((promptUuid: 'older', occurrences: 2));
      await relaunch();
      final reopened = await openChat();
      expect(await reopened.searchEarlier(RegExp('x')), [
        (promptUuid: 'older', occurrences: 2),
      ]);
      await reopened.loadUntil('older');
      expect(claude.loadedUntil, ['older']);
      expect(codex.loadedUntil, isEmpty);
    });

    test(
      'is forgotten once the CLIs listing sessions keep none of it',
      () async {
        claude.others.add('other-claude');
        final chat = await openChat();
        chat.setKernel(codex.descriptor);
        chat.send(const ComposerMessage(text: 'on codex'));
        codex.finish();

        claude.history.clear();
        codex.history.clear();
        // Codex lists nothing, as when its CLI is not found: its side may
        // still be kept.
        await relaunch();
        expect(workspace.threads.where((t) => t.id == claude.id), hasLength(1));

        codex.others.add('other-codex');
        await relaunch();
        expect(workspace.threads.where((t) => t.id == claude.id), isEmpty);
        await pumpEventQueue();
        expect(state.preferences['handoffs'], isNull);
      },
    );
  });
}

List<String> _lines(ChatSession chat) => [
  for (var i = 0; i < chat.itemCount; i++)
    switch (chat.itemAt(i)) {
      UserMessageItem(:final text) || AssistantTextItem(:final text) => text,
      KernelSwitchItem(:final fromKernel, :final toKernel) =>
        '$fromKernel>$toKernel',
      final item => item.runtimeType.toString(),
    },
];

/// A persistent native catalog. Like Codex, the on-disk prompt can have an id
/// assigned by the CLI instead of the id BaoCode supplied for the live turn.
class _Catalog implements SessionCatalog, DeletesSessionIn {
  _Catalog(this.name);
  final String name;
  String get id => '$name-session';
  late final descriptor = KernelDescriptor(
    id: name,
    label: name,
    description: '',
    icon: Icons.chat,
    catalog: this,
    create: (context) {
      opened.add(context);
      // As Claude Code does, and Codex not: takes commands (`/compact`).
      return current = name == 'claude-code'
          ? _CommandKernel(this, context)
          : _Kernel(this, context);
    },
  );
  late _Kernel current;
  final opened = <KernelContext>[];
  final turns = <KernelTurn>[];
  final deleted = <String>[];

  /// The folders [deleted]'s sessions were said to have run in.
  final deletedIn = <String>[];
  final history = <(String, ChatItem)>[];

  /// Its other sessions, listed beside the chat's.
  final others = <String>[];

  /// The messages its CLI keeps no record of, nor of their replies: a turn
  /// that failed before it reached disk, a bare `/goal`.
  final unkept = <String>{};

  /// How its kernels' history reads go.
  bool loading = false, failed = false, earlier = false;
  final searched = <({String promptUuid, int occurrences})>[];
  final loadedUntil = <String>[];
  int released = 0;

  void addTerminalTurn() => history.addAll(const [
    ('terminal', UserMessageItem(text: 'terminal')),
    ('answer', AssistantTextItem('terminal answer')),
  ]);

  void finish({bool interrupted = false}) =>
      current.finish(interrupted: interrupted);

  @override
  Future<List<ProjectRecord>> projects() async => [
    if (history.isNotEmpty || others.isNotEmpty)
      ProjectRecord(path: '/project', sessions: await sessionsIn('/project')),
  ];
  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => [
    if (history.isNotEmpty)
      SessionRecord(
        id: id,
        title: 'Native chat',
        cwd: cwd,
        updatedAt: DateTime(2024),
      ),
    for (final other in others)
      SessionRecord(
        id: other,
        title: 'Other chat',
        cwd: cwd,
        updatedAt: DateTime(2023),
      ),
  ];
  @override
  Future<void> delete(String id) async {
    deleted.add(id);
    history.clear();
  }

  @override
  Future<void> deleteIn(String id, String cwd) {
    deletedIn.add(cwd);
    return delete(id);
  }
}

class _Kernel
    with KernelEventSource
    implements AgentKernel, LoadsHistory, QueuesMessages {
  _Kernel(this.catalog, KernelContext context)
    : sessionId = context.resume?.id {
    if (sessionId != null) {
      scheduleMicrotask(
        () => emit(HistoryPrepended(nextSeq, [...catalog.history])),
      );
    }
  }
  final _Catalog catalog;
  KernelTurn? running;
  final queue = <KernelTurn>[];
  @override
  KernelDescriptor get descriptor => catalog.descriptor;
  @override
  String? sessionId;
  @override
  KernelHealth get health => catalog.failed
      ? const KernelHealth(KernelHealthStatus.failed, canSend: false)
      : KernelHealth.ready;
  @override
  void send(KernelTurn turn) {
    sessionId ??= catalog.id;
    catalog.turns.add(turn);
    if (running != null) {
      queue.add(turn);
    } else {
      _start(turn);
    }
  }

  void _start(KernelTurn turn) {
    running = turn;
    emit(TurnStarted(nextSeq, turn.id));
    final user = UserMessageItem(text: turn.text);
    final stored = catalog.name == 'codex' ? 'native-${turn.id}' : turn.id;
    emit(ItemUpserted(nextSeq, turn.id, user));
    emit(TurnIdentified(nextSeq, turn.id, stored));
    if (!catalog.unkept.contains(turn.text)) {
      catalog.history.add((stored, user));
    }
  }

  void finish({required bool interrupted}) {
    final turn = running!;
    running = null;
    final reply = AssistantTextItem('reply to ${turn.text}');
    if (!catalog.unkept.contains(turn.text)) {
      catalog.history.add(('reply-${turn.id}', reply));
    }
    emit(ItemUpserted(nextSeq, 'reply-${turn.id}', reply));
    emit(TurnEnded(nextSeq, turn.id, interrupted: interrupted));
    if (queue.isNotEmpty) _start(queue.removeAt(0));
  }

  @override
  KernelTurn? queuedTurn(String turnId) =>
      queue.where((turn) => turn.id == turnId).firstOrNull;

  @override
  Future<bool> cancelQueued(String turnId) async {
    final before = queue.length;
    queue.removeWhere((turn) => turn.id == turnId);
    return queue.length != before;
  }

  @override
  QueuedMessages get queuedMessages => QueuedMessages.afterTurn;
  @override
  void sendQueuedNow(String turnId) {}
  @override
  void moveQueued(String turnId, int index) {}

  @override
  bool get loadingHistory => catalog.loading;
  @override
  bool get hasEarlierHistory => catalog.earlier;
  @override
  bool get loadingEarlier => false;
  @override
  Future<void> loadEarlier() async {}
  @override
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async => [...catalog.searched];
  @override
  Future<void> loadUntil(String promptUuid) async =>
      catalog.loadedUntil.add(promptUuid);

  @override
  void cancel() {}
  @override
  void answer(String requestId, InteractionAnswer answer) {}
  @override
  void prepare() {}
  @override
  void release() => catalog.released++;
  @override
  void restart() {}
  @override
  void dispose() => closeEvents();
  @override
  Future<void> get stopped async {}
}

class _CommandKernel extends _Kernel implements ProvidesCommands {
  _CommandKernel(super.catalog, super.context);

  @override
  List<KernelCommand> get commands => const [];
}
