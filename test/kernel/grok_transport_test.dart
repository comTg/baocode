import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show AgentPaths, SessionStore;
import 'package:bao_remote/acp.dart' show AcpExit, AcpTransport;
import 'package:bao_remote/local.dart' show ClaudeEnvironment;
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_haiku.dart';
import 'package:baocode/kernel/grok/grok_edition.dart';
import 'package:baocode/kernel/grok/grok_transport_core.dart';
import 'package:baocode/kernel/grok/grok_transport_io.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

typedef _Json = Map<String, Object?>;

_Json _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : const <String, Object?>{};

const _launch = ClaudeLaunch(
  cwd: '/workspace',
  persist: false,
  model: 'grok-4',
);
const _user = {
  'type': 'user',
  'uuid': 'user-1',
  'message': {'role': 'user', 'content': 'Hello'},
};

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

_Json _content(_Json entry) =>
    ((entry['message']! as Map)['content'] as List).single as _Json;

String _promptText(_Json prompt) => [
  for (final block in (prompt['prompt']! as List).cast<Map>())
    if (block['type'] == 'text') block['text'] as String,
].join('\n');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late _GrokWire wire;
  late SessionStore store;
  late List<_GrokWire> wires;

  _GrokWire makeWire() {
    final created = _GrokWire();
    wires.add(created);
    return created;
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('grok-transport-test-');
    wires = [];
    wire = makeWire();
    store = SessionStore(sessionId: 'bao-id', cwd: _launch.cwd);
  });

  tearDown(() async {
    for (final item in wires) {
      item.close();
    }
    grokSpawnOverride = null;
    ClaudeEnvironment.use(null);
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a handle briefly.
    }
  });

  test(
    'discovers models from initialize alone and reports sign-in hints',
    () async {
      final models = await GrokTransport.discoverModels(wire);
      expect(wire.requests.map((m) => m['method']), ['initialize']);
      expect(wire.params('initialize')['protocolVersion'], 1);
      expect(wire.params('initialize')['clientCapabilities'], isEmpty);
      expect(models.map((m) => m.id), ['grok-4', 'grok-code']);
      expect(models.first.label, 'Grok 4');
      expect(models.first.contextWindow, 256000);
      expect(models.first.efforts, ['low', 'medium', 'high']);
      expect(models.last.contextWindow, 128000);
      expect(wire.closed, isFalse);
      wire.close();

      wire = makeWire()..initializeError = 'Not signed in. Run grok login.';
      await expectLater(
        GrokTransport.discoverModels(wire),
        throwsA(
          isA<ClaudeUnavailable>().having(
            (e) => e.message,
            'message',
            contains('grok login'),
          ),
        ),
      );
      await expectLater(
        GrokTransport.discoverModels(makeWire()..protocolVersion = 2),
        throwsA(
          isA<ClaudeUnavailable>().having(
            (e) => e.message,
            'message',
            contains('Unsupported Grok Build ACP version'),
          ),
        ),
      );
      expect(
        wire.requests.map((m) => m['method']),
        isNot(contains('session/new')),
      );
    },
  );

  test(
    'opens a session, advertises default approvals, and syncs model and effort',
    () async {
      final launch = const ClaudeLaunch(
        cwd: '/workspace',
        persist: false,
        model: 'grok-code',
        effort: 'high',
      );
      final transport = await GrokTransport.start(wire, launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      await pumpEventQueue();

      expect(wire.requests.map((m) => m['method']), [
        'initialize',
        'session/new',
        'session/set_model',
        'session/set_config_option',
      ]);
      expect(wire.params('initialize')['protocolVersion'], 1);
      expect(wire.params('initialize')['clientCapabilities'], isEmpty);
      expect(wire.params('session/new'), {
        'cwd': '/workspace',
        'mcpServers': [],
      });
      expect(wire.params('session/set_model'), {
        'sessionId': 'grok-id',
        'modelId': 'grok-code',
      });
      expect(wire.params('session/set_config_option'), {
        'sessionId': 'grok-id',
        'configId': 'reasoning_effort',
        'value': 'high',
      });
      expect(transport.models.map((m) => m.id), ['grok-4', 'grok-code']);
      expect(transport.models.first.contextWindow, 256000);
      expect(transport.models.first.efforts, ['low', 'medium', 'high']);
      expect(transport.models.last.efforts, ['low', 'high']);
      final init = seen.single;
      expect(init['subtype'], 'init');
      expect(init['permissionMode'], 'default');
      expect(init['model'], 'grok-code');
      expect(init['effort'], 'high');
      expect(init['mcp_servers'], isEmpty);

      transport.write(_control('get_settings'));
      await pumpEventQueue();
      final settings = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'get_settings',
      );
      expect(_map(_map(settings['response'])['response']), {
        'applied': {'model': 'grok-code', 'effort': 'high'},
      });
      transport.write(
        _control('set_permission_mode', {'mode': 'bypassPermissions'}),
      );
      await pumpEventQueue();
      final denied = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'set_permission_mode',
      );
      expect(_map(denied['response'])['subtype'], 'error');
      expect(
        _map(denied['response'])['error'],
        contains('default permission mode'),
      );
      expect(
        wire.requests.where(
          (m) => m['method'] == 'session/set_permission_mode',
        ),
        isEmpty,
      );
      transport.close();
      await transport.exited;
    },
  );

  test(
    'switches to a non-default model from config_option_update and model Ok, '
    'keeping each model own efforts',
    () async {
      final transport = await GrokTransport.start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      await pumpEventQueue();
      expect(transport.models.map((m) => m.efforts), [
        ['low', 'medium', 'high'],
        ['low', 'high'],
      ]);

      transport.write(_control('set_model', {'model': 'grok-code'}));
      await pumpEventQueue();
      final switched = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'set_model',
      );
      expect(_map(switched['response'])['subtype'], 'success');
      expect(_map(_map(switched['response'])['response']), {
        'model': 'grok-code',
      });
      expect(wire.model, 'grok-code');
      expect(transport.models.last.efforts, ['low', 'high']);

      transport.write(_control('get_settings'));
      await pumpEventQueue();
      final settings = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'get_settings',
      );
      expect(_map(_map(settings['response'])['response']), {
        'applied': {'model': 'grok-code', 'effort': 'low'},
      });

      transport.write(
        _control('apply_flag_settings', {
          'settings': {'effortLevel': 'medium'},
        }),
      );
      await pumpEventQueue();
      final rejected = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'apply_flag_settings',
      );
      expect(_map(rejected['response'])['subtype'], 'error');
      expect(
        _map(rejected['response'])['error'],
        contains('did not advertise reasoning effort "medium"'),
      );
      expect(
        wire.requests.where((m) => m['method'] == 'session/set_config_option'),
        isEmpty,
      );

      wire.modelFailure = 'model unavailable';
      transport.write(_control('set_model', {'model': 'grok-4'}));
      await pumpEventQueue();
      final failed = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'set_model',
      );
      expect(_map(failed['response'])['subtype'], 'error');
      expect(
        _map(failed['response'])['error'],
        contains('refused model "grok-4": model unavailable'),
      );
      expect(wire.model, 'grok-code');
      transport.write(_control('get_settings'));
      await pumpEventQueue();
      final afterFailure = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'get_settings',
      );
      expect(_map(_map(afterFailure['response'])['response']), {
        'applied': {'model': 'grok-code', 'effort': 'low'},
      });
      transport.close();
      await transport.exited;
    },
  );

  test(
    'waits for an in-flight effort change before starting a queued prompt',
    () async {
      final transport = await GrokTransport.start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      final gate = wire.configGate = Completer<void>();
      transport.write(
        _control('apply_flag_settings', {
          'settings': {'effortLevel': 'high'},
        }),
      );
      transport.write(_user);
      await pumpEventQueue();
      expect(
        wire.requests.map((m) => m['method']),
        isNot(contains('session/prompt')),
      );
      expect(
        wire.requests.map((m) => m['method']),
        contains('session/set_config_option'),
      );
      gate.complete();
      await pumpEventQueue();
      final methods = wire.requests.map((m) => m['method']).toList();
      expect(
        methods.indexOf('session/set_config_option'),
        lessThan(methods.indexOf('session/prompt')),
      );
      final applied = seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'apply_flag_settings',
      );
      expect(_map(applied['response'])['subtype'], 'success');
      expect(wire.effort, 'high');
      transport.close();
    },
  );

  test(
    'streams thinking, text, image blocks, and paired tool calls into jsonl',
    () async {
      final transport = await GrokTransport.start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write({
        'type': 'user',
        'uuid': 'user-1',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Hello'},
            {
              'type': 'image',
              'source': {
                'type': 'base64',
                'media_type': 'image/png',
                'data': 'AQID',
              },
            },
          ],
        },
      });
      final prompt = wire.params('session/prompt');
      expect(prompt['sessionId'], 'grok-id');
      final blocks = (prompt['prompt']! as List).cast<Map>();
      expect(blocks.last['type'], 'image');
      expect(blocks.last['mimeType'], 'image/png');
      expect(blocks.last['data'], 'AQID');
      expect(
        blocks.any(
          (b) => b['type'] == 'text' && '${b['text']}'.contains('Hello'),
        ),
        isTrue,
      );

      wire.chunk('agent_thought_chunk', 'thinking');
      wire.chunk('agent_message_chunk', 'hello');
      wire.update({
        'sessionUpdate': 'tool_call',
        'toolCallId': 'call-1',
        'kind': 'read',
        'title': 'Read file',
        'rawInput': {'path': 'file'},
      });
      wire.update({
        'sessionUpdate': 'tool_call_update',
        'toolCallId': 'call-1',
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
      expect(result['subtype'], 'success');
      expect(store.chain.first['uuid'], 'user-1');
      expect(store.chain.first['kernelId'], GrokEdition.kernelId);
      final assistant = store.chain[1];
      expect(assistant['kernelId'], GrokEdition.kernelId);
      expect(_content(assistant)['type'], 'text');
      final toolUseEntry = store.chain[2];
      final toolResultEntry = store.chain[3];
      final toolUse = _content(toolUseEntry);
      final toolResult = _content(toolResultEntry);
      expect(toolUse['type'], 'tool_use');
      expect(toolUse['name'], 'Read');
      expect(toolUse['id'], startsWith('toolu_grok_'));
      expect(toolResult['type'], 'tool_result');
      expect(toolResult['tool_use_id'], toolUse['id']);
      expect(toolResult['content'], 'tool output');
      expect(toolResultEntry['kernelId'], GrokEdition.kernelId);
      expect(
        store.extras.where((e) => e['type'] == GrokTransport.sessionNote),
        isEmpty,
      );

      transport.close();
      await transport.exited;
      await pumpEventQueue();
      expect(seen.last['type'], ClaudeExit.type);
    },
  );

  test('rejects images when the agent did not advertise them', () async {
    wire.images = false;
    final transport = await GrokTransport.start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write({
      'type': 'user',
      'uuid': 'user-1',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': 'image/png',
              'data': 'AQID',
            },
          },
        ],
      },
    });
    await pumpEventQueue();
    expect(
      wire.requests.where((m) => m['method'] == 'session/prompt'),
      isEmpty,
    );
    final result = seen.singleWhere((m) => m['type'] == 'result');
    expect(result['is_error'], true);
    expect(result['result'], contains('image'));
    transport.close();
  });

  test(
    'asks only through user interaction, allows once, and never grants always',
    () async {
      final transport = await GrokTransport.start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_user);
      wire.permission(41);
      await pumpEventQueue();
      final approval = seen.singleWhere((m) => m['type'] == 'control_request');
      expect(_map(approval['request'])['subtype'], 'can_use_tool');
      expect(_map(approval['request'])['tool_name'], 'GrokTool');
      expect(_map(approval['request'])['input'], {'path': 'file'});
      transport.write(_decision('wrong-id', 'allow'));
      expect(wire.reply(41), isNull);
      transport.write(_decision(approval['request_id'], 'allow'));
      await pumpEventQueue();
      expect(wire.outcome(41), {'outcome': 'selected', 'optionId': 'allow'});

      wire.permission(42, onlyAlways: true);
      wire.permission(43, session: 'another');
      wire.permission(44, allowAlways: true);
      await pumpEventQueue();
      expect(wire.outcome(42), {'outcome': 'selected', 'optionId': 'reject'});
      expect(wire.outcome(43), {'outcome': 'selected', 'optionId': 'reject'});
      final requests = seen
          .where((m) => m['type'] == 'control_request')
          .toList();
      expect(requests, hasLength(2));
      expect(_map(requests.last['request'])['tool_name'], 'GrokTool');
      transport.write(_decision(requests.last['request_id'], 'allow'));
      await pumpEventQueue();
      expect(wire.outcome(44), {'outcome': 'selected', 'optionId': 'allow'});
      expect(
        requests.where(
          (m) => ((m['request'] as Map)['input'] as Map)['path'] != 'file',
        ),
        isEmpty,
      );
      wire.agentRequest(45, 'fs/write_text_file', const {});
      await pumpEventQueue();
      expect((wire.reply(45)!['error']! as Map)['code'], -32601);
      transport.write(_decision(99, 'allow'));
      wire.finish();
      await pumpEventQueue();
      transport.close();
    },
  );

  test('interrupt cancels the ACP turn, dismisses approval, and keeps the session open', () async {
    final transport = await GrokTransport.start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    wire.permission(41);
    await pumpEventQueue();
    transport.write(_control('interrupt'));
    expect(wire.params('session/cancel'), {'sessionId': 'grok-id'});
    wire.finish(stopReason: 'cancelled');
    await pumpEventQueue();
    expect(wire.outcome(41), {'outcome': 'cancelled'});
    expect(seen.any((m) => m['type'] == 'control_cancel_request'), isTrue);
    final result = seen.singleWhere((m) => m['type'] == 'result');
    expect(result['subtype'], 'cancelled');
    expect(result['is_error'], false);
    expect(wire.closed, isFalse);
    transport.write(_user);
    wire.chunk('agent_message_chunk', 'again');
    wire.finish();
    await pumpEventQueue();
    expect(seen.where((m) => m['type'] == 'result'), hasLength(2));
    transport.close();
  });

  test('syncs after a rejected approval ends cancelled, so the next turn is incremental', () async {
    final sessionFile = p.join(root.path, 'cancelled.jsonl');
    final persisted = SessionStore(
      sessionId: 'bao-id',
      cwd: _launch.cwd,
      file: sessionFile,
    );
    persisted.append({
      'type': 'user',
      'uuid': 'claude-user-1',
      'kernelId': 'claude-code',
      'message': {'role': 'user', 'content': 'Earlier Claude question'},
    });
    persisted.append({
      'type': 'assistant',
      'uuid': 'claude-assistant-1',
      'kernelId': 'claude-code',
      'message': {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Earlier Claude answer'},
        ],
      },
    });
    final transport = await GrokTransport.start(
      wire,
      const ClaudeLaunch(cwd: '/workspace', persist: true, model: 'grok-4'),
      persisted,
    );
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    final firstPrompt = wire.params('session/prompt');
    final firstText = _promptText(firstPrompt);
    expect(firstText, contains('Earlier Claude question'));
    expect(firstText, contains('Earlier Claude answer'));
    expect(firstText, contains('<system-reminder>'));
    expect(firstText, contains('<instructions>'));
    expect(firstPrompt['prompt'], hasLength(3));

    wire.update({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'call',
      'kind': 'edit',
      'title': 'Write file',
      'rawInput': {'path': 'file'},
    });
    wire.permission(41);
    await pumpEventQueue();
    final approval = seen.singleWhere((m) => m['type'] == 'control_request');
    transport.write(_decision(approval['request_id'], 'reject'));
    await pumpEventQueue();
    expect(wire.outcome(41), {'outcome': 'selected', 'optionId': 'reject'});

    wire.finish(stopReason: 'cancelled');
    await pumpEventQueue();

    final result = seen.singleWhere((m) => m['type'] == 'result');
    expect(result['subtype'], 'cancelled');
    expect(result['is_error'], false);
    final balanced = _content(persisted.chain.last);
    expect(balanced['type'], 'tool_result');
    expect(balanced['is_error'], true);
    expect(balanced['content'], 'Cancelled.');
    final synced = persisted.leaf;
    expect(persisted.extras.last['type'], GrokTransport.sessionNote);
    expect(persisted.extras.last['kernelId'], GrokEdition.kernelId);
    expect(persisted.extras.last['grokSessionId'], 'grok-id');
    expect(persisted.extras.last['syncedUuid'], synced);
    expect(persisted.extras.last['handedOff'], greaterThan(0));

    transport.write({
      'type': 'user',
      'uuid': 'user-2',
      'message': {'role': 'user', 'content': 'Ordinary follow-up'},
    });
    final secondPrompt = wire.params('session/prompt');
    expect(secondPrompt['sessionId'], 'grok-id');
    expect(secondPrompt['prompt'], [
      {'type': 'text', 'text': 'Ordinary follow-up'},
    ]);
    final secondText = _promptText(secondPrompt);
    expect(secondText, isNot(contains('Earlier Claude question')));
    expect(secondText, isNot(contains('Earlier Claude answer')));
    expect(secondText, isNot(contains('<system-reminder>')));
    expect(secondText, isNot(contains('<instructions>')));
    expect(
      wire.requests.where((m) => m['method'] == 'session/new'),
      hasLength(1),
    );

    wire.finish();
    await pumpEventQueue();
    expect(persisted.extras.last['syncedUuid'], persisted.leaf);
    expect(persisted.extras.last['syncedUuid'], isNot(synced));
    transport.close();
    await transport.exited;
  });

  test('cleans up pending tools and errors when the process exits or a prompt fails', () async {
    final transport = await GrokTransport.start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    wire.update({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'call-open',
      'kind': 'execute',
      'title': 'Run command',
      'rawInput': {'command': 'echo hi'},
    });
    await pumpEventQueue();
    wire.finish(stopReason: 'refusal');
    await pumpEventQueue();
    final refusal = seen.singleWhere((m) => m['type'] == 'result');
    expect(refusal['is_error'], true);
    expect(refusal['result'], contains('refused'));
    expect(
      DateTime.parse('${refusal['prompt_at']}')
          .isBefore(DateTime.parse('${store.chain.first['timestamp']}')),
      isFalse,
    );
    final toolResult = _content(store.chain.last);
    expect(toolResult['type'], 'tool_result');
    expect(toolResult['is_error'], true);
    expect(toolResult['content'], 'No tool result was reported.');

    wire = makeWire()..failure = 'session/prompt';
    final failedStore = SessionStore(sessionId: 'failed', cwd: _launch.cwd);
    final failed = await GrokTransport.start(wire, _launch, failedStore);
    final failedSeen = <_Json>[];
    failed.messages.listen(failedSeen.add);
    failed.write(_user);
    await pumpEventQueue();
    final error = failedSeen.singleWhere((m) => m['type'] == 'result');
    expect(error['is_error'], true);
    expect(error['result'], contains('test RPC failure'));
    expect(
      DateTime.parse('${error['prompt_at']}')
          .isBefore(DateTime.parse('${failedStore.chain.first['timestamp']}')),
      isFalse,
    );
    failed.close();
    transport.close();
  });

  test('resumes with session/resume, avoids replay, and hands back only new Claude history', () async {
    final sessionFile = p.join(root.path, 'session.jsonl');
    final persisted = SessionStore(
      sessionId: 'bao-id',
      cwd: _launch.cwd,
      file: sessionFile,
    );
    persisted.append({
      'type': 'user',
      'uuid': 'claude-user-1',
      'kernelId': 'claude-code',
      'message': {'role': 'user', 'content': 'Claude asked first'},
    });
    persisted.append({
      'type': 'assistant',
      'uuid': 'claude-assistant-1',
      'kernelId': 'claude-code',
      'message': {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Claude answered first'},
          {
            'type': 'tool_use',
            'id': 'toolu_claude',
            'name': 'Bash',
            'input': {'command': 'echo old'},
          },
        ],
      },
    });
    persisted.append({
      'type': 'user',
      'uuid': 'claude-tool-result',
      'kernelId': 'claude-code',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_claude',
            'content': 'old tool output',
          },
        ],
      },
    });

    final transport = await GrokTransport.start(
      wire,
      const ClaudeLaunch(cwd: '/workspace', persist: true, model: 'grok-4'),
      persisted,
    );
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    final firstPrompt = wire.params('session/prompt');
    final firstText = _promptText(firstPrompt);
    expect(firstText, contains('Claude asked first'));
    expect(firstText, contains('Claude answered first'));
    expect(firstText, isNot(contains('old tool output')));
    expect(firstText, contains('<instructions>'));
    expect(firstText, contains('<system-reminder>'));
    final transcript = File(
      p.join(root.path, 'grok-handoff', 'bao-id', 'handoff-1.md'),
    );
    expect(transcript.existsSync(), isTrue);
    expect(transcript.readAsStringSync(), contains('Claude asked first'));
    expect(transcript.readAsStringSync(), contains('old tool output'));
    expect(
      persisted.chain.where(
        (e) => e['type'] == 'user' && e['uuid'] == 'user-1',
      ),
      hasLength(1),
    );
    wire.chunk('agent_message_chunk', 'Grok answered');
    wire.finish();
    await pumpEventQueue();
    expect(persisted.extras.last['syncedUuid'], persisted.leaf);
    final synced = persisted.extras.last['syncedUuid'] as String;
    expect(
      persisted.extras.where((e) => e['type'] == GrokTransport.sessionNote),
      isNotEmpty,
    );
    expect(
      persisted.chain.where((e) => e['type'] == GrokTransport.sessionNote),
      isEmpty,
    );
    expect(
      persisted.chain.where((e) => e['uuid'] == 'user-1').single['kernelId'],
      GrokEdition.kernelId,
    );
    transport.close();
    await transport.exited;

    // Claude uses the same transcript while Grok is away.
    persisted.append({
      'type': 'user',
      'uuid': 'claude-user-2',
      'kernelId': 'claude-code',
      'message': {'role': 'user', 'content': 'Claude after Grok'},
    });
    persisted.append({
      'type': 'assistant',
      'uuid': 'claude-assistant-2',
      'kernelId': 'claude-code',
      'message': {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Claude second answer'},
        ],
      },
    });

    final resumedWire = makeWire();
    final resumed = await GrokTransport.start(
      resumedWire,
      const ClaudeLaunch(cwd: '/workspace', persist: true, model: 'grok-4'),
      persisted,
      resume: 'grok-id',
    );
    final resumedSeen = <_Json>[];
    resumed.messages.listen(resumedSeen.add);
    await pumpEventQueue();
    expect(resumedWire.requests.map((m) => m['method']), [
      'initialize',
      'session/resume',
    ]);
    expect(
      resumedWire.requests.where((m) => m['method'] == 'session/load'),
      isEmpty,
    );
    expect(resumedWire.params('session/resume')['sessionId'], 'grok-id');
    expect(resumedSeen.map((m) => m['subtype']), ['init']);
    // Replayed history before a live turn must not be injected.
    resumedWire.chunk('agent_message_chunk', 'replayed history');
    await pumpEventQueue();
    expect(
      persisted.chain.where((e) => jsonEncode(e).contains('replayed history')),
      isEmpty,
    );
    resumed.write({
      'type': 'user',
      'uuid': 'user-2',
      'message': {'role': 'user', 'content': 'Continue'},
    });
    final secondText = _promptText(resumedWire.params('session/prompt'));
    expect(secondText, contains('Claude after Grok'));
    expect(secondText, contains('Claude second answer'));
    expect(secondText, isNot(contains('Claude asked first')));
    expect(secondText, isNot(contains('<instructions>')));
    expect(
      File(p.join(root.path, 'grok-handoff', 'bao-id', 'handoff-2.md'))
          .readAsStringSync(),
      contains('Claude after Grok'),
    );
    resumedWire.finish();
    await pumpEventQueue();
    expect(persisted.extras.last['syncedUuid'], isNot(synced));
    expect(persisted.chain.where((e) => e['uuid'] == 'user-1'), hasLength(1));
    expect(persisted.chain.where((e) => e['uuid'] == 'user-2'), hasLength(1));
    resumed.close();
    await resumed.exited;
  });

  test(
    'resume falls back to a new session with the full history, not silence',
    () async {
      final sessionFile = p.join(root.path, 'fallback.jsonl');
      final persisted = SessionStore(
        sessionId: 'bao-id',
        cwd: _launch.cwd,
        file: sessionFile,
      );
      persisted.append({
        'type': 'user',
        'uuid': 'old-user',
        'message': {'role': 'user', 'content': 'Very old question'},
      });
      persisted.append({
        'type': 'assistant',
        'uuid': 'old-assistant',
        'message': {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'Very old answer'},
          ],
        },
      });
      persisted.note({
        'type': GrokTransport.sessionNote,
        'kernelId': GrokEdition.kernelId,
        'grokSessionId': 'grok-id',
        'syncedUuid': 'old-assistant',
      });
      wire.resumeFailure = 'session not found';
      final transport = await GrokTransport.start(
        wire,
        const ClaudeLaunch(cwd: '/workspace', persist: true, model: 'grok-4'),
        persisted,
        resume: 'grok-id',
      );
      expect(wire.requests.map((m) => m['method']), [
        'initialize',
        'session/resume',
        'session/new',
      ]);
      transport.write({
        'type': 'user',
        'uuid': 'new-user',
        'message': {'role': 'user', 'content': 'Continue after loss'},
      });
      final promptText = _promptText(wire.params('session/prompt'));
      expect(promptText, contains('Very old question'));
      expect(promptText, contains('Very old answer'));
      expect(promptText, contains('<instructions>'));
      wire.finish();
      await pumpEventQueue();
      expect(persisted.extras.last['grokSessionId'], 'grok-id');
      transport.close();
      await transport.exited;
    },
  );

  test('opens a new session instead of resuming when the sync point left the '
      'active branch', () async {
    final sessionFile = p.join(root.path, 'rewound.jsonl');
    final persisted = SessionStore(
      sessionId: 'bao-id',
      cwd: _launch.cwd,
      file: sessionFile,
    );
    persisted.append({
      'type': 'user',
      'uuid': 'kept-user',
      'kernelId': 'claude-code',
      'message': {'role': 'user', 'content': 'Kept branch question'},
    });
    persisted.append({
      'type': 'assistant',
      'uuid': 'kept-assistant',
      'kernelId': 'claude-code',
      'message': {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Kept branch answer'},
        ],
      },
    });
    persisted.append({
      'type': 'user',
      'uuid': 'rewound-user',
      'kernelId': GrokEdition.kernelId,
      'message': {'role': 'user', 'content': 'Abandoned branch question'},
    });
    persisted.append({
      'type': 'assistant',
      'uuid': 'rewound-assistant',
      'kernelId': GrokEdition.kernelId,
      'message': {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Abandoned branch answer'},
        ],
      },
    });
    persisted.note({
      'type': GrokTransport.sessionNote,
      'kernelId': GrokEdition.kernelId,
      'grokSessionId': 'grok-id',
      'syncedUuid': 'rewound-assistant',
      'handedOff': 999,
    });
    expect(persisted.rewindTo('rewound-user'), isTrue);
    expect(persisted.contains('rewound-assistant'), isTrue);
    persisted.append({
      'type': 'user',
      'uuid': 'new-user',
      'kernelId': 'claude-code',
      'message': {'role': 'user', 'content': 'New branch question'},
    });
    persisted.append({
      'type': 'assistant',
      'uuid': 'new-assistant',
      'kernelId': 'claude-code',
      'message': {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'New branch answer'},
        ],
      },
    });

    final transport = await GrokTransport.start(
      wire,
      const ClaudeLaunch(cwd: '/workspace', persist: true, model: 'grok-4'),
      persisted,
      resume: 'grok-id',
    );
    expect(wire.requests.map((m) => m['method']), [
      'initialize',
      'session/new',
    ]);
    transport.write(_user);
    final promptText = _promptText(wire.params('session/prompt'));
    expect(promptText, contains('Kept branch question'));
    expect(promptText, contains('Kept branch answer'));
    expect(promptText, contains('New branch question'));
    expect(promptText, contains('New branch answer'));
    expect(promptText, isNot(contains('Abandoned branch')));
    wire.finish();
    await pumpEventQueue();
    expect(persisted.extras.last['grokSessionId'], 'grok-id');
    expect(persisted.extras.last['syncedUuid'], persisted.leaf);
    expect(persisted.extras.last['syncedUuid'], isNot('rewound-assistant'));
    transport.close();
    await transport.exited;
  });

  test(
    'keeps handoff transcripts under a controlled local session directory',
    () async {
      final sessionFile = p.join(root.path, 'escape.jsonl');
      final persisted = SessionStore(
        sessionId: 'bao-id',
        cwd: _launch.cwd,
        file: sessionFile,
      );
      persisted.append({
        'type': 'user',
        'uuid': 'old-user',
        'message': {'role': 'user', 'content': 'History to hand off'},
      });
      wire.sessionId = '../../grok-escape-outside';
      final transport = await GrokTransport.start(
        wire,
        const ClaudeLaunch(cwd: '/workspace', persist: true, model: 'grok-4'),
        persisted,
      );
      transport.write(_user);
      final expected = File(
        p.join(root.path, 'grok-handoff', 'bao-id', 'handoff-1.md'),
      );
      expect(expected.existsSync(), isTrue);
      expect(expected.readAsStringSync(), contains('History to hand off'));
      final outside = p.normalize(
        p.join(root.path, 'grok-handoff', '..', '..', 'grok-escape-outside'),
      );
      expect(Directory(outside).existsSync(), isFalse);
      transport.close();
      await transport.exited;
    },
  );

  test('refuses to resume when neither session/resume nor session/load is advertised', () async {
    wire.advertiseResume = false;
    wire.advertiseLoad = false;
    await expectLater(
      GrokTransport.start(wire, _launch, store, resume: 'grok-id'),
      throwsA(
        isA<ClaudeUnavailable>().having(
          (e) => e.message,
          'message',
          contains('does not advertise'),
        ),
      ),
    );
    expect(wire.requests.map((m) => m['method']), ['initialize']);
    expect(wire.closed, isTrue);
    expect(store.chain, isEmpty);
  });

  test('saved Grok sessions are separated from other kernel markers', () {
    store.note({
      'type': GrokTransport.sessionNote,
      'kernelId': 'agy',
      'grokSessionId': 'other',
    });
    expect(GrokTransport.savedSessionId(store), isNull);
    store.note({
      'type': GrokTransport.sessionNote,
      'kernelId': GrokEdition.kernelId,
      'grokSessionId': 'grok-id',
    });
    expect(GrokTransport.savedSessionId(store), 'grok-id');
    store.note({
      'type': GrokTransport.sessionNote,
      'kernelId': 'claude-code',
      'grokSessionId': 'wrong',
    });
    expect(GrokTransport.savedSessionId(store), isNull);
    store.note({
      'type': GrokTransport.sessionNote,
      'kernelId': GrokEdition.kernelId,
      'grokSessionId': 'grok-id',
    });
    expect(GrokTransport.savedSessionId(store), 'grok-id');
  });

  test('launch copies preserve the Grok flag', () {
    const launch = ClaudeLaunch(
      cwd: '/p',
      grok: true,
      agy: false,
      qoder: null,
      persist: true,
    );
    expect(launch.grok, isTrue);
    expect(launch.copyWith(cwd: '/q').grok, isTrue);
    expect(launch.copyWith(env: const {}).grok, isTrue);
    expect(GrokEdition.arguments, [
      '--permission-mode',
      'default',
      'agent',
      '--no-leader',
      'stdio',
    ]);
    expect(GrokEdition.executables(windows: true), ['grok.exe', 'grok.cmd']);
    expect(GrokEdition.executables(windows: false), ['grok']);
  });

  test(
    'listGrokModels uses an empty scratch directory and only initialize',
    () async {
      final env = {
        'HOME': root.path,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        ClaudeEnvironment.dataPathVariable: p.join(root.path, 'config'),
      };
      ClaudeEnvironment.use(env);
      String? scratch;
      var existed = false;
      var spawnCount = 0;
      final fake = makeWire();
      grokSpawnOverride = (cwd, environment) async {
        spawnCount++;
        scratch = cwd;
        existed = Directory(cwd).existsSync();
        expect(environment['HOME'], root.path);
        return fake;
      };
      final models = await listGrokModels();
      expect(models.map((m) => m.id), ['grok-4', 'grok-code']);
      expect(spawnCount, 1);
      expect(existed, isTrue);
      expect(p.basename(scratch!), startsWith('baocode-grok-'));
      expect(Directory(scratch!).existsSync(), isFalse);
      expect(fake.requests.map((m) => m['method']), ['initialize']);
      expect(fake.closed, isTrue);
    },
  );

  test(
    'timeGrokAnswer streams an answer with no tools and rejects permissions',
    () async {
      final env = {
        'HOME': root.path,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        ClaudeEnvironment.dataPathVariable: p.join(root.path, 'config'),
      };
      ClaudeEnvironment.use(env);
      final fake = makeWire();
      String? scratch;
      grokSpawnOverride = (cwd, environment) async {
        scratch = cwd;
        return fake;
      };
      Object? permissionReply;
      fake.promptHandler = (agent, params) async {
        expect(params['sessionId'], 'grok-id');
        expect(params['prompt'], isNotEmpty);
        permissionReply = await agent.askClient('session/request_permission', {
          'sessionId': 'grok-id',
          'toolCall': {
            'toolCallId': 'call',
            'title': 'Read file',
            'rawInput': {'path': 'file'},
          },
          'options': [
            {'kind': 'allow_once', 'optionId': 'allow'},
            {'kind': 'reject_once', 'optionId': 'reject'},
          ],
        });
        agent.chunk('agent_message_chunk', '1 2 3 ');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        agent.chunk('agent_message_chunk', '4 5');
        return {'stopReason': 'end_turn'};
      };
      final previousProviders = ModelProviders.current;
      ModelProviders.current = ModelProviders.memory(
        providers: const [
          ModelProvider(
            id: 'grok',
            name: 'grok',
            protocol: ProviderProtocol.grok,
            models: [ProviderModel(id: 'grok-4')],
          ),
        ],
      );
      addTearDown(() => ModelProviders.current = previousProviders);
      final answer = await timeClaudeAnswer(
        'Do exactly as asked.',
        'Output 1 2 3 4 5',
        model: modelRef('grok', 'grok-4'),
      );
      expect(answer.text, '1 2 3 4 5');
      expect(answer.lastText >= answer.firstText, isTrue);
      expect(fake.params('initialize')['protocolVersion'], 1);
      expect(fake.params('session/new'), {'cwd': scratch, 'mcpServers': []});
      expect(
        fake.requests.where((m) => m['method'] == 'set_permission_mode'),
        isEmpty,
      );
      expect(permissionReply, {
        'outcome': {'outcome': 'selected', 'optionId': 'reject'},
      });
      expect(
        fake.requests.where((m) => m['method'] == 'session/prompt'),
        hasLength(1),
      );
      expect(fake.closed, isTrue);
      expect(Directory(scratch!).existsSync(), isFalse);
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'timeGrokAnswer cancellation sends session/cancel, closes, and cleans up',
    () async {
      final env = {
        'HOME': root.path,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        ClaudeEnvironment.dataPathVariable: p.join(root.path, 'config'),
      };
      ClaudeEnvironment.use(env);
      final promptEntered = Completer<void>();
      final never = Completer<Object?>();
      final fake = makeWire();
      String? scratch;
      grokSpawnOverride = (cwd, environment) async {
        scratch = cwd;
        return fake;
      };
      fake.promptHandler = (agent, params) {
        promptEntered.complete();
        return never.future;
      };
      final cancel = Completer<void>();
      final running = timeGrokAnswer(
        '',
        'hi',
        model: 'grok-4',
        cancel: cancel.future,
      );
      await promptEntered.future;
      cancel.complete();
      await expectLater(running, throwsA(isA<ClaudeHaikuCancelled>()));
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fake.requests.any((m) => m['method'] == 'session/cancel'), isTrue);
      expect(fake.closed, isTrue);
      expect(Directory(scratch!).existsSync(), isFalse);
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  group('reported usage', () {
    test('splits cached input and converts cost ticks to USD', () {
      final report = readGrokUsage({
        '_meta': {
          'totalTokens': 19026,
          'modelId': 'grok-4.7-build-fast',
          'usage': {
            'inputTokens': 19000,
            'outputTokens': 19,
            'cachedReadTokens': 18304,
            'cacheCreationTokens': 0,
            'reasoningTokens': 18,
            'costUsdTicks': 72474400,
          },
        },
      });
      expect(report.usage, {
        'input_tokens': 696,
        'output_tokens': 19,
        'cache_read_input_tokens': 18304,
        'cache_creation_input_tokens': 0,
        'reasoning_tokens': 18,
      });
      expect(report.model, 'grok-4.7-build-fast');
      expect(report.contextTokens, 19026);
      expect(report.costUsd, closeTo(0.00724744, 1e-15));
    });

    test('treats missing, negative and non-finite figures as unknown', () {
      final missing = readGrokUsage({'stopReason': 'end_turn'});
      expect(missing.usage, isNull);
      expect(missing.model, isNull);
      expect(missing.contextTokens, isNull);
      expect(missing.costUsd, isNull);

      final cleaned = readGrokUsage({
        '_meta': {
          'totalTokens': -1,
          'modelId': '  ',
          'usage': {
            'inputTokens': 100,
            'outputTokens': 8,
            'cachedReadTokens': 90,
            'cacheCreationTokens': 20,
            'reasoningTokens': -1,
            'costUsdTicks': -5,
          },
        },
      });
      expect(cleaned.usage, {
        'input_tokens': 100,
        'output_tokens': 8,
        'cache_read_input_tokens': 0,
        'cache_creation_input_tokens': 0,
      });
      expect(cleaned.model, isNull);
      expect(cleaned.contextTokens, isNull);
      expect(cleaned.costUsd, isNull);

      for (final usage in <_Json>[
        const {'inputTokens': 10},
        const {'outputTokens': 1},
        const {'inputTokens': -1, 'outputTokens': 1},
        {'inputTokens': double.nan, 'outputTokens': 1},
        {'inputTokens': 10, 'outputTokens': double.infinity},
      ]) {
        expect(
          readGrokUsage({
            '_meta': {'usage': usage},
          }).usage,
          isNull,
        );
      }
      for (final ticks in <Object?>[
        -1,
        double.nan,
        double.infinity,
        'bad',
        null,
      ]) {
        final parsed = readGrokUsage({
          '_meta': {
            'usage': {'costUsdTicks': ticks},
          },
        });
        expect(parsed.usage, isNull);
        expect(parsed.costUsd, isNull);
      }
    });

    test('treats absent cache counts as zero and rejects invalid ones', () {
      final absent = readGrokUsage({
        '_meta': {
          'usage': {'inputTokens': 100, 'outputTokens': 5},
        },
      });
      expect(absent.usage, {
        'input_tokens': 100,
        'output_tokens': 5,
        'cache_read_input_tokens': 0,
        'cache_creation_input_tokens': 0,
      });

      final readOnly = readGrokUsage({
        '_meta': {
          'usage': {
            'inputTokens': 100,
            'outputTokens': 5,
            'cachedReadTokens': 30,
          },
        },
      });
      expect(readOnly.usage, {
        'input_tokens': 70,
        'output_tokens': 5,
        'cache_read_input_tokens': 30,
        'cache_creation_input_tokens': 0,
      });

      final writeOnly = readGrokUsage({
        '_meta': {
          'usage': {
            'inputTokens': 100,
            'outputTokens': 5,
            'cacheCreationTokens': 20,
          },
        },
      });
      expect(writeOnly.usage, {
        'input_tokens': 80,
        'output_tokens': 5,
        'cache_read_input_tokens': 0,
        'cache_creation_input_tokens': 20,
      });

      for (final caches in <_Json>[
        {'cachedReadTokens': -1},
        {'cachedReadTokens': double.nan},
        {'cachedReadTokens': double.infinity},
        {'cachedReadTokens': 'bad'},
        {'cachedReadTokens': null},
        {'cacheCreationTokens': -1},
        {'cacheCreationTokens': double.nan},
        {'cacheCreationTokens': double.infinity},
        {'cacheCreationTokens': 'bad'},
        {'cacheCreationTokens': null},
      ]) {
        expect(
          readGrokUsage({
            '_meta': {
              'usage': {'inputTokens': 10, 'outputTokens': 2, ...caches},
            },
          }).usage,
          isNull,
        );
      }
    });
  });

  test('reports turn usage, actual USD, model and context without assistant '
      'zeros', () async {
    final transport = await GrokTransport.start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    wire.chunk('agent_message_chunk', 'hello');
    wire.finish(
      meta: {
        'totalTokens': 19026,
        'modelId': 'grok-4.7-build-fast',
        'usage': {
          'inputTokens': 19000,
          'outputTokens': 19,
          'cachedReadTokens': 18304,
          'cacheCreationTokens': 0,
          'reasoningTokens': 18,
          'costUsdTicks': 72474400,
        },
      },
    );
    await pumpEventQueue();

    final assistants = seen.where((m) => m['type'] == 'assistant').toList();
    expect(assistants, isNotEmpty);
    expect(_map(assistants.single['message']).containsKey('usage'), isFalse);
    final stored = store.chain.singleWhere((e) => e['type'] == 'assistant');
    expect(_map(stored['message']).containsKey('usage'), isFalse);
    final result = seen.singleWhere((m) => m['type'] == 'result');
    expect(result['subtype'], 'success');
    expect(result['usage'], {
      'input_tokens': 696,
      'output_tokens': 19,
      'cache_read_input_tokens': 18304,
      'cache_creation_input_tokens': 0,
      'reasoning_tokens': 18,
    });
    expect(result['model'], 'grok-4.7-build-fast');
    expect(result['grokCostUsd'], closeTo(0.00724744, 1e-15));
    expect(result.containsKey('total_cost_usd'), isFalse);
    expect(
      DateTime.parse('${result['prompt_at']}')
          .isBefore(DateTime.parse('${store.chain.first['timestamp']}')),
      isFalse,
    );

    transport.write(_control('get_context_usage'));
    await pumpEventQueue();
    final reply = seen.lastWhere(
      (m) =>
          m['type'] == 'control_response' &&
          _map(m['response'])['request_id'] == 'get_context_usage',
    );
    final payload = _map(reply['response']);
    expect(payload['subtype'], 'success');
    expect(_map(payload['response']), {
      'totalTokens': 19026,
      'maxTokens': 256000,
      'rawMaxTokens': 256000,
      'percentage': 7,
      'categories': [
        {'name': 'Messages', 'tokens': 19026, 'kind': 'used'},
        {'name': 'Free space', 'tokens': 236974, 'kind': 'free'},
      ],
      'isAutoCompactEnabled': false,
    });

    transport.write(_control('set_model', {'model': 'grok-code'}));
    await pumpEventQueue();
    transport.write(_control('get_context_usage'));
    await pumpEventQueue();
    final switched = seen.lastWhere(
      (m) =>
          m['type'] == 'control_response' &&
          _map(m['response'])['request_id'] == 'get_context_usage',
    );
    final switchedResponse = _map(_map(switched['response'])['response']);
    expect(switchedResponse['maxTokens'], 128000);
    expect(switchedResponse['rawMaxTokens'], 128000);
    expect(switchedResponse['percentage'], 15);
    expect((switchedResponse['categories']! as List).last, {
      'name': 'Free space',
      'tokens': 128000 - 19026,
      'kind': 'free',
    });
    transport.close();
    await transport.exited;
  });

  test('keeps context usage unsupported before the first reported usage, '
      'including after resume', () async {
    final transport = await GrokTransport.start(
      wire,
      _launch,
      store,
      resume: 'grok-id',
    );
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    await pumpEventQueue();
    transport.write(_control('get_context_usage'));
    await pumpEventQueue();
    final before = _map(
      seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'get_context_usage',
      )['response'],
    );
    expect(before['subtype'], 'error');
    expect(
      before['error'],
      contains('Not supported by Grok Build ACP: get_context_usage.'),
    );

    transport.write(_user);
    wire.finish(
      meta: {
        'totalTokens': 321,
        'usage': {
          'inputTokens': 100,
          'outputTokens': 5,
          'cachedReadTokens': 20,
          'cacheCreationTokens': 0,
        },
      },
    );
    await pumpEventQueue();
    transport.write(_control('get_context_usage'));
    await pumpEventQueue();
    final after = _map(
      seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'get_context_usage',
      )['response'],
    );
    expect(after['subtype'], 'success');
    final usage = _map(after['response']);
    expect(usage['totalTokens'], 321);
    expect(usage['maxTokens'], 256000);
    expect(usage['rawMaxTokens'], 256000);
    transport.close();
    await transport.exited;
  });

  test('reports each turn\'s own cost without accumulating totals', () async {
    final transport = await GrokTransport.start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    _Json user(String uuid) => {
      'type': 'user',
      'uuid': uuid,
      'message': {'role': 'user', 'content': 'Hello $uuid'},
    };
    const usage = {
      'inputTokens': 10,
      'outputTokens': 2,
      'cachedReadTokens': 4,
      'cacheCreationTokens': 0,
    };
    _Json lastResult() => seen.lastWhere((m) => m['type'] == 'result');

    transport.write(user('user-1'));
    wire.finish(
      meta: {
        'usage': {...usage, 'costUsdTicks': 72474400},
      },
    );
    await pumpEventQueue();
    expect(lastResult()['grokCostUsd'], closeTo(0.00724744, 1e-15));
    expect(lastResult().containsKey('total_cost_usd'), isFalse);

    transport.write(user('user-2'));
    wire.finish(
      meta: {
        'usage': {...usage, 'costUsdTicks': 5000000000},
      },
    );
    await pumpEventQueue();
    expect(lastResult()['grokCostUsd'], closeTo(0.5, 1e-15));
    expect(lastResult().containsKey('total_cost_usd'), isFalse);

    transport.write(user('user-3'));
    wire.finish(
      meta: {
        'usage': {...usage, 'costUsdTicks': -1},
      },
    );
    await pumpEventQueue();
    expect(lastResult()['usage'], isNotNull);
    expect(lastResult().containsKey('grokCostUsd'), isFalse);

    transport.write(user('user-4'));
    wire.finish(
      meta: {
        'usage': {...usage, 'costUsdTicks': 100000000},
      },
    );
    await pumpEventQueue();
    expect(lastResult()['grokCostUsd'], closeTo(0.01, 1e-15));
    transport.close();
    await transport.exited;
  });

  test('cancelled prompts still report usage, cost and context', () async {
    final transport = await GrokTransport.start(wire, _launch, store);
    final seen = <_Json>[];
    transport.messages.listen(seen.add);
    transport.write(_user);
    wire.chunk('agent_message_chunk', 'partial');
    wire.finish(
      stopReason: 'cancelled',
      meta: {
        'totalTokens': 555,
        'modelId': 'grok-4.7-build-fast',
        'usage': {
          'inputTokens': 100,
          'outputTokens': 5,
          'cachedReadTokens': 40,
          'cacheCreationTokens': 10,
          'reasoningTokens': 2,
          'costUsdTicks': 250000000,
        },
      },
    );
    await pumpEventQueue();
    final result = seen.singleWhere((m) => m['type'] == 'result');
    expect(result['subtype'], 'cancelled');
    expect(result['is_error'], isFalse);
    expect(result['usage'], {
      'input_tokens': 50,
      'output_tokens': 5,
      'cache_read_input_tokens': 40,
      'cache_creation_input_tokens': 10,
      'reasoning_tokens': 2,
    });
    expect(result['model'], 'grok-4.7-build-fast');
    expect(result['grokCostUsd'], closeTo(0.025, 1e-15));
    expect(result.containsKey('total_cost_usd'), isFalse);
    expect(
      DateTime.parse('${result['prompt_at']}')
          .isBefore(DateTime.parse('${store.chain.first['timestamp']}')),
      isFalse,
    );

    transport.write(_control('get_context_usage'));
    await pumpEventQueue();
    final reply = _map(
      seen.lastWhere(
        (m) =>
            m['type'] == 'control_response' &&
            _map(m['response'])['request_id'] == 'get_context_usage',
      )['response'],
    );
    expect(_map(reply['response'])['totalTokens'], 555);
    transport.close();
    await transport.exited;
  });

  test(
    'malformed or missing usage leaves results without fake zeros or cost',
    () async {
      final transport = await GrokTransport.start(wire, _launch, store);
      final seen = <_Json>[];
      transport.messages.listen(seen.add);
      transport.write(_user);
      wire.chunk('agent_message_chunk', 'hello');
      wire.finish(
        meta: {
          'totalTokens': -1,
          'modelId': '',
          'usage': {
            'inputTokens': -5,
            'outputTokens': 7,
            'cachedReadTokens': 0,
            'cacheCreationTokens': 0,
          },
          'costUsdTicks': double.nan,
        },
      );
      await pumpEventQueue();
      final malformed = seen.singleWhere((m) => m['type'] == 'result');
      expect(malformed['subtype'], 'success');
      expect(malformed.containsKey('usage'), isFalse);
      expect(malformed.containsKey('grokCostUsd'), isFalse);
      expect(malformed.containsKey('total_cost_usd'), isFalse);
      expect(malformed['model'], 'grok-4');

      transport.write(_control('get_context_usage'));
      await pumpEventQueue();
      final reply = _map(
        seen.lastWhere(
          (m) =>
              m['type'] == 'control_response' &&
              _map(m['response'])['request_id'] == 'get_context_usage',
        )['response'],
      );
      expect(reply['subtype'], 'error');
      expect(
        reply['error'],
        contains('Not supported by Grok Build ACP: get_context_usage.'),
      );

      transport.write({
        'type': 'user',
        'uuid': 'user-2',
        'message': {'role': 'user', 'content': 'No meta'},
      });
      wire.finish();
      await pumpEventQueue();
      final missing = seen.where((m) => m['type'] == 'result').last;
      expect(missing.containsKey('usage'), isFalse);
      expect(missing.containsKey('grokCostUsd'), isFalse);
      expect(missing.containsKey('total_cost_usd'), isFalse);
      expect(missing['model'], 'grok-4');
      transport.close();
      await transport.exited;
    },
  );

  test('startGrok guards missing resume files, persists sessions, and resumes by marker', () async {
    final workspace = Directory(p.join(root.path, 'work'))..createSync();
    final env = {
      'HOME': root.path,
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      ClaudeEnvironment.dataPathVariable: p.join(root.path, 'config'),
    };
    ClaudeEnvironment.use(env);
    var spawned = 0;
    grokSpawnOverride = (cwd, environment) async {
      spawned++;
      expect(cwd, p.normalize(p.absolute(workspace.path)));
      return makeWire();
    };
    await expectLater(
      startGrok(
        ClaudeLaunch(
          cwd: workspace.path,
          persist: true,
          resume: 'valid-id',
          model: 'grok-4',
        ),
      ),
      throwsA(
        isA<ClaudeUnavailable>().having(
          (e) => e.message,
          'message',
          contains('no local history file'),
        ),
      ),
    );
    expect(spawned, 0);

    final firstWire = makeWire();
    grokSpawnOverride = (cwd, environment) async => firstWire;
    final first = await startGrok(
      ClaudeLaunch(cwd: workspace.path, persist: true, model: 'grok-4'),
    );
    first.write(_user);
    await pumpEventQueue();
    firstWire.finish();
    await pumpEventQueue();
    first.close();
    await first.exited;

    final files = Directory(p.join(root.path, 'config'))
        .listSync(recursive: true)
        .whereType<File>()
        .toList();
    final sessionFiles = files.where(
      (file) =>
          file.path.endsWith('.jsonl') &&
          file.readAsStringSync().contains(GrokEdition.kernelId),
    );
    expect(sessionFiles, isNotEmpty);
    final saved = sessionFiles.first;
    final id = p.basenameWithoutExtension(saved.path);
    expect(saved.readAsStringSync(), contains(GrokTransport.sessionNote));

    final resumeWire = makeWire();
    grokSpawnOverride = (cwd, environment) async => resumeWire;
    final resumed = await startGrok(
      ClaudeLaunch(
        cwd: workspace.path,
        persist: true,
        resume: id,
        model: 'grok-4',
      ),
    );
    expect(resumeWire.requests.map((m) => m['method']), [
      'initialize',
      'session/resume',
    ]);
    expect(resumeWire.params('session/resume')['sessionId'], 'grok-id');
    resumed.close();
    await resumed.exited;
  }, timeout: const Timeout(Duration(minutes: 1)));

  test(
    'startGrok opens session/new and hands off existing non-Grok history',
    () async {
      final workspace = Directory(p.join(root.path, 'work'))..createSync();
      final env = {
        'HOME': root.path,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        ClaudeEnvironment.dataPathVariable: p.join(root.path, 'config'),
      };
      ClaudeEnvironment.use(env);
      final cwd = p.normalize(p.absolute(workspace.path));
      final paths = AgentPaths.from({
        ...env,
        ...ClaudeEnvironment.stateDirectory(env),
      });
      final historyFile = paths.sessionFile(cwd, 'claude-history');
      final history = SessionStore(
        sessionId: 'claude-history',
        cwd: cwd,
        file: historyFile,
      );
      history.append({
        'type': 'user',
        'uuid': 'claude-user-1',
        'kernelId': 'claude-code',
        'message': {'role': 'user', 'content': 'Claude asked before switch'},
      });
      history.append({
        'type': 'assistant',
        'uuid': 'claude-assistant-1',
        'kernelId': 'claude-code',
        'message': {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'Claude answered before switch'},
          ],
        },
      });
      final historyWire = makeWire();
      var spawned = 0;
      grokSpawnOverride = (dir, environment) async {
        spawned++;
        expect(dir, cwd);
        return historyWire;
      };
      final switched = await startGrok(
        ClaudeLaunch(
          cwd: workspace.path,
          persist: true,
          resume: 'claude-history',
          model: 'grok-4',
        ),
      );
      expect(spawned, 1);
      expect(historyWire.requests.map((m) => m['method']), [
        'initialize',
        'session/new',
      ]);
      final seen = <_Json>[];
      switched.messages.listen(seen.add);
      switched.write(_user);
      final promptText = _promptText(historyWire.params('session/prompt'));
      expect(promptText, contains('Claude asked before switch'));
      expect(promptText, contains('Claude answered before switch'));
      expect(promptText, contains('<instructions>'));
      historyWire.chunk('agent_message_chunk', 'Grok took over');
      historyWire.finish();
      await pumpEventQueue();
      final saved = File(historyFile).readAsStringSync();
      expect(saved, contains(GrokTransport.sessionNote));
      expect(saved, contains('Grok took over'));
      expect(saved, contains('Claude asked before switch'));
      expect(
        seen.singleWhere((m) => m['type'] == 'result')['subtype'],
        'success',
      );
      switched.close();
      await switched.exited;
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}

class _GrokWire implements AcpTransport {
  final _fromAgent = StreamController<_Json>();
  final _exited = Completer<AcpExit>();
  final written = <_Json>[];
  final Map<int, Completer<Object?>> _clientReplies = {};
  int _nextClientId = 500;
  int _lastPromptId = 0;
  var newSessionCount = 0;

  bool images = true;
  bool advertiseResume = true;
  bool advertiseLoad = true;
  int protocolVersion = 1;
  String? initializeError;
  String sessionId = 'grok-id';
  String model = 'grok-4';
  String effort = 'medium';
  String? failure;
  String? failureMessage = 'test RPC failure';
  String? resumeFailure;
  String? modelFailure;
  Completer<void>? configGate;
  Future<Object?> Function(_GrokWire wire, _Json params)? promptHandler;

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
    if (method == null || id == null) {
      if (method == null && id is int) {
        _clientReplies.remove(id)?.complete(message['result']);
      }
      return;
    }
    if (method == failure) {
      _add({
        'id': id,
        'error': {'code': -32603, 'message': failureMessage},
      });
      return;
    }
    switch (method) {
      case 'initialize':
        if (initializeError != null) {
          _add({
            'id': id,
            'error': {'code': -32000, 'message': initializeError},
          });
        } else {
          _add({
            'id': id,
            'result': {
              'protocolVersion': protocolVersion,
              'agentCapabilities': {
                'promptCapabilities': {'image': images},
                'loadSession': advertiseLoad,
                'sessionCapabilities': {
                  if (advertiseResume) 'resume': <String, Object?>{},
                },
              },
              '_meta': {'modelState': _modelState()},
            },
          });
        }
      case 'session/new':
        newSessionCount++;
        _add({
          'id': id,
          'result': {
            'sessionId': sessionId,
            'models': _modelState(),
            ..._catalog(),
          },
        });
      case 'session/resume':
        if (resumeFailure != null) {
          _add({
            'id': id,
            'error': {'code': -32000, 'message': resumeFailure},
          });
        } else {
          _add({'id': id, 'result': _catalog()});
        }
      case 'session/load':
        _add({'id': id, 'result': _catalog()});
      case 'session/set_model':
        final target = _map(message['params'])['modelId']! as String;
        final failure = modelFailure;
        if (failure != null) {
          _add({
            'id': id,
            'result': {
              '_meta': {
                'model': {'Err': failure},
              },
            },
          });
        } else {
          model = target;
          final supported = _effortsFor(model);
          if (supported.isNotEmpty && !supported.contains(effort)) {
            effort = supported.first;
          }
          _notifyConfig();
          _add({
            'id': id,
            'result': {
              '_meta': {
                'model': {'Ok': target},
              },
            },
          });
        }
      case 'session/set_config_option':
        final value = _map(message['params'])['value']! as String;
        void apply() {
          effort = value;
          _notifyConfig();
          _add({'id': id, 'result': _catalog()});
        }

        final gate = configGate;
        if (gate != null) {
          unawaited(gate.future.then((_) => apply()));
        } else {
          apply();
        }
      case 'session/prompt':
        _lastPromptId = id as int;
        final handler = promptHandler;
        if (handler != null) {
          unawaited(
            Future.sync(() => handler(this, params('session/prompt'))).then(
              (result) => _add({'id': id, 'result': result}),
              onError: (Object error) => _add({
                'id': id,
                'error': {'code': -32603, 'message': '$error'},
              }),
            ),
          );
        }
      case 'session/close':
        _add({'id': id, 'result': const <String, Object?>{}});
    }
  }

  _Json _modelState() => {
    'currentModelId': model,
    'availableModels': [
      {
        'modelId': 'grok-4',
        'name': 'Grok 4',
        '_meta': {
          'totalContextTokens': 256000,
          'reasoningEfforts': [
            {'id': 'low', 'value': 'low', 'label': 'Low'},
            {'id': 'medium', 'value': 'medium', 'label': 'Medium'},
            {'id': 'high', 'value': 'high', 'label': 'High'},
          ],
        },
      },
      {
        'modelId': 'grok-code',
        'name': 'Grok Code',
        '_meta': {
          'totalContextTokens': 128000,
          'reasoningEfforts': [
            {'id': 'low', 'value': 'low', 'label': 'Low'},
            {'id': 'high', 'value': 'high', 'label': 'High'},
          ],
        },
      },
    ],
  };

  List<String> _effortsFor(String id) => switch (id) {
    'grok-4' => const ['low', 'medium', 'high'],
    'grok-code' => const ['low', 'high'],
    _ => const [],
  };

  _Json _catalog() => {
    'configOptions': [
      {
        'id': 'model',
        'type': 'select',
        'category': 'model',
        'currentValue': model,
        'options': [
          {'value': 'grok-4', 'name': 'Grok 4'},
          {'value': 'grok-code', 'name': 'Grok Code'},
        ],
      },
      {
        'id': 'reasoning_effort',
        'type': 'select',
        'category': 'thought_level',
        'currentValue': effort,
        'options': [
          for (final level in _effortsFor(model))
            {
              'value': level,
              'name': switch (level) {
                'low' => 'Low',
                'medium' => 'Medium',
                'high' => 'High',
                _ => level,
              },
            },
        ],
      },
    ],
  };

  void _notifyConfig() =>
      update({'sessionUpdate': 'config_option_update', ..._catalog()});

  void finish({String stopReason = 'end_turn', _Json meta = const {}}) {
    final id = _lastPromptId != 0
        ? _lastPromptId
        : requests.lastWhere((m) => m['method'] == 'session/prompt')['id']!
              as int;
    _lastPromptId = 0;
    _add({
      'id': id,
      'result': {'stopReason': stopReason, if (meta.isNotEmpty) '_meta': meta},
    });
  }

  void permission(
    int id, {
    bool onlyAlways = false,
    bool allowAlways = false,
    String session = 'grok-id',
  }) {
    agentRequest(id, 'session/request_permission', {
      'sessionId': session,
      'toolCall': {
        'toolCallId': 'call',
        'title': 'Read file',
        'rawInput': {'path': 'file'},
      },
      'options': [
        if (allowAlways) {'kind': 'allow_always', 'optionId': 'always'},
        if (!onlyAlways) {'kind': 'allow_once', 'optionId': 'allow'},
        {'kind': 'reject_once', 'optionId': 'reject'},
      ],
    });
  }

  void agentRequest(int id, String method, _Json params) =>
      _add({'id': id, 'method': method, 'params': params});

  Future<Object?> askClient(String method, _Json params) {
    final id = ++_nextClientId;
    final done = _clientReplies[id] = Completer<Object?>();
    _add({'id': id, 'method': method, 'params': params});
    return done.future;
  }

  void chunk(String kind, String text, {String? sessionId}) => update({
    'sessionUpdate': kind,
    'content': {'type': 'text', 'text': text},
  }, sessionId: sessionId);

  void update(_Json update, {String? sessionId}) => _add({
    'method': 'session/update',
    'params': {'sessionId': sessionId ?? this.sessionId, 'update': update},
  });

  void _add(_Json message) {
    if (!_fromAgent.isClosed) {
      _fromAgent.add({'jsonrpc': '2.0', ...message});
    }
  }
}
