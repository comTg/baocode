import 'dart:async';

import 'package:bao_remote/acp.dart' show AcpExit, AcpTransport;
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/codex/codex_catalog.dart';
import 'package:baocode/kernel/codex/codex_kernel.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Codex on [_Server], its requests noted in [requests].
KernelDescriptor _codex(List<Map<String, Object?>> requests) {
  Future<AcpTransport> start(String? cwd) async => _Server(requests);
  late final KernelDescriptor codex;
  codex = KernelDescriptor(
    id: 'codex',
    label: 'Codex',
    icon: Icons.data_object_rounded,
    description: '',
    create: (context) => CodexKernel(codex, context, start: start),
    catalog: CodexCatalog(start: start),
  );
  return codex;
}

void main() {
  test('a permission older builds kept from Codex as the shared one is '
      'Codex\'s again: Claude Code\'s is its own', () async {
    final codex = _codex([]);
    final workspace = Workspace(
      kernels: [MockKernels.claudeCode, codex],
      preferences: MemoryPreferenceStore({
        'settings': {'mode': 'agent', 'permission': 'full-access'},
        'agents': {
          'native-id': {'permission': 'full-access'},
        },
      }),
    );
    addTearDown(workspace.dispose);
    await workspace.load();
    expect(workspace.selected.kernel, MockKernels.claudeCode);
    expect(workspace.selected.session.kernelContext.settings, {
      'mode': 'agent',
      kernelSettingKey(KernelChoiceKind.permission, codex.id): 'full-access',
    });
    // A new agent on Codex starts with it.
    final session = workspace.selected.session;
    session.kernelChoice!.onSelected(
      session.kernelChoice!.options.firstWhere((o) => o.id == codex.id),
    );
    expect(session.permissions?.selected.id, 'full-access');
  });

  test(
    'terminal Codex history is listed once, read in order and resumed',
    () async {
      final requests = <Map<String, Object?>>[];
      final codex = _codex(requests);
      final workspace = Workspace(
        kernels: [MockKernels.claudeCode, codex],
        preferences: MemoryPreferenceStore({
          'settings': {
            'permission': 'full-access',
            'model': 'gpt-test',
            'effort': 'high',
            'effort@gpt-test': 'high',
          },
          'agents': {
            'native-id': {'model': 'gpt-test', 'effort': 'high'},
          },
        }),
      );
      addTearDown(workspace.dispose);
      await workspace.load();
      expect(workspace.selected.kernel, MockKernels.claudeCode);
      expect(workspace.newAgentModel, isNull);
      expect(workspace.selected.session.kernelContext.settings, {
        'permission': 'full-access',
      });
      await workspace.refresh();
      final thread = workspace.threads
          .where((thread) => thread.id == 'native-id')
          .single;
      expect(thread.title, 'Terminal Codex chat');
      expect(thread.kernel, codex);
      expect(thread.project.path, p.normalize('/repo'));
      expect(
        workspace.threads.where((thread) => thread.id == 'baocode-id'),
        hasLength(1),
      );
      expect(
        workspace.threads.where((thread) => thread.id == 'editor-id'),
        isEmpty,
      );
      expect(
        requests.firstWhere(
          (request) => request['method'] == 'thread/list',
        )['params'],
        containsPair('sourceKinds', containsAll(['cli', 'vscode'])),
      );

      workspace.select(thread);
      final session = thread.session..attach();
      await pumpEventQueue();
      expect(session.kernelChoice!.selected.id, codex.id);
      expect(session.sessionId, 'native-id');
      expect(session.permissions?.selected.id, 'on-request');
      expect(session.models?.selected.id, 'gpt-test');
      expect(session.selected(KernelChoiceKind.effort), 'high');
      expect(session.itemCount, 2);
      expect((session.itemAt(0) as UserMessageItem).text, 'Terminal prompt');
      expect(session.hasEarlierHistory, isTrue);
      expect(
        requests.where((request) => request['method'] == 'thread/resume'),
        isEmpty,
      );

      await session.loadEarlier();
      expect(session.hasEarlierHistory, isFalse);
      expect((session.itemAt(0) as UserMessageItem).text, 'Earlier prompt');
      expect((session.itemAt(3) as AssistantTextItem).text, 'Terminal reply');

      final effort = session.modelSettings('gpt-test').single;
      expect(effort.options.map((option) => option.id), ['low', 'high']);
      effort.onSelected(effort.options.first);
      expect(session.selected(KernelChoiceKind.effort), 'low');
      expect(workspace.newAgentModel, isNull);
      expect(
        session.send(const ComposerMessage(text: 'Continue here')),
        isNotNull,
      );
      await pumpEventQueue();
      expect(session.isStreaming, isFalse);
      expect((session.itemAt(5) as AssistantTextItem).text, 'Continued');
      for (final method in ['thread/resume', 'turn/start']) {
        final request = requests
            .where((request) => request['method'] == method)
            .single;
        expect(request['params'], containsPair('threadId', 'native-id'));
      }
      final turnStart = requests.singleWhere(
        (request) => request['method'] == 'turn/start',
      )['params'];
      expect(turnStart, containsPair('model', 'gpt-test'));
      expect(turnStart, containsPair('effort', 'low'));
      expect(
        requests.where((request) => request['method'] == 'thread/start'),
        isEmpty,
      );
      // App Server item ids are local to their turn. A repeated reply id
      // must append to the shared timeline instead of replacing a past answer.
      expect(
        session.send(const ComposerMessage(text: 'Another turn')),
        isNotNull,
      );
      await pumpEventQueue();
      expect(session.itemCount, 8);
      expect((session.itemAt(5) as AssistantTextItem).text, 'Continued');
      expect((session.itemAt(6) as UserMessageItem).text, 'Another turn');
      expect((session.itemAt(7) as AssistantTextItem).text, 'Continued');
      await workspace.refresh();
      expect(
        workspace.threads.where((thread) => thread.id == 'native-id'),
        hasLength(1),
      );
    },
  );
}

class _Server implements AcpTransport {
  _Server(this.requests);

  final List<Map<String, Object?>> requests;
  final _messages = StreamController<Map<String, Object?>>.broadcast(
    sync: true,
  );

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<AcpExit> get exited => _messages.done.then((_) => const AcpExit(0));

  @override
  void close() => unawaited(_messages.close());

  static Map<String, Object?> _turn(String id, String prompt, String reply) => {
    'id': id,
    'status': 'completed',
    'items': [
      {
        'type': 'userMessage',
        'id': 'p',
        'content': [
          {'type': 'text', 'text': prompt},
        ],
      },
      {'type': 'agentMessage', 'id': 'r', 'text': reply},
    ],
  };

  @override
  void write(Map<String, Object?> message) {
    requests.add(message);
    final id = message['id'];
    if (id == null) return;
    final params = message['params'] as Map;
    final result = switch (message['method']) {
      'thread/list' => {
        'data': [
          {
            'id': 'native-id',
            'preview': 'Terminal Codex chat',
            'cwd': '/repo',
            'updatedAt': 1,
            'source': 'cli',
          },
          if ((params['sourceKinds'] as List).contains('vscode'))
            for (final (id, originator) in const [
              ('baocode-id', 'baocode'),
              ('editor-id', 'codex_vscode'),
            ])
              {
                'id': id,
                'preview': 'App-created chat',
                'cwd': '/repo',
                'updatedAt': 1,
                'source': 'vscode',
                'originator': originator,
              },
        ],
      },
      'thread/read' => {
        'thread': {
          'id': 'native-id',
          'modelProvider': 'openai',
          'model': 'gpt-test',
          'reasoningEffort': 'high',
        },
      },
      'model/list' => {
        'data': [
          {
            'model': 'gpt-test',
            'displayName': 'GPT Test',
            'defaultReasoningEffort': 'low',
            'supportedReasoningEfforts': [
              {'reasoningEffort': 'low'},
              {'reasoningEffort': 'high'},
            ],
          },
        ],
      },
      'thread/turns/list' =>
        params['cursor'] == 'earlier'
            ? {
                'data': [_turn('older', 'Earlier prompt', 'Earlier reply')],
              }
            : {
                'data': [_turn('latest', 'Terminal prompt', 'Terminal reply')],
                'nextCursor': 'earlier',
              },
      'thread/resume' => {
        'thread': {'id': 'native-id'},
      },
      'turn/start' => {
        'turn': {'id': 'follow-up'},
      },
      _ => <String, Object?>{},
    };
    _messages.add({'id': id, 'result': result});
    if (message['method'] != 'turn/start') return;
    _messages.add({
      'method': 'item/completed',
      'params': {
        'threadId': 'native-id',
        'item': {
          'type': 'agentMessage',
          'id': 'follow-up-reply',
          'text': 'Continued',
        },
      },
    });
    _messages.add({
      'method': 'turn/completed',
      'params': {
        'threadId': 'native-id',
        'turn': {'id': 'follow-up', 'status': 'completed'},
      },
    });
  }
}
