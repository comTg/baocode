import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:bao_remote/acp.dart' show AcpExit, AcpTransport;
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/kernel/qoder/qoder_rounds.dart';
import 'package:baocode/kernel/qoder/qoder_transport_core.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Json = Map<String, Object?>;

const _launch = ClaudeLaunch(cwd: '/workspace', persist: false, model: 'auto');
const _full = 'bypass_permissions';
const _fullLaunch = ClaudeLaunch(
  cwd: '/workspace',
  persist: false,
  permissionMode: _full,
);
const _user = {
  'type': 'user',
  'uuid': 'user-1',
  'message': {'role': 'user', 'content': 'Hello'},
};

Future<QoderTransport> _start(
  AcpTransport wire,
  ClaudeLaunch launch,
  SessionStore store, {
  QoderEdition edition = QoderEdition.cn,
  String? resume,
  bool denyPermissions = false,
}) => QoderTransport.start(
  wire,
  launch,
  store,
  edition: edition,
  resume: resume,
  denyPermissions: denyPermissions,
);

void main() {
  late _Wire wire;
  late SessionStore store;

  setUp(() {
    wire = _Wire();
    store = SessionStore(sessionId: 'bao-id', cwd: _launch.cwd);
  });
  tearDown(() => wire.close());

  test('Qoder startup and saved sessions are separated by edition', () async {
    for (final windows in [false, true]) {
      expect(
        QoderEdition.global.executables(windows: windows),
        isNot(contains(anyOf(QoderEdition.cn.executables(windows: windows)))),
      );
    }
    expect(QoderEdition.global.tokenVariable, 'QODER_PERSONAL_ACCESS_TOKEN');
    expect(QoderEdition.cn.tokenVariable, 'QODERCN_PERSONAL_ACCESS_TOKEN');
    store.note({
      'type': QoderTransport.sessionNote,
      'acpSessionId': 'legacy-cn',
    });
    expect(QoderTransport.savedSessionId(store, QoderEdition.cn), 'legacy-cn');
    expect(QoderTransport.savedSessionId(store, QoderEdition.global), isNull);

    final transport = await _start(
      wire,
      const ClaudeLaunch(cwd: '/workspace', model: 'auto'),
      store,
      edition: QoderEdition.global,
    );
    transport.write(_user);
    wire.chunk('agent_message_chunk', 'hello');
    wire.finish();
    await pumpEventQueue();
    expect(
      QoderTransport.savedSessionId(store, QoderEdition.global),
      'qoder-id',
    );
    expect(QoderTransport.savedSessionId(store, QoderEdition.cn), isNull);
    expect(store.chain.last['kernelId'], 'qoder-acp');
  });

  test('initializes and converts streamed text, thoughts and tools', () async {
    final transport = await _start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    expect(wire.requests.map((m) => m['method']), [
      'initialize',
      'session/new',
    ]);
    expect(wire.params('initialize')['protocolVersion'], 1);
    expect(wire.params('session/new'), {'cwd': '/workspace', 'mcpServers': []});
    expect(transport.models.single.id, 'auto');

    transport.write(_user);
    final prompt = wire.params('session/prompt');
    expect(prompt['sessionId'], 'qoder-id');
    final blocks = prompt['prompt']! as List;
    expect(blocks.last, {'type': 'text', 'text': 'Hello'});
    expect(blocks.first['text'], contains('<instructions>'));
    wire.chunk('agent_thought_chunk', 'thinking');
    wire.chunk('agent_message_chunk', 'hello');
    wire.update({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'call',
      'kind': 'read',
      'title': 'Read file',
      'rawInput': {'path': 'file'},
    });
    wire.update({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'call',
      'status': 'completed',
      'content': [
        {
          'type': 'content',
          'content': {'type': 'text', 'text': 'tool output'},
        },
      ],
    });
    wire.chunk('agent_message_chunk', ' world');
    wire.finish();
    await pumpEventQueue();

    final init = seen.first;
    expect(init['subtype'], 'init');
    expect(init, isNot(contains('session_id')));
    expect(
      seen,
      contains(
        predicate<_Json>(
          (m) =>
              m['type'] == 'command_lifecycle' && m['command_uuid'] == 'user-1',
        ),
      ),
    );
    final deltas = seen
        .map((m) => m['event'])
        .whereType<Map>()
        .map((e) => e['delta'])
        .whereType<Map>();
    expect(deltas.map((m) => m['type']), [
      'thinking_delta',
      'text_delta',
      'text_delta',
    ]);
    final result = seen.singleWhere((m) => m['type'] == 'result');
    expect(result['result'], 'hello world');
    expect(result['is_error'], false);
    expect(store.chain.first['uuid'], 'user-1');
    expect(store.chain.first['kernelId'], 'qoder-cn-acp');
    final counted = seen.singleWhere(
      (m) => m['subtype'] == QoderRounds.sentEvent,
    );
    expect(counted['prompt_uuid'], 'user-1');
    final toolUse = _content(store.chain[2]);
    final toolResult = _content(store.chain[3]);
    expect(toolUse['type'], 'tool_use');
    expect(toolResult['tool_use_id'], toolUse['id']);
    expect(toolResult['content'], 'tool output');
    expect(store.chain[1]['kernelId'], 'qoder-cn-acp');
    transport.close();
    await transport.exited;
    await pumpEventQueue();
    expect(seen.last['type'], ClaudeExit.type);
  });

  test(
    'negotiates grouped config model selection and reports unlisted IDs',
    () async {
      wire.catalog = _config('a');
      final launch = ClaudeLaunch(cwd: _launch.cwd, model: 'b', persist: false);
      final transport = await _start(wire, launch, store);
      expect(wire.params('session/set_config_option'), {
        'sessionId': 'qoder-id',
        'configId': 'model-config',
        'value': 'b',
      });
      expect(transport.models.map((m) => (m.id, m.label)), [
        ('a', 'A'),
        ('b', 'B'),
      ]);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_control('set_model', {'model': 'unknown'}));
      await pumpEventQueue();
      expect((seen.last['response']! as Map)['error'], contains('unknown'));
      expect(
        wire.requests.where((m) => m['method'] == 'session/set_config_option'),
        hasLength(1),
      );
    },
  );

  test('selects legacy model when advertised', () async {
    wire.catalog = {
      'models': {
        'currentModelId': 'a',
        'availableModels': [
          {'modelId': 'a', 'name': 'A'},
          {'modelId': 'b', 'name': 'B'},
        ],
      },
    };
    final launch = ClaudeLaunch(cwd: _launch.cwd, model: 'b', persist: false);
    final transport = await _start(wire, launch, store);
    expect(transport.models.map((m) => m.id), ['a', 'b']);
    expect(wire.params('session/set_model'), {
      'sessionId': 'qoder-id',
      'modelId': 'b',
    });
  });

  test(
    'requires a known model and does not assume config update succeeded',
    () async {
      wire.catalog = _config('a');
      wire.rejectModel = true;
      await expectLater(
        _start(wire, const ClaudeLaunch(cwd: '/workspace', model: 'b'), store),
        throwsA(
          isA<ClaudeUnavailable>().having(
            (e) => e.message,
            'message',
            contains('did not confirm model'),
          ),
        ),
      );
      expect(wire.closed, true);
    },
  );

  test('approves only a correlated, explicit allow-once decision', () async {
    final transport = await _start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    wire.permission(41);
    await pumpEventQueue();
    final approval = seen.singleWhere((m) => m['type'] == 'control_request');
    expect((approval['request']! as Map)['subtype'], 'can_use_tool');
    transport.write(_decision('wrong-id', 'allow'));
    expect(wire.reply(41), isNull);
    transport.write(_decision(approval['request_id'], 'allow'));
    await pumpEventQueue();
    expect(wire.outcome(41), {'outcome': 'selected', 'optionId': 'once'});
    wire.permission(42, onlyAlways: true);
    wire.permission(43, session: 'another');
    wire.agentRequest(44, 'fs/write_text_file', const {});
    await pumpEventQueue();
    expect(wire.outcome(42), {'outcome': 'selected', 'optionId': 'reject'});
    expect(wire.outcome(43), {'outcome': 'selected', 'optionId': 'reject'});
    expect((wire.reply(44)!['error']! as Map)['code'], -32601);
    expect(seen.where((m) => m['type'] == 'control_request'), hasLength(1));
  });

  for (final config in [true, false]) {
    final protocol = config ? 'config options' : 'legacy modes';
    final method = config ? 'session/set_config_option' : 'session/set_mode';

    test(
      '$protocol advertises Full Access without enabling it by default',
      () async {
        wire.catalog = _modes(config, 'default');
        final transport = await _start(wire, _launch, store);
        final seen = <_Json>[];
        transport.messages.listen(seen.add);
        await pumpEventQueue();
        expect(seen.single['permissionMode'], 'default');
        expect(seen.single['qoderSupportsFullAccess'], true);
        expect(wire.requests.where((m) => m['method'] == method), isEmpty);
      },
    );

    test(
      '$protocol confirms an explicit initial Full Access request',
      () async {
        wire.catalog = _modes(config, 'default');
        wire.notifyModeBeforeAck = true;
        final transport = await _start(wire, _fullLaunch, store);
        final seen = <_Json>[];
        transport.messages.listen(seen.add);
        await pumpEventQueue();
        expect(wire.params(method), {
          'sessionId': 'qoder-id',
          if (config) ...{
            'configId': 'permission-config',
            'value': _full,
          } else
            'modeId': _full,
        });
        expect(seen.single['permissionMode'], _full);
        expect(seen.single['qoderSupportsFullAccess'], true);

        transport.write(_user);
        wire.permission(41);
        await pumpEventQueue();
        expect(wire.reply(41), isNull);
        final approval = seen.singleWhere(
          (m) => m['type'] == 'control_request',
        );
        transport.write(_decision(approval['request_id'], 'deny'));
        await pumpEventQueue();
        expect(wire.outcome(41), {'outcome': 'selected', 'optionId': 'reject'});
      },
    );

    test('$protocol applies the launch choice after resuming', () async {
      wire.capabilities = config
          ? {'loadSession': true}
          : {
              'sessionCapabilities': {'resume': {}},
            };
      wire.catalog = _modes(config, 'default');
      final transport = await _start(
        wire,
        _fullLaunch,
        store,
        resume: 'qoder-id',
      );
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      await pumpEventQueue();
      expect(wire.requests.map((m) => m['method']), [
        'initialize',
        config ? 'session/load' : 'session/resume',
        method,
      ]);
      expect(seen.single['permissionMode'], _full);
      expect(seen.single['session_id'], 'bao-id');
    });

    test(
      '$protocol queues prompts until an idle switch is confirmed',
      () async {
        wire.catalog = _modes(config, 'default');
        wire.deferMode = true;
        final transport = await _start(wire, _launch, store);
        final seen = <_Json>[];
        transport.messages.listen(seen.add);
        transport.write(_control('set_permission_mode', {'mode': _full}));
        wire.modeUpdate(config, _full);
        transport.write(_user);
        await pumpEventQueue();
        expect(
          wire.requests.where((m) => m['method'] == 'session/prompt'),
          isEmpty,
        );
        expect(seen.where((m) => m['type'] == 'control_response'), isEmpty);
        wire.modeReply(config, _full);
        await pumpEventQueue();
        expect((seen[1]['response']! as Map)['response'], {'mode': _full});
        expect(wire.params('session/prompt')['sessionId'], 'qoder-id');

        transport.write(_control('set_permission_mode', {'mode': 'default'}));
        await pumpEventQueue();
        expect((seen.last['response']! as Map)['error'], contains('idle'));
        expect(wire.requests.where((m) => m['method'] == method), hasLength(1));
        wire.finish();
        await pumpEventQueue();
        transport.write(_control('set_permission_mode', {'mode': 'default'}));
        wire.modeUpdate(config, 'default');
        wire.modeReply(config, 'default');
        await pumpEventQueue();
        expect((seen.last['response']! as Map)['response'], {
          'mode': 'default',
        });
        wire.modeUpdate(config, _full);
        await transport.exited;
        expect(wire.closed, true);
      },
    );
  }

  test(
    'Qoder 1.1.104 maps the advertised yolo mode on new and loaded sessions',
    () async {
      for (final resume in [null, 'qoder-id']) {
        final realShape = _Wire()
          ..capabilities = {'loadSession': true}
          ..catalog = {
            ..._modes(true, 'default', fullId: 'yolo'),
            ..._modes(false, 'default', fullId: 'yolo'),
          }
          ..notifyModeBeforeAck = true
          ..fullId = 'yolo';
        addTearDown(realShape.close);
        final transport = await _start(
          realShape,
          resume == null ? _launch : _fullLaunch,
          store,
          resume: resume,
        );
        final seen = <_Json>[];
        transport.messages.listen(seen.add);
        await pumpEventQueue();
        expect(seen.single['qoderSupportsFullAccess'], true);
        expect(
          seen.single['permissionMode'],
          resume == null ? 'default' : _full,
        );
        if (resume == null) {
          transport.write(_control('set_permission_mode', {'mode': _full}));
          await pumpEventQueue();
          expect((seen.last['response']! as Map)['response'], {'mode': _full});
        }
        expect(realShape.params('session/set_config_option')['value'], 'yolo');
        transport.write(_control('set_permission_mode', {'mode': 'default'}));
        await pumpEventQueue();
        expect(
          realShape.params('session/set_config_option')['value'],
          'default',
        );
        expect((seen.last['response']! as Map)['response'], {
          'mode': 'default',
        });
        transport.close();
        await transport.exited;
      }
    },
  );

  for (final other in [
    _modes(false, _full),
    {
      'configOptions': [
        ..._modes(true, 'default')['configOptions']! as List,
        {'id': 'other-mode', 'category': 'mode', 'currentValue': _full},
      ],
    },
  ]) {
    test('contradictory startup mode snapshot closes ($other)', () async {
      wire.catalog = {..._modes(true, 'default'), ...other};
      await expectLater(
        _start(wire, _launch, store),
        throwsA(isA<ClaudeUnavailable>()),
      );
      expect(wire.closed, true);
      expect(wire.requests.map((m) => m['method']), [
        'initialize',
        'session/new',
      ]);
    });
  }

  test('Full Access is not offered without an advertised downgrade', () async {
    wire.catalog = {
      'configOptions': [
        {
          'id': 'permission-config',
          'category': 'mode',
          'currentValue': 'default',
          'options': [
            {'value': _full, 'name': 'Full Access'},
          ],
        },
      ],
    };
    final transport = await _start(wire, _fullLaunch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    await pumpEventQueue();
    expect(seen.single['permissionMode'], 'default');
    expect(seen.single['qoderSupportsFullAccess'], false);
    expect(wire.requests.map((m) => m['method']), [
      'initialize',
      'session/new',
    ]);
  });

  test(
    'unsupported Full Access falls back to default and cannot be selected',
    () async {
      wire.catalog = _modes(true, 'default', advertiseFull: false);
      final transport = await _start(wire, _fullLaunch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_control('set_permission_mode', {'mode': _full}));
      await pumpEventQueue();
      expect(seen.first['permissionMode'], 'default');
      expect(seen.first['qoderSupportsFullAccess'], false);
      expect((seen.last['response']! as Map)['subtype'], 'error');
      expect(wire.requests.map((m) => m['method']), [
        'initialize',
        'session/new',
      ]);
    },
  );

  test('auxiliary startup resets even a loaded Full Access session', () async {
    wire.capabilities = {'loadSession': true};
    wire.catalog = _modes(true, _full);
    final transport = await _start(
      wire,
      _fullLaunch,
      store,
      resume: 'qoder-id',
      denyPermissions: true,
    );
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    expect(wire.params('session/set_config_option')['value'], 'default');
    transport.write(_control('set_permission_mode', {'mode': _full}));
    transport.write(_user);
    wire.permission(41);
    await pumpEventQueue();
    expect(seen.first['permissionMode'], 'default');
    expect(seen.first['qoderSupportsFullAccess'], false);
    expect(seen.where((m) => m['type'] == 'control_request'), isEmpty);
    expect(wire.outcome(41), {'outcome': 'selected', 'optionId': 'reject'});
  });

  test(
    'unconfirmed initial Full Access closes without accepting prompts',
    () async {
      wire.catalog = _modes(true, 'default');
      wire.modeResponses = ['default'];
      await expectLater(
        _start(wire, _fullLaunch, store),
        throwsA(isA<ClaudeUnavailable>()),
      );
      expect(wire.closed, true);
      expect(
        wire.requests.where((m) => m['method'] == 'session/prompt'),
        isEmpty,
      );
    },
  );

  test('a verified config rejection preserves the confirmed mode', () async {
    wire.catalog = _modes(true, 'default');
    wire.modeResponses = ['default'];
    final transport = await _start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_control('set_permission_mode', {'mode': _full}));
    transport.write(_user);
    await pumpEventQueue();
    expect((seen[1]['response']! as Map)['subtype'], 'error');
    expect(wire.closed, false);
    expect(wire.params('session/prompt')['sessionId'], 'qoder-id');
    transport.write(_control('initialize'));
    await pumpEventQueue();
    expect(
      (seen.last['response']! as Map)['response']['current_permission_mode'],
      'default',
    );
  });

  for (final rollback in ['default', null]) {
    test(
      'unverified config response requires verified rollback ($rollback)',
      () async {
        wire.catalog = _modes(true, 'default');
        wire.modeResponses = [null, rollback];
        final transport = await _start(wire, _launch, store);
        final seen = <_Json>[];
        transport.messages.listen(seen.add);
        transport.write(_control('set_permission_mode', {'mode': _full}));
        transport.write(_user);
        await pumpEventQueue();
        expect(wire.params('session/set_config_option')['value'], 'default');
        expect(wire.closed, rollback == null);
        expect(
          wire.requests.where((m) => m['method'] == 'session/prompt'),
          hasLength(rollback == null ? 0 : 1),
        );
        expect(
          seen.where((m) => m['type'] == 'control_response').single['response'],
          containsPair('subtype', 'error'),
        );
      },
    );
  }

  for (final rejectedMode in [_full, null]) {
    test(
      'failed downgrade ($rejectedMode) closes without running queued prompts',
      () async {
        wire.catalog = _modes(true, _full);
        wire.modeResponses = [rejectedMode];
        final transport = await _start(wire, _fullLaunch, store);
        final seen = <_Json>[];
        transport.messages.listen(seen.add);
        transport.write(_control('set_permission_mode', {'mode': 'default'}));
        transport.write(_user);
        await transport.exited;
        await pumpEventQueue();
        expect(wire.closed, true);
        expect(wire.requests.map((m) => m['method']), [
          'initialize',
          'session/new',
          'session/set_config_option',
        ]);
        expect(wire.params('session/set_config_option')['value'], 'default');
        expect(
          seen.where((m) => m['type'] == 'control_response').single['response'],
          containsPair('subtype', 'error'),
        );
      },
    );
  }

  test('resets an advertised bypass mode before accepting prompts', () async {
    wire.catalog = {
      'modes': {
        'currentModeId': 'bypass_permissions',
        'availableModes': [
          {'id': 'default', 'name': 'Default'},
        ],
      },
    };
    final transport = await _start(wire, _launch, store);
    expect(wire.params('session/set_mode'), {
      'sessionId': 'qoder-id',
      'modeId': 'default',
    });
    transport.write(_user);
    wire.update({
      'sessionUpdate': 'current_mode_update',
      'currentModeId': 'bypass_permissions',
    });
    await transport.exited;
    expect(wire.closed, true);
  });

  test(
    'auxiliary mode rejects tool permissions without asking BaoCode',
    () async {
      final transport = await _start(
        wire,
        _launch,
        store,
        denyPermissions: true,
      );
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_user);
      wire.permission(41);
      await pumpEventQueue();
      expect(wire.outcome(41), {'outcome': 'selected', 'optionId': 'reject'});
      expect(seen.any((m) => m['type'] == 'control_request'), false);
    },
  );

  test(
    'interrupt sends ACP cancel, dismisses approval, and keeps session open',
    () async {
      final transport = await _start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_user);
      wire.permission(41);
      await pumpEventQueue();
      transport.write(_control('interrupt'));
      expect(wire.params('session/cancel'), {'sessionId': 'qoder-id'});
      expect(wire.requests.last, isNot(contains('id')));
      wire.finish(stopReason: 'cancelled');
      await pumpEventQueue();
      expect(wire.outcome(41), {'outcome': 'cancelled'});
      expect(seen.any((m) => m['type'] == 'control_cancel_request'), true);
      expect(
        seen.singleWhere((m) => m['type'] == 'result')['subtype'],
        'cancelled',
      );
      expect(wire.closed, false);
      transport.write(_user);
      expect(
        wire.requests.where((m) => m['method'] == 'session/prompt'),
        hasLength(2),
      );
      transport.close();
      await transport.exited;
    },
  );

  test(
    'preserves a transcript and negotiates load without replaying duplicates',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'qoder-transport-test-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final disk = SessionStore(
        sessionId: 'bao-id',
        cwd: _launch.cwd,
        file: '${dir.path}/bao-id.jsonl',
      );
      final first = await _start(
        wire,
        const ClaudeLaunch(cwd: '/workspace'),
        disk,
      );
      final firstMessages = <_Json>[];
      first.messages.listen(firstMessages.add);
      await pumpEventQueue();
      expect(firstMessages.single, isNot(contains('session_id')));
      expect(await File(disk.file!).exists(), false);
      first.write(_user);
      wire.chunk('agent_message_chunk', 'old text');
      wire.finish();
      await pumpEventQueue();
      expect(
        firstMessages.where((m) => m['subtype'] == 'init').last['session_id'],
        'bao-id',
      );
      first.close();
      await first.exited;
      final restored = await SessionStore.resumeAsync(
        sessionId: 'bao-id',
        cwd: _launch.cwd,
        file: disk.file!,
      );
      final id = restored.extras.single['acpSessionId']! as String;
      expect(id, 'qoder-id');
      expect(restored.chain.map((row) => row['type']), ['user', 'assistant']);
      wire = _Wire()
        ..capabilities = {
          'loadSession': true,
          'sessionCapabilities': {'resume': {}},
        };
      final transport = await _start(wire, _launch, restored, resume: id);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      await pumpEventQueue();
      expect(wire.params('session/load')['sessionId'], id);
      expect(seen.map((e) => e['subtype']), ['init']);
      expect(restored.chain, hasLength(2));
    },
  );

  test(
    'uses resume only when advertised and never substitutes a new session',
    () async {
      await expectLater(
        _start(wire, _launch, store, resume: 'qoder-id'),
        throwsA(
          isA<ClaudeUnavailable>().having(
            (e) => e.message,
            'message',
            contains('does not advertise'),
          ),
        ),
      );
      expect(wire.requests.map((m) => m['method']), ['initialize']);
      wire = _Wire()
        ..capabilities = {
          'sessionCapabilities': {'resume': {}},
        };
      await _start(wire, _launch, store, resume: 'qoder-id');
      expect(wire.params('session/resume')['sessionId'], 'qoder-id');
    },
  );

  test(
    'counts dispatched rounds, not prompts taken back from the queue',
    () async {
      final transport = await _start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_user);
      transport.write({..._user, 'uuid': 'retracted'});
      transport.write(
        _control('cancel_async_message', {'message_uuid': 'retracted'}),
      );
      wire.finish();
      await pumpEventQueue();
      final rounds = seen.where(
        (message) => message['subtype'] == QoderRounds.sentEvent,
      );
      expect(rounds.map((message) => message['prompt_uuid']), ['user-1']);
      expect(store.prompts.map((prompt) => prompt['uuid']), ['user-1']);
      transport.close();
    },
  );

  test(
    'surfaces startup and prompt RPC errors and keeps a valid result',
    () async {
      wire.failure = 'session/new';
      await expectLater(
        _start(wire, _launch, store),
        throwsA(
          isA<ClaudeUnavailable>().having(
            (e) => e.message,
            'message',
            contains('test RPC failure'),
          ),
        ),
      );
      expect(wire.closed, true);
      wire = _Wire()..failure = 'session/prompt';
      final transport = await _start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_user);
      await pumpEventQueue();
      final result = seen.singleWhere((m) => m['type'] == 'result');
      expect(result['result'], contains('test RPC failure'));
      expect(result['is_error'], true);
    },
  );
}

_Json _content(_Json entry) =>
    ((entry['message']! as Map)['content'] as List).single as _Json;

_Json _control(String subtype, [_Json fields = const {}]) => {
  'type': 'control_request',
  'request_id': subtype,
  'request': {'subtype': subtype, ...fields},
};

_Json _decision(Object? id, String behavior) => {
  'type': 'control_response',
  'response': {
    'subtype': 'success',
    'request_id': id,
    'response': {'behavior': behavior},
  },
};

_Json _config(String current) => {
  'configOptions': [
    {
      'id': 'model-config',
      'type': 'select',
      'category': 'model',
      'currentValue': current,
      'options': [
        {
          'group': 'group',
          'name': 'Group',
          'options': [
            {'value': 'a', 'name': 'A'},
            {'value': 'b', 'name': 'B'},
          ],
        },
      ],
    },
  ],
};

_Json _modes(
  bool config,
  String current, {
  bool advertiseFull = true,
  String fullId = _full,
}) => config
    ? {
        'configOptions': [
          {
            'id': 'permission-config',
            'type': 'select',
            'category': 'mode',
            'currentValue': current,
            'options': [
              {'value': 'default', 'name': 'Default'},
              if (advertiseFull)
                {
                  'group': 'advanced',
                  'name': 'Advanced',
                  'options': [
                    {'value': fullId, 'name': 'Full Access'},
                  ],
                },
            ],
          },
        ],
      }
    : {
        'modes': {
          'currentModeId': current,
          'availableModes': [
            {'id': 'default', 'name': 'Default'},
            if (advertiseFull) {'id': fullId, 'name': 'Full Access'},
          ],
        },
      };

class _Wire implements AcpTransport {
  final _fromAgent = StreamController<_Json>();
  final _exited = Completer<AcpExit>();
  final written = <_Json>[];
  _Json capabilities = const {};
  _Json catalog = const {};
  String? failure;
  bool rejectModel = false;
  bool deferMode = false;
  bool notifyModeBeforeAck = false;
  String fullId = _full;
  List<String?> modeResponses = [];

  bool get closed => _exited.isCompleted;
  Iterable<_Json> get requests => written.where((m) => m.containsKey('method'));
  _Json params(String name) =>
      requests.lastWhere((m) => m['method'] == name)['params']! as _Json;
  _Json? reply(int id) => written
      .where((m) => m['id'] == id && !m.containsKey('method'))
      .lastOrNull;
  Object? outcome(int id) => (reply(id)?['result'] as Map?)?['outcome'];

  @override
  Stream<_Json> get messages => _fromAgent.stream;
  @override
  Future<AcpExit> get exited => _exited.future;
  @override
  void close() {
    if (closed) return;
    unawaited(_fromAgent.close());
    _exited.complete(const AcpExit(0));
  }

  @override
  void write(_Json message) {
    written.add(message);
    final method = message['method'];
    final id = message['id'];
    if (method == null || id == null) return;
    if (method == failure) {
      _add({
        'id': id,
        'error': {'code': -32603, 'message': 'test RPC failure'},
      });
      return;
    }
    switch (method) {
      case 'initialize':
        _add({
          'id': id,
          'result': {'protocolVersion': 1, 'agentCapabilities': capabilities},
        });
      case 'session/new':
        _add({
          'id': id,
          'result': {'sessionId': 'qoder-id', ...catalog},
        });
      case 'session/load':
        chunk('agent_message_chunk', 'old text');
        _add({'id': id, 'result': catalog});
      case 'session/resume' || 'session/set_model':
        _add({'id': id, 'result': catalog});
      case 'session/set_mode':
        _handleMode(false, params('session/set_mode')['modeId']! as String);
      case 'session/set_config_option':
        final params = this.params('session/set_config_option');
        final value = params['value']! as String;
        if (params['configId'] == 'permission-config') {
          _handleMode(true, value);
        } else {
          _add({'id': id, 'result': _config(rejectModel ? 'a' : value)});
        }
    }
  }

  void _handleMode(bool config, String target) {
    if (notifyModeBeforeAck) {
      if (config && fullId == 'yolo') modeUpdate(false, target);
      modeUpdate(config, target);
    }
    if (!deferMode) {
      modeReply(
        config,
        modeResponses.isEmpty ? target : modeResponses.removeAt(0),
      );
    }
  }

  void modeReply(bool config, String? current) {
    final method = config ? 'session/set_config_option' : 'session/set_mode';
    _add({
      'id': requests.lastWhere((m) => m['method'] == method)['id'],
      'result': config && current != null
          ? _modes(config, current, fullId: fullId)
          : const {},
    });
  }

  void modeUpdate(bool config, String current) => update(
    config
        ? {
            'sessionUpdate': 'config_option_update',
            ..._modes(config, current, fullId: fullId),
          }
        : {'sessionUpdate': 'current_mode_update', 'currentModeId': current},
  );

  void finish({String stopReason = 'end_turn'}) => _add({
    'id': requests.lastWhere((m) => m['method'] == 'session/prompt')['id'],
    'result': {'stopReason': stopReason},
  });

  void permission(
    int id, {
    bool onlyAlways = false,
    String session = 'qoder-id',
  }) {
    agentRequest(id, 'session/request_permission', {
      'sessionId': session,
      'toolCall': {
        'toolCallId': 'call',
        'title': 'Read file',
        'rawInput': {'path': 'file'},
      },
      'options': [
        {'kind': 'allow_always', 'optionId': 'always'},
        if (!onlyAlways) {'kind': 'allow_once', 'optionId': 'once'},
        {'kind': 'reject_once', 'optionId': 'reject'},
      ],
    });
  }

  void agentRequest(int id, String method, _Json params) =>
      _add({'id': id, 'method': method, 'params': params});
  void chunk(String kind, String text) => update({
    'sessionUpdate': kind,
    'content': {'type': 'text', 'text': text},
  });
  void update(_Json update) => _add({
    'method': 'session/update',
    'params': {'sessionId': 'qoder-id', 'update': update},
  });
  void _add(_Json message) => _fromAgent.add({'jsonrpc': '2.0', ...message});
}
