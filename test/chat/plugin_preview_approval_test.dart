import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart'
    show ModelPluginSite;
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _limit = Duration(seconds: 20);
const _settle = Duration(milliseconds: 250);

typedef _Turn = Stream<List<int>> Function(PluginPreviewRequest request);

class _Responder implements PluginPreviewResponder {
  final List<_Turn> turns = [];
  final List<PluginPreviewRequest> requests = [];

  @override
  Stream<List<int>> respond(PluginPreviewRequest request) {
    requests.add(request);
    if (turns.isEmpty) throw StateError('Unexpected preview request');
    return turns.removeAt(0)(request);
  }
}

String _sse(Map<String, Object?> chunk) => 'data: ${jsonEncode(chunk)}\n\n';

Map<String, Object?> _chunk(
  String model, {
  Map<String, Object?>? delta,
  String? finishReason,
  List<Object?>? choices,
  Map<String, Object?>? usage,
}) {
  final chunk = <String, Object?>{
    'id': 'chatcmpl-approval',
    'object': 'chat.completion.chunk',
    'created': 1,
    'model': model,
    'choices':
        choices ??
        [
          {
            'index': 0,
            'delta': delta ?? const <String, Object?>{},
            'finish_reason': finishReason,
          },
        ],
  };
  if (usage != null) chunk['usage'] = usage;
  return chunk;
}

Stream<List<int>> _proposal(
  PluginPreviewRequest request, {
  required String callId,
  required String filePath,
  required String content,
}) async* {
  final args = jsonEncode({'file_path': filePath, 'content': content});
  final cut1 = args.length ~/ 3;
  final cut2 = args.length * 2 ~/ 3;
  final parts = [
    args.substring(0, cut1),
    args.substring(cut1, cut2),
    args.substring(cut2),
  ];
  yield utf8.encode(
    _sse(
      _chunk(
        request.model,
        delta: {
          'role': 'assistant',
          'tool_calls': [
            {
              'index': 0,
              'id': callId,
              'type': 'function',
              'function': {'name': 'Write', 'arguments': parts.first},
            },
          ],
        },
      ),
    ),
  );
  for (final part in parts.skip(1)) {
    yield utf8.encode(
      _sse(
        _chunk(
          request.model,
          delta: {
            'tool_calls': [
              {
                'index': 0,
                'function': {'arguments': part},
              },
            ],
          },
        ),
      ),
    );
  }
  yield utf8.encode(
    _sse(_chunk(request.model, delta: const {}, finishReason: 'tool_calls')),
  );
  yield utf8.encode(
    _sse(
      _chunk(
        request.model,
        choices: const [],
        usage: const {
          'prompt_tokens': 21,
          'completion_tokens': 7,
          'total_tokens': 28,
        },
      ),
    ),
  );
  yield utf8.encode('data: [DONE]\n\n');
}

Stream<List<int>> _text(PluginPreviewRequest request, String text) async* {
  yield utf8.encode(
    _sse(_chunk(request.model, delta: {'role': 'assistant', 'content': text})),
  );
  yield utf8.encode(
    _sse(_chunk(request.model, delta: const {}, finishReason: 'stop')),
  );
  yield utf8.encode(
    _sse(
      _chunk(
        request.model,
        choices: const [],
        usage: const {
          'prompt_tokens': 33,
          'completion_tokens': 4,
          'total_tokens': 37,
        },
      ),
    ),
  );
  yield utf8.encode('data: [DONE]\n\n');
}

class _Rig {
  _Rig._({
    required this.site,
    required this.model,
    required this.callId,
    required this.root,
    required this.work,
    required this.markerPath,
    required this.markerContent,
    required this.responder,
    required this.providers,
    required this.proxy,
    required this.agent,
    required this.subscription,
    required this.events,
    required this.messages,
    required this.controlRequests,
    required this.cancelRequests,
    required this.permission,
  });

  final ModelPluginSite site;
  final String model;
  final String callId;
  final Directory root;
  final Directory work;
  final String markerPath;
  final String markerContent;
  final _Responder responder;
  final ModelProviders providers;
  final ModelProxy proxy;
  final AgentIsolate agent;
  final StreamSubscription<Map<String, Object?>> subscription;
  final StreamController<Map<String, Object?>> events;
  final List<Map<String, Object?>> messages;
  final List<Map<String, Object?>> controlRequests;
  final List<String> cancelRequests;
  final Completer<Map<String, Object?>> permission;
  final List<FutureOr<void> Function()> _cleanups = [];

  void track(FutureOr<void> Function() cleanup) => _cleanups.add(cleanup);

  static Future<_Rig> start(ModelPluginSite site) async {
    final rootDir = Directory(
      Directory.systemTemp
          .createTempSync('preview-approval-')
          .resolveSymbolicLinksSync(),
    );
    final work = Directory(p.join(rootDir.path, 'work'))..createSync();
    final config = Directory(p.join(rootDir.path, 'config'))..createSync();
    final model = site == ModelPluginSite.qoder
        ? 'fixture-approval-chat'
        : 'fixture-cn-approval-chat';
    final callId = site == ModelPluginSite.qoder
        ? 'call_approval_qoder'
        : 'call_approval_qoder_cn';
    final markerPath = p.join(work.path, 'marker-$callId.txt');
    final markerContent = 'Synthetic approval marker for $callId 0123456789';
    final responder = _Responder();
    final registry = PluginPreviewRegistry(
      responder: responder,
      catalogs: {
        site: PluginPreviewCatalog(
          synced: true,
          models: [PluginPreviewModel(id: model, label: 'Fixture')],
        ),
      },
    );
    final providers = registry.memorySelection();
    final ref = providers.proxyModelRefs.single;
    final proxy = ModelProxy(
      provider: providers.provider,
      key: (_) async => throw StateError('No upstream key'),
      findProxy: (_) => 'DIRECT',
      pluginPreview: registry,
    );
    final events = StreamController<Map<String, Object?>>.broadcast();
    AgentIsolate? agent;
    StreamSubscription<Map<String, Object?>>? subscription;
    try {
      final endpoint = await proxy.endpoint(pluginPreviewProviderId(site));
      final messages = <Map<String, Object?>>[];
      final controlRequests = <Map<String, Object?>>[];
      final cancelRequests = <String>[];
      final permission = Completer<Map<String, Object?>>();
      agent = await AgentIsolate.spawn(
        EngineOptions(
          cwd: work.path,
          configDir: config.path,
          model: ref,
          persist: false,
          strictMcpConfig: true,
          tools: const ['Write'],
          maxTurns: 3,
          slashCommands: false,
          systemPrompt: 'Synthetic approval test.',
          environment: {
            'HOME': rootDir.path,
            'ANTHROPIC_BASE_URL': endpoint.baseUrl,
            'ANTHROPIC_API_KEY': endpoint.token,
          },
        ),
      );
      subscription = agent.messages.listen((message) {
        messages.add(message);
        if (!events.isClosed) events.add(message);
        if (message['type'] == 'control_request') {
          final request = (message['request'] as Map).cast<String, Object?>();
          controlRequests.add(request);
          if (request['subtype'] == 'can_use_tool' && !permission.isCompleted) {
            permission.complete(message);
          }
        } else if (message['type'] == 'control_cancel_request') {
          final id = message['request_id'];
          if (id is String) cancelRequests.add(id);
        }
      });
      return _Rig._(
        site: site,
        model: model,
        callId: callId,
        root: rootDir,
        work: work,
        markerPath: markerPath,
        markerContent: markerContent,
        responder: responder,
        providers: providers,
        proxy: proxy,
        agent: agent,
        subscription: subscription,
        events: events,
        messages: messages,
        controlRequests: controlRequests,
        cancelRequests: cancelRequests,
        permission: permission,
      );
    } catch (_) {
      await subscription?.cancel();
      agent?.close();
      await proxy.close();
      providers.dispose();
      await events.close();
      try {
        rootDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Left for the system to clean.
      }
      rethrow;
    }
  }

  String _observedTypes() => [
    for (final message in messages)
      [
        message['type'],
        if (message['subtype'] != null) message['subtype'],
        if (message['type'] == 'control_request')
          (message['request'] as Map?)?['subtype'],
        if (message['type'] == 'stream_event')
          ((message['event'] as Map?)?['type']),
      ].whereType<Object>().join(':'),
  ].join(', ');

  Future<Map<String, Object?>> waitFor(
    bool Function(Map<String, Object?>) match,
    String label,
  ) {
    for (final message in messages) {
      if (match(message)) return Future.value(message);
    }
    return events.stream
        .firstWhere(match)
        .timeout(
          _limit,
          onTimeout: () => throw TimeoutException(
            'Timed out waiting for $label; observed: ${_observedTypes()}',
          ),
        );
  }

  Future<void> nameSession() async {
    final renamed = waitFor(
      (m) =>
          m['type'] == 'control_response' &&
          m['response'] is Map &&
          (m['response'] as Map)['request_id'] == 'title',
      'rename_session',
    );
    agent.write({
      'type': 'control_request',
      'request_id': 'title',
      'request': {'subtype': 'rename_session', 'title': 'Approval'},
    });
    final response = (await renamed)['response'];
    expect(response, isA<Map>());
    expect((response as Map)['subtype'], 'success');
  }

  void sendUser(String text) {
    agent.write({
      'type': 'user',
      'uuid': 'test-turn',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': text},
        ],
      },
      'parent_tool_use_id': null,
      'session_id': '',
    });
  }

  void answer(String requestId, Map<String, Object?> response) {
    agent.write({
      'type': 'control_response',
      'response': {
        'subtype': 'success',
        'request_id': requestId,
        'response': response,
      },
    });
  }

  void interrupt() {
    agent.write({
      'type': 'control_request',
      'request_id': 'interrupt',
      'request': {'subtype': 'interrupt'},
    });
  }

  List<Map<String, Object?>> toolResults() => [
    for (final message in messages)
      if (message['type'] == 'user' && message['message'] is Map)
        for (final block
            in (message['message'] as Map)['content'] is List
                ? (message['message'] as Map)['content'] as List
                : const [])
          if (block is Map && block['type'] == 'tool_result')
            block.cast<String, Object?>(),
  ];

  int resultCount() =>
      messages.where((message) => message['type'] == 'result').length;

  Future<void> dispose() async {
    for (final cleanup in _cleanups.reversed) {
      try {
        await cleanup();
      } on Object {
        // Best effort on teardown.
      }
    }
    await subscription.cancel();
    agent.close();
    try {
      await agent.exited.timeout(_limit);
    } on TimeoutException {
      // The isolate watcher ends it.
    }
    await proxy.close();
    providers.dispose();
    await events.close();
    try {
      if (root.existsSync()) root.deleteSync(recursive: true);
    } on FileSystemException {
      // Left for the system to clean.
    }
  }
}

List<String> _toolNames(PluginPreviewRequest request) => [
  for (final tool in (request.body['tools'] as List).cast<Map>())
    if (tool['function'] is Map)
      '${(tool['function'] as Map)['name']}'
    else
      '${tool['name']}',
];

void _secondRoundChecks(_Rig rig, String toolContentSubstring) {
  expect(rig.responder.requests, hasLength(2));
  final second = rig.responder.requests[1];
  expect(second.site, rig.site);
  expect(second.model, rig.model);
  final messages = (second.body['messages'] as List).cast<Map>();
  final assistant = messages.lastWhere(
    (message) =>
        message['role'] == 'assistant' && message['tool_calls'] is List,
  );
  final calls = (assistant['tool_calls'] as List).cast<Map>();
  expect(calls, hasLength(1));
  expect(calls.single['id'], rig.callId);
  final function = (calls.single['function'] as Map).cast<String, Object?>();
  expect(function['name'], 'Write');
  expect(jsonDecode(function['arguments'] as String), {
    'file_path': rig.markerPath,
    'content': rig.markerContent,
  });
  final tool = messages.singleWhere((message) => message['role'] == 'tool');
  expect(tool['tool_call_id'], rig.callId);
  expect('${tool['content']}', contains(toolContentSubstring));
}

bool _streamToolUse(Map<String, Object?> message, String callId) {
  if (message['type'] != 'stream_event') return false;
  final event = message['event'];
  if (event is! Map || event['type'] != 'content_block_start') return false;
  final block = event['content_block'];
  return block is Map &&
      block['type'] == 'tool_use' &&
      block['id'] == callId &&
      block['name'] == 'Write';
}

void main() {
  for (final site in ModelPluginSite.values) {
    test('${site.wireName}: allow writes the exact marker after approval '
        'and the matching tool_result reaches the next round', () async {
      final rig = await _Rig.start(site);
      addTearDown(rig.dispose);
      rig.responder.turns.addAll([
        (request) => _proposal(
          request,
          callId: rig.callId,
          filePath: rig.markerPath,
          content: rig.markerContent,
        ),
        (request) => _text(request, 'synthetic done'),
      ]);
      await rig.nameSession();
      final result = rig.waitFor((m) => m['type'] == 'result', 'result');
      rig.sendUser('write the synthetic marker');

      final permissionMessage = await rig.permission.future.timeout(_limit);
      final requestId = permissionMessage['request_id'] as String;
      final permission = (permissionMessage['request'] as Map)
          .cast<String, Object?>();
      expect(permission['subtype'], 'can_use_tool');
      expect(permission['tool_name'], 'Write');
      expect(permission['tool_use_id'], rig.callId);
      final input = (permission['input'] as Map).cast<String, Object?>();
      expect(input['file_path'], rig.markerPath);
      expect(input['content'], rig.markerContent);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));
      expect(_toolNames(rig.responder.requests.single), ['Write']);
      expect(rig.responder.requests.single.site, site);

      // Nothing is written and no second model call starts before approval.
      await Future<void>.delayed(_settle);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.responder.requests, hasLength(1));

      rig.answer(requestId, {'behavior': 'allow', 'updatedInput': input});
      final ended = await result.timeout(_limit);
      expect(ended['subtype'], 'success');
      expect(ended['is_error'], isFalse);
      expect(ended['result'], 'synthetic done');

      expect(File(rig.markerPath).readAsStringSync(), rig.markerContent);
      expect(
        [for (final entry in rig.work.listSync()) p.basename(entry.path)],
        [p.basename(rig.markerPath)],
      );
      final results = rig.toolResults();
      expect(results, hasLength(1));
      expect(results.single['tool_use_id'], rig.callId);
      expect(results.single['is_error'], isNot(true));
      expect('${results.single['content']}', contains(rig.markerPath));
      _secondRoundChecks(rig, rig.markerPath);

      await Future<void>.delayed(_settle);
      expect(rig.responder.requests, hasLength(2));
      expect(rig.resultCount(), 1);
      expect(rig.agent.errors, isEmpty);
    });

    test(
      '${site.wireName}: deny leaves no file and reports the rejection',
      () async {
        final rig = await _Rig.start(site);
        addTearDown(rig.dispose);
        const denial = 'Synthetic denial for approval test.';
        rig.responder.turns.addAll([
          (request) => _proposal(
            request,
            callId: rig.callId,
            filePath: rig.markerPath,
            content: rig.markerContent,
          ),
          (request) => _text(request, 'synthetic denied turn'),
        ]);
        await rig.nameSession();
        final result = rig.waitFor((m) => m['type'] == 'result', 'result');
        rig.sendUser('write the synthetic marker');

        final permissionMessage = await rig.permission.future.timeout(_limit);
        final requestId = permissionMessage['request_id'] as String;
        final permission = (permissionMessage['request'] as Map)
            .cast<String, Object?>();
        expect(permission['subtype'], 'can_use_tool');
        expect(permission['tool_name'], 'Write');
        expect(permission['tool_use_id'], rig.callId);
        final input = (permission['input'] as Map).cast<String, Object?>();
        expect(input['file_path'], rig.markerPath);
        expect(input['content'], rig.markerContent);
        expect(File(rig.markerPath).existsSync(), isFalse);
        expect(rig.work.listSync(), isEmpty);
        expect(rig.responder.requests, hasLength(1));

        await Future<void>.delayed(_settle);
        expect(File(rig.markerPath).existsSync(), isFalse);
        expect(rig.responder.requests, hasLength(1));

        rig.answer(requestId, {'behavior': 'deny', 'message': denial});
        final ended = await result.timeout(_limit);
        expect(ended['subtype'], 'success');
        expect(ended['is_error'], isFalse);
        expect(ended['result'], 'synthetic denied turn');
        expect(File(rig.markerPath).existsSync(), isFalse);
        expect(rig.work.listSync(), isEmpty);

        final results = rig.toolResults();
        expect(results, hasLength(1));
        expect(results.single['tool_use_id'], rig.callId);
        expect(results.single['is_error'], isTrue);
        expect(results.single['content'], denial);
        final denied = rig.messages.where(
          (m) => m['type'] == 'system' && m['subtype'] == 'permission_denied',
        );
        expect(denied, hasLength(1));
        expect(denied.single['tool_use_id'], rig.callId);
        expect(denied.single['message'], denial);
        expect(ended['permission_denials'], hasLength(1));
        _secondRoundChecks(rig, denial);

        await Future<void>.delayed(_settle);
        expect(rig.responder.requests, hasLength(2));
        expect(rig.resultCount(), 1);
        expect(File(rig.markerPath).existsSync(), isFalse);
        expect(rig.agent.errors, isEmpty);
      },
    );

    test('${site.wireName}: interrupt while awaiting approval cancels, '
        'late approval does nothing and nothing is resent', () async {
      final rig = await _Rig.start(site);
      addTearDown(rig.dispose);
      rig.responder.turns.add(
        (request) => _proposal(
          request,
          callId: rig.callId,
          filePath: rig.markerPath,
          content: rig.markerContent,
        ),
      );
      await rig.nameSession();
      final result = rig.waitFor((m) => m['type'] == 'result', 'result');
      rig.sendUser('write the synthetic marker');

      final permissionMessage = await rig.permission.future.timeout(_limit);
      final requestId = permissionMessage['request_id'] as String;
      final permission = (permissionMessage['request'] as Map)
          .cast<String, Object?>();
      expect(permission['subtype'], 'can_use_tool');
      expect(permission['tool_name'], 'Write');
      expect(permission['tool_use_id'], rig.callId);
      final input = (permission['input'] as Map).cast<String, Object?>();
      expect(input['file_path'], rig.markerPath);
      expect(input['content'], rig.markerContent);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));

      rig.interrupt();
      final ended = await result.timeout(_limit);
      expect(ended['subtype'], 'error_during_execution');
      expect(rig.cancelRequests, contains(requestId));
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));
      expect(rig.toolResults(), isEmpty);

      // A late approval for the cancelled request is ignored.
      rig.answer(requestId, {'behavior': 'allow', 'updatedInput': input});
      await Future<void>.delayed(_settle);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));
      expect(rig.controlRequests, hasLength(1));
      expect(rig.resultCount(), 1);
      expect(rig.toolResults(), isEmpty);
      expect(rig.agent.errors, isEmpty);
    });

    test('${site.wireName}: interrupting a live stream cancels the preview '
        'channel and never asks, writes or retries', () async {
      final rig = await _Rig.start(site);
      addTearDown(rig.dispose);
      final cancelled = Completer<void>();
      late final StreamController<List<int>> channel;
      channel = StreamController<List<int>>(
        onListen: () {
          final args = jsonEncode({
            'file_path': rig.markerPath,
            'content': rig.markerContent,
          });
          channel.add(
            utf8.encode(
              _sse(
                _chunk(
                  rig.model,
                  delta: {
                    'role': 'assistant',
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': rig.callId,
                        'type': 'function',
                        'function': {
                          'name': 'Write',
                          'arguments': args.substring(0, args.length ~/ 3),
                        },
                      },
                    ],
                  },
                ),
              ),
            ),
          );
        },
        onCancel: () {
          if (!cancelled.isCompleted) cancelled.complete();
        },
      );
      rig.track(channel.close);
      rig.responder.turns.add((_) => channel.stream);
      await rig.nameSession();
      final result = rig.waitFor((m) => m['type'] == 'result', 'result');
      final started = rig.waitFor(
        (m) => _streamToolUse(m, rig.callId),
        'streamed tool_use start',
      );
      rig.sendUser('write the synthetic marker');
      await started.timeout(_limit);
      expect(channel.hasListener, isTrue);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);

      rig.interrupt();
      final ended = await result.timeout(_limit);
      await cancelled.future.timeout(_limit);
      expect(ended['subtype'], 'error_during_execution');
      expect(channel.hasListener, isFalse);
      expect(rig.permission.isCompleted, isFalse);
      expect(rig.controlRequests, isEmpty);
      expect(rig.toolResults(), isEmpty);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));

      await Future<void>.delayed(_settle);
      expect(rig.responder.requests, hasLength(1));
      expect(rig.resultCount(), 1);
      expect(rig.controlRequests, isEmpty);
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.agent.errors, isEmpty);
    });
  }
}
