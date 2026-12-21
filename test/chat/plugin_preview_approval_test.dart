import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart'
    show ModelPluginSite;
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/plugins/plugin_preview_session.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _limit = Duration(seconds: 20);
const _settle = Duration(milliseconds: 250);
const _previewModels = <ModelPluginSite, String>{
  ModelPluginSite.qoder: 'fixture-approval-chat',
  ModelPluginSite.qoderCn: 'fixture-cn-approval-chat',
};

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

class _ImmediateChannel implements PluginPreviewChannel {
  _ImmediateChannel(this.result);

  final PluginOfflineResult result;

  @override
  Future<PluginOfflineResult> run() async => result;

  @override
  void cancel() {}
}

class _SessionChannels {
  _SessionChannels(this.models, {DateTime Function()? now})
    : _now = now ?? DateTime.now {
    for (final site in ModelPluginSite.values) {
      uids[site] = 'user-${site.wireName}';
    }
  }

  final Map<ModelPluginSite, String> models;
  final DateTime Function() _now;
  final Map<ModelPluginSite, String> uids = {};

  PluginPreviewChannel call(
    ModelPluginSite site,
    PluginOfflinePurpose purpose,
  ) {
    if (purpose == PluginOfflinePurpose.simulatedCatalog) {
      return _ImmediateChannel(
        PluginOfflineCatalogResult(
          site: site,
          models: [
            PluginOfflineCatalogModel(
              id: models[site]!,
              name: 'Fixture ${site.wireName}',
            ),
          ],
        ),
      );
    }
    if (purpose == PluginOfflinePurpose.simulatedAuth ||
        purpose == PluginOfflinePurpose.simulatedPat) {
      final uid = uids[site]!;
      return _ImmediateChannel(
        PluginOfflineAuthResult(
          site: site,
          uid: uid,
          expiresAtMillis:
              _now().millisecondsSinceEpoch +
              const Duration(hours: 1).inMilliseconds,
          syntheticToken: 'synthetic-approval-${site.wireName}',
          identity: PluginOfflineIdentity(
            uid: uid,
            label: 'Fixture ${site.wireName}',
          ),
        ),
      );
    }
    throw StateError('Unexpected preview purpose: ${purpose.wireName}');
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

class _ProviderLookupHook {
  void Function(ModelProvider? provider)? _once;

  void arm(void Function(ModelProvider? provider) hook) {
    if (_once != null) throw StateError('Provider lookup hook already armed');
    _once = hook;
  }

  void run(ModelProvider? provider) {
    final hook = _once;
    if (hook == null) return;
    _once = null;
    hook(provider);
  }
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
    required this.channels,
    required this.session,
    required this.providers,
    required this.proxy,
    required this.providerHook,
    required this.agent,
    required this.binding,
    required this.subscription,
    required this.events,
    required this.messages,
    required this.forwarded,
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
  final _SessionChannels channels;
  final PluginPreviewSession session;
  final ModelProviders providers;
  final ModelProxy proxy;
  final _ProviderLookupHook providerHook;
  final AgentIsolate agent;
  final PluginPreviewAgentBinding binding;
  final StreamSubscription<Map<String, Object?>> subscription;
  final StreamController<Map<String, Object?>> events;
  final List<Map<String, Object?>> messages;
  final List<Map<String, Object?>> forwarded;
  final List<Map<String, Object?>> controlRequests;
  final List<String> cancelRequests;
  final Completer<Map<String, Object?>> permission;
  final List<FutureOr<void> Function()> _cleanups = [];

  void track(FutureOr<void> Function() cleanup) => _cleanups.add(cleanup);

  void armProviderHook(void Function(ModelProvider? provider) hook) =>
      providerHook.arm(hook);

  static Future<_Rig> start(ModelPluginSite site) async {
    final rootDir = Directory(
      Directory.systemTemp
          .createTempSync('preview-approval-')
          .resolveSymbolicLinksSync(),
    );
    final work = Directory(p.join(rootDir.path, 'work'))..createSync();
    final config = Directory(p.join(rootDir.path, 'config'))..createSync();
    final models = _previewModels;
    final model = models[site]!;
    final callId = site == ModelPluginSite.qoder
        ? 'call_approval_qoder'
        : 'call_approval_qoder_cn';
    final markerPath = p.join(work.path, 'marker-$callId.txt');
    final markerContent = 'Synthetic approval marker for $callId 0123456789';
    final responder = _Responder();
    final channels = _SessionChannels(models);
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (target, purpose) => channels.call(target, purpose),
    );
    final events = StreamController<Map<String, Object?>>.broadcast();
    AgentIsolate? agent;
    StreamSubscription<Map<String, Object?>>? subscription;
    PluginPreviewAgentBinding? binding;
    ModelProviders? providers;
    ModelProxy? proxy;
    try {
      final login = await session.login(site);
      if (login.status != PluginAccountStatus.connected) {
        throw StateError('Preview login failed: ${login.failure}');
      }
      if (!await session.syncCatalog(site)) {
        throw StateError('Preview catalog sync failed');
      }
      final selection = providers = session.memorySelection();
      final provider = selection.provider(pluginPreviewProviderId(site));
      if (provider == null) {
        throw StateError('Preview provider was not published');
      }
      final ref = selection.proxyModelRefs.single;
      final providerHook = _ProviderLookupHook();
      proxy = ModelProxy(
        provider: (id) {
          final provider = selection.provider(id);
          providerHook.run(provider);
          return provider;
        },
        key: (_) async => throw StateError('No upstream key'),
        findProxy: (_) => 'DIRECT',
        pluginPreview: session.registry,
      );
      final endpoint = await proxy.endpoint(pluginPreviewProviderId(site));
      final messages = <Map<String, Object?>>[];
      final forwarded = <Map<String, Object?>>[];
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
            ...pluginPreviewAgentEnvironment,
          },
        ),
      );
      final spawned = agent;
      binding = session.bindAgent(
        provider: provider,
        model: model,
        send: (message) {
          forwarded.add(message);
          spawned.write(message);
        },
      );
      if (binding == null) {
        throw StateError('Preview agent binding was rejected');
      }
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
        channels: channels,
        session: session,
        providers: selection,
        proxy: proxy,
        providerHook: providerHook,
        agent: agent,
        binding: binding,
        subscription: subscription,
        events: events,
        messages: messages,
        forwarded: forwarded,
        controlRequests: controlRequests,
        cancelRequests: cancelRequests,
        permission: permission,
      );
    } catch (_) {
      binding?.dispose();
      await subscription?.cancel();
      agent?.close();
      await proxy?.close();
      providers?.dispose();
      await session.close();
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
    binding.write({
      'type': 'control_request',
      'request_id': 'title',
      'request': {'subtype': 'rename_session', 'title': 'Approval'},
    });
    final response = (await renamed)['response'];
    expect(response, isA<Map>());
    expect((response as Map)['subtype'], 'success');
  }

  void sendUser(String text) {
    binding.write({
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
    binding.write({
      'type': 'control_response',
      'response': {
        'subtype': 'success',
        'request_id': requestId,
        'response': response,
      },
    });
  }

  void interrupt() {
    binding.write({
      'type': 'control_request',
      'request_id': 'interrupt',
      'request': {'subtype': 'interrupt'},
    });
  }

  List<Map<String, Object?>> interruptMessages() => [
    for (final message in forwarded)
      if (message['type'] == 'control_request' &&
          message['request'] is Map &&
          (message['request'] as Map)['subtype'] == 'interrupt')
        message,
  ];

  bool forwardedResponse(String requestId) => forwarded.any(
    (message) =>
        message['type'] == 'control_response' &&
        message['response'] is Map &&
        (message['response'] as Map)['request_id'] == requestId,
  );

  Future<void> reloginAndSync(ModelPluginSite target, String uid) async {
    channels.uids[target] = uid;
    final loggedIn = await session.login(target);
    expect(loggedIn.status, PluginAccountStatus.connected);
    expect(loggedIn.failure, isNull);
    expect(await session.syncCatalog(target), isTrue);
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
    binding.dispose();
    await subscription.cancel();
    agent.close();
    try {
      await agent.exited.timeout(_limit);
    } on TimeoutException {
      // The isolate watcher ends it.
    }
    await session.close();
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

Future<({String requestId, Map<String, Object?> input})> _awaitWritePermission(
  _Rig rig,
) async {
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
  return (requestId: requestId, input: input);
}

Future<
  ({
    PluginPreviewSession session,
    _SessionChannels channels,
    ModelProviders selection,
    ModelProvider provider,
    String model,
  })
>
_signedInPreview(ModelPluginSite site, {DateTime Function()? now}) async {
  final channels = _SessionChannels(_previewModels, now: now);
  final session = PluginPreviewSession(
    responder: _Responder(),
    channelFactory: (target, purpose) => channels.call(target, purpose),
    now: now,
  );
  expect((await session.login(site)).status, PluginAccountStatus.connected);
  expect(await session.syncCatalog(site), isTrue);
  final selection = session.memorySelection();
  final provider = selection.provider(pluginPreviewProviderId(site));
  expect(provider, isNotNull);
  return (
    session: session,
    channels: channels,
    selection: selection,
    provider: provider!,
    model: _previewModels[site]!,
  );
}

class _RawPreviewError implements Exception {
  const _RawPreviewError(this.message);

  final String message;

  @override
  String toString() => 'raw-preview-error:$message';
}

const _unexpectedRetryReply = 'unexpected retry reply';

bool _hasLocalToolResult(_Rig rig, Map<String, Object?> message) {
  if (message['type'] != 'user') return false;
  final body = message['message'];
  if (body is! Map) return false;
  final content = body['content'];
  if (content is! List) return false;
  return content.any(
    (block) =>
        block is Map &&
        block['type'] == 'tool_result' &&
        block['tool_use_id'] == rig.callId,
  );
}

void _expectMarkerAndSingleLocalToolResult(_Rig rig) {
  expect(File(rig.markerPath).existsSync(), isTrue);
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
}

void _expectNoRetry(_Rig rig, {String? raw}) {
  final retries = [
    for (final message in rig.messages)
      if (message['type'] == 'system' && message['subtype'] == 'api_retry')
        message,
  ];
  expect(retries, isEmpty);
  final transcript = jsonEncode(rig.messages);
  if (raw != null) expect(transcript, isNot(contains(raw)));
  expect(transcript, isNot(contains(_unexpectedRetryReply)));
  expect(rig.agent.errors, isEmpty);
}

Future<
  ({
    _Rig rig,
    Future<Map<String, Object?>> result,
    ({String requestId, Map<String, Object?> input}) permission,
    Completer<PluginPreviewRequest> secondRequest,
  })
>
_startWriteApproval(ModelPluginSite site, _Turn secondTurn) async {
  final rig = await _Rig.start(site);
  addTearDown(rig.dispose);
  final secondRequest = Completer<PluginPreviewRequest>();
  rig.responder.turns.addAll([
    (request) => _proposal(
      request,
      callId: rig.callId,
      filePath: rig.markerPath,
      content: rig.markerContent,
    ),
    (request) {
      if (!secondRequest.isCompleted) secondRequest.complete(request);
      return secondTurn(request);
    },
    (request) => _text(request, _unexpectedRetryReply),
  ]);
  await rig.nameSession();
  final result = rig.waitFor((m) => m['type'] == 'result', 'result');
  rig.sendUser('write the synthetic marker');
  final permission = await _awaitWritePermission(rig);
  return (
    rig: rig,
    result: result,
    permission: permission,
    secondRequest: secondRequest,
  );
}

Future<({_Rig rig, Future<Map<String, Object?>> result})>
_approveAndAwaitSecondRound(ModelPluginSite site, _Turn secondTurn) async {
  final started = await _startWriteApproval(site, secondTurn);
  final rig = started.rig;
  rig.answer(started.permission.requestId, {
    'behavior': 'allow',
    'updatedInput': started.permission.input,
  });
  await started.secondRequest.future.timeout(_limit);
  await rig
      .waitFor((m) => _hasLocalToolResult(rig, m), 'local tool_result')
      .timeout(_limit);
  _expectMarkerAndSingleLocalToolResult(rig);
  _secondRoundChecks(rig, rig.markerPath);
  expect(rig.controlRequests, hasLength(1));
  return (rig: rig, result: started.result);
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

    test('${site.wireName}: second-round failure before any reply keeps the '
        'marker and tool_result and never retries', () async {
      final raw = 'RAW_SECOND_ROUND_START_${site.wireName}';
      final approved = await _approveAndAwaitSecondRound(
        site,
        (request) => Stream<List<int>>.error(_RawPreviewError(raw)),
      );
      final rig = approved.rig;

      final ended = await approved.result.timeout(_limit);
      expect(ended['is_error'], isTrue);
      expect('${ended['result']}', contains(pluginPreviewFailedMessage));
      expect('${ended['result']}', isNot(contains(raw)));
      expect('${ended['result']}', isNot(contains(_unexpectedRetryReply)));

      _expectMarkerAndSingleLocalToolResult(rig);
      _secondRoundChecks(rig, rig.markerPath);
      _expectNoRetry(rig, raw: raw);
      expect(rig.controlRequests, hasLength(1));
      expect(rig.resultCount(), 1);
      expect(rig.responder.requests, hasLength(2));
    });

    test('${site.wireName}: second-round cutoff after the first segment fails '
        'sanitized without resending the tool_result', () async {
      final raw = 'RAW_SECOND_ROUND_CUT_${site.wireName}';
      const firstSegment = '模拟首段';
      final segmentSeen = Completer<void>();
      try {
        final approved = await _approveAndAwaitSecondRound(site, (
          request,
        ) async* {
          yield utf8.encode(
            _sse(
              _chunk(
                request.model,
                delta: {'role': 'assistant', 'content': firstSegment},
              ),
            ),
          );
          await segmentSeen.future.timeout(_limit);
          throw _RawPreviewError(raw);
        });
        final rig = approved.rig;

        await rig
            .waitFor(
              (message) =>
                  message['type'] == 'stream_event' &&
                  jsonEncode(message['event']).contains(firstSegment),
              'first second-round segment',
            )
            .timeout(_limit);
        expect(rig.resultCount(), 0);
        _expectMarkerAndSingleLocalToolResult(rig);
        _secondRoundChecks(rig, rig.markerPath);

        segmentSeen.complete();
        final ended = await approved.result.timeout(_limit);
        expect(ended['is_error'], isTrue);
        expect('${ended['result']}', contains(pluginPreviewFailedMessage));
        expect('${ended['result']}', isNot(contains(raw)));
        expect('${ended['result']}', isNot(contains(_unexpectedRetryReply)));
        expect(rig.resultCount(), 1);

        _expectMarkerAndSingleLocalToolResult(rig);
        _secondRoundChecks(rig, rig.markerPath);
        _expectNoRetry(rig, raw: raw);
        expect(rig.controlRequests, hasLength(1));
        expect(rig.responder.requests, hasLength(2));
      } finally {
        if (!segmentSeen.isCompleted) segmentSeen.complete();
      }
    });

    test(
      '${site.wireName}: disconnect while the second round hangs keeps the '
      'marker and cancels the source after another uid republishes',
      () async {
        final late = StreamController<List<int>>.broadcast();
        final sourceCancelled = Completer<void>();
        late.onCancel = () {
          if (!sourceCancelled.isCompleted) sourceCancelled.complete();
        };
        try {
          final approved = await _approveAndAwaitSecondRound(
            site,
            (request) => late.stream,
          );
          final rig = approved.rig;
          expect(rig.interruptMessages(), isEmpty);

          final disconnecting = rig.session.disconnect(site);
          expect(rig.binding.active, isFalse);
          final interrupts = rig.interruptMessages();
          expect(interrupts, hasLength(1));
          expect((interrupts.single['request'] as Map)['subtype'], 'interrupt');

          final ended = await approved.result.timeout(_limit);
          expect(
            ended['subtype'] == 'error_during_execution' ||
                ended['is_error'] == true,
            isTrue,
          );
          if (ended['is_error'] == true) {
            expect('${ended['result']}', contains(pluginPreviewFailedMessage));
          } else {
            expect(ended['subtype'], 'error_during_execution');
          }

          final disconnected = await disconnecting;
          expect(disconnected.status, PluginAccountStatus.disconnected);
          expect(disconnected.modelsSynced, isFalse);
          _expectMarkerAndSingleLocalToolResult(rig);
          _secondRoundChecks(rig, rig.markerPath);
          expect(rig.responder.requests, hasLength(2));

          await rig.reloginAndSync(site, 'other-user-late-${site.wireName}');
          final fresh = rig.session.memorySelection();
          rig.track(fresh.dispose);
          final freshProvider = fresh.provider(pluginPreviewProviderId(site));
          expect(freshProvider, isNotNull);
          expect(freshProvider!.enabledModels.map((model) => model.id), [
            rig.model,
          ]);
          expect(rig.session.snapshot(site).modelsSynced, isTrue);
          expect(rig.binding.active, isFalse);

          await sourceCancelled.future.timeout(_limit);
          expect(late.hasListener, isFalse);
          expect(rig.responder.requests, hasLength(2));
          expect(rig.resultCount(), 1);
          expect(rig.controlRequests, hasLength(1));
          expect(rig.interruptMessages(), hasLength(1));
          _expectNoRetry(rig);
          _expectMarkerAndSingleLocalToolResult(rig);
          _secondRoundChecks(rig, rig.markerPath);
        } finally {
          if (!late.isClosed) await late.close();
        }
      },
    );

    test('${site.wireName}: invalidation before the second round reaches the '
        'responder rejects the completed tool_result', () async {
      final hookFired = Completer<ModelProvider?>();
      var hookCalls = 0;
      var fileExistedAtLookup = false;
      String? contentAtLookup;
      var workEntriesAtLookup = -1;
      Future<PluginAccountSnapshot>? disconnecting;

      final started = await _startWriteApproval(
        site,
        (request) => _text(request, _unexpectedRetryReply),
      );
      final rig = started.rig;
      expect(rig.interruptMessages(), isEmpty);
      expect(File(rig.markerPath).existsSync(), isFalse);

      rig.armProviderHook((provider) {
        hookCalls++;
        fileExistedAtLookup = File(rig.markerPath).existsSync();
        contentAtLookup = fileExistedAtLookup
            ? File(rig.markerPath).readAsStringSync()
            : null;
        workEntriesAtLookup = rig.work.listSync().length;
        disconnecting = rig.session.disconnect(site);
        if (!hookFired.isCompleted) hookFired.complete(provider);
      });

      rig.answer(started.permission.requestId, {
        'behavior': 'allow',
        'updatedInput': started.permission.input,
      });

      final resolved = await hookFired.future.timeout(_limit);
      expect(hookCalls, 1);
      expect(resolved, isNotNull);
      expect(
        identical(
          resolved,
          rig.providers.provider(pluginPreviewProviderId(site)),
        ),
        isTrue,
      );
      expect(fileExistedAtLookup, isTrue);
      expect(contentAtLookup, rig.markerContent);
      expect(workEntriesAtLookup, 1);
      expect(rig.binding.active, isFalse);
      expect(rig.interruptMessages(), hasLength(1));

      await rig
          .waitFor((m) => _hasLocalToolResult(rig, m), 'local tool_result')
          .timeout(_limit);
      final ended = await started.result.timeout(_limit);
      expect(
        ended['subtype'] == 'error_during_execution' ||
            ended['is_error'] == true,
        isTrue,
      );
      if (ended['is_error'] == true) {
        expect('${ended['result']}', contains(pluginPreviewUnavailableMessage));
      } else {
        expect(ended['subtype'], 'error_during_execution');
      }
      expect('${ended['result']}', isNot(contains(_unexpectedRetryReply)));

      final disconnected = await disconnecting!.timeout(_limit);
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(disconnected.modelsSynced, isFalse);
      expect(rig.responder.requests, hasLength(1));
      final firstMessages =
          (rig.responder.requests.single.body['messages'] as List).cast<Map>();
      expect(
        firstMessages.where((message) => message['role'] == 'tool'),
        isEmpty,
      );
      expect(rig.controlRequests, hasLength(1));
      expect(rig.resultCount(), 1);
      _expectMarkerAndSingleLocalToolResult(rig);

      await rig.reloginAndSync(
        site,
        'other-user-pre-responder-${site.wireName}',
      );
      final fresh = rig.session.memorySelection();
      rig.track(fresh.dispose);
      final freshProvider = fresh.provider(pluginPreviewProviderId(site));
      expect(freshProvider, isNotNull);
      expect(identical(freshProvider, resolved), isFalse);
      expect(freshProvider!.enabledModels.map((model) => model.id), [
        rig.model,
      ]);
      expect(rig.session.snapshot(site).modelsSynced, isTrue);
      expect(rig.binding.active, isFalse);

      expect(rig.responder.requests, hasLength(1));
      expect(rig.controlRequests, hasLength(1));
      expect(rig.resultCount(), 1);
      expect(rig.interruptMessages(), hasLength(1));
      expect(jsonEncode(rig.messages), isNot(contains(_unexpectedRetryReply)));
      _expectNoRetry(rig);
      _expectMarkerAndSingleLocalToolResult(rig);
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

    test('${site.wireName}: disconnect while awaiting approval interrupts once '
        'and old approvals stay invalid after another uid republishes', () async {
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

      final permission = await _awaitWritePermission(rig);
      expect(rig.interruptMessages(), isEmpty);

      final disconnecting = rig.session.disconnect(site);
      expect(rig.binding.active, isFalse);
      final interrupts = rig.interruptMessages();
      expect(interrupts, hasLength(1));
      expect(interrupts.single['type'], 'control_request');
      expect((interrupts.single['request'] as Map)['subtype'], 'interrupt');

      // An allow sent immediately after the invalidation trigger is dropped.
      rig.answer(permission.requestId, {
        'behavior': 'allow',
        'updatedInput': permission.input,
      });
      expect(rig.forwardedResponse(permission.requestId), isFalse);

      final disconnected = await disconnecting;
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(disconnected.modelsSynced, isFalse);
      final ended = await result.timeout(_limit);
      expect(ended['subtype'], 'error_during_execution');
      expect(rig.cancelRequests, contains(permission.requestId));
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));
      expect(rig.interruptMessages(), hasLength(1));

      await rig.reloginAndSync(site, 'other-user-${site.wireName}');
      final fresh = rig.session.memorySelection();
      rig.track(fresh.dispose);
      final freshProvider = fresh.provider(pluginPreviewProviderId(site));
      expect(freshProvider, isNotNull);
      expect(freshProvider!.enabledModels.map((model) => model.id), [
        rig.model,
      ]);
      expect(rig.session.snapshot(site).modelsSynced, isTrue);
      expect(rig.binding.active, isFalse);

      // A late allow and user message after the switch cannot reach the agent.
      rig.answer(permission.requestId, {
        'behavior': 'allow',
        'updatedInput': permission.input,
      });
      rig.sendUser('late user message after the account switch');
      await Future<void>.delayed(_settle);
      expect(rig.forwardedResponse(permission.requestId), isFalse);
      expect(rig.interruptMessages(), hasLength(1));
      expect(rig.cancelRequests, contains(permission.requestId));
      expect(File(rig.markerPath).existsSync(), isFalse);
      expect(rig.work.listSync(), isEmpty);
      expect(rig.responder.requests, hasLength(1));
      expect(rig.controlRequests, hasLength(1));
      expect(rig.resultCount(), 1);
      expect(rig.toolResults(), isEmpty);
      expect(rig.agent.errors, isEmpty);
    });

    test(
      '${site.wireName}: changes on the other site keep this approval valid',
      () async {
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

        final permission = await _awaitWritePermission(rig);
        final other = site == ModelPluginSite.qoder
            ? ModelPluginSite.qoderCn
            : ModelPluginSite.qoder;
        await rig.reloginAndSync(other, 'other-user-${other.wireName}');
        final both = rig.session.memorySelection();
        rig.track(both.dispose);
        expect(both.provider(pluginPreviewProviderId(other)), isNotNull);
        expect(
          (await rig.session.disconnect(other)).status,
          PluginAccountStatus.disconnected,
        );
        await Future<void>.delayed(_settle);
        expect(rig.binding.active, isTrue);
        expect(rig.interruptMessages(), isEmpty);
        expect(File(rig.markerPath).existsSync(), isFalse);
        expect(rig.work.listSync(), isEmpty);
        expect(rig.responder.requests, hasLength(1));

        rig.answer(permission.requestId, {
          'behavior': 'allow',
          'updatedInput': permission.input,
        });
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
        expect(rig.interruptMessages(), isEmpty);
        _secondRoundChecks(rig, rig.markerPath);
        await Future<void>.delayed(_settle);
        expect(rig.responder.requests, hasLength(2));
        expect(rig.resultCount(), 1);
        expect(rig.agent.errors, isEmpty);
      },
    );

    test(
      '${site.wireName}: old provider cannot rebind after account switch and '
      'invalid models are rejected',
      () async {
        final bound = await _signedInPreview(site);
        addTearDown(bound.session.close);
        addTearDown(bound.selection.dispose);
        final sends = <Map<String, Object?>>[];
        expect(
          bound.session.bindAgent(
            provider: bound.provider,
            model: 'not-offered',
            send: sends.add,
          ),
          isNull,
        );
        final original = bound.session.bindAgent(
          provider: bound.provider,
          model: bound.model,
          send: sends.add,
        );
        expect(original, isNotNull);
        original!.dispose();
        expect(
          (await bound.session.disconnect(site)).status,
          PluginAccountStatus.disconnected,
        );

        bound.channels.uids[site] = 'other-user-${site.wireName}';
        final switched = await bound.session.login(site);
        expect(switched.status, PluginAccountStatus.connected);
        expect(switched.failure, isNull);
        expect(await bound.session.syncCatalog(site), isTrue);
        final next = bound.session.memorySelection();
        addTearDown(next.dispose);
        final nextProvider = next.provider(pluginPreviewProviderId(site));
        expect(nextProvider, isNotNull);
        expect(identical(nextProvider, bound.provider), isFalse);
        final fresh = bound.session.bindAgent(
          provider: nextProvider!,
          model: bound.model,
          send: sends.add,
        );
        expect(fresh, isNotNull);
        fresh!.dispose();
        expect(
          bound.session.bindAgent(
            provider: bound.provider,
            model: bound.model,
            send: sends.add,
          ),
          isNull,
        );
        expect(sends, isEmpty);
      },
    );

    test('${site.wireName}: forwarding past expiresAt interrupts once without '
        'waiting for the timer and close does not repeat', () async {
      var now = DateTime.utc(2026, 1, 1);
      final bound = await _signedInPreview(site, now: () => now);
      addTearDown(bound.session.close);
      addTearDown(bound.selection.dispose);
      final sends = <Map<String, Object?>>[];
      final binding = bound.session.bindAgent(
        provider: bound.provider,
        model: bound.model,
        send: sends.add,
      )!;
      expect(binding.active, isTrue);

      now = now.add(const Duration(hours: 2));
      binding.write(const <String, Object?>{
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': 'approval',
          'response': {'behavior': 'allow'},
        },
      });
      expect(binding.active, isFalse);
      expect(sends, hasLength(1));
      expect(sends.single['type'], 'control_request');
      expect((sends.single['request'] as Map)['subtype'], 'interrupt');
      expect(
        sends.where((message) => message['type'] == 'control_response'),
        isEmpty,
      );

      await bound.session.close();
      expect(sends, hasLength(1));
    });

    test('${site.wireName}: dispose releases the sink without leaving an '
        'interrupt', () async {
      final bound = await _signedInPreview(site);
      addTearDown(bound.session.close);
      addTearDown(bound.selection.dispose);
      final sends = <Map<String, Object?>>[];
      final binding = bound.session.bindAgent(
        provider: bound.provider,
        model: bound.model,
        send: sends.add,
      )!;
      binding.dispose();
      binding.dispose();
      binding.write(const <String, Object?>{'type': 'user'});
      expect(binding.active, isFalse);
      expect(
        (await bound.session.disconnect(site)).status,
        PluginAccountStatus.disconnected,
      );
      await bound.session.close();
      expect(sends, isEmpty);
    });
  }

  test('preview agent does not retry a dropped transport', () async {
    final root = Directory.systemTemp.createTempSync('preview-headless-');
    final work = Directory(p.join(root.path, 'work'))..createSync();
    final config = Directory(p.join(root.path, 'config'))..createSync();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    final first = Completer<void>();
    Future<void> reject(HttpRequest request) async {
      try {
        await request.drain<void>();
        request.response
          ..statusCode = 422
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'error': {
                'type': 'invalid_request_error',
                'message': _unexpectedRetryReply,
              },
            }),
          );
        await request.response.close();
      } on Object {
        // The client or server may already be gone at teardown.
      }
    }

    final serving = server.listen((request) async {
      if (request.headers.value('x-claude-code-request-class') != 'main') {
        await reject(request);
        return;
      }
      requests++;
      if (requests == 1) {
        try {
          await request.drain<void>();
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket.destroy();
        } on Object {
          // The transport is meant to be dropped.
        } finally {
          if (!first.isCompleted) first.complete();
        }
        return;
      }
      await reject(request);
    });
    AgentIsolate? agent;
    try {
      final spawned = agent = await AgentIsolate.spawn(
        EngineOptions(
          cwd: work.path,
          configDir: config.path,
          model: 'synthetic-headless-model',
          persist: false,
          strictMcpConfig: true,
          tools: const [],
          maxTurns: 1,
          slashCommands: false,
          canAsk: false,
          systemPrompt: 'Synthetic headless transport test.',
          environment: {
            'HOME': root.path,
            'ANTHROPIC_BASE_URL': 'http://127.0.0.1:${server.port}',
            'ANTHROPIC_API_KEY': 'synthetic-headless-key',
            ...pluginPreviewAgentEnvironment,
          },
        ),
      );
      final retries = <Map<String, Object?>>[];
      spawned.messages.listen((message) {
        if (message['type'] == 'system' && message['subtype'] == 'api_retry') {
          retries.add(message);
        }
      });
      final result = spawned.messages.firstWhere(
        (message) => message['type'] == 'result',
      );
      spawned.write({
        'type': 'user',
        'uuid': 'test-turn',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '你好'},
          ],
        },
        'parent_tool_use_id': null,
        'session_id': '',
      });
      await first.future.timeout(_limit);
      final ended = await result.timeout(_limit);
      expect(ended['is_error'], isTrue);
      expect(requests, 1);
      expect(retries, isEmpty);
      expect(spawned.errors, isEmpty);
    } finally {
      if (agent != null) {
        agent.close();
        try {
          await agent.exited.timeout(_limit);
        } on TimeoutException {
          // The isolate watcher ends it.
        }
      }
      await serving.cancel();
      await server.close(force: true);
      try {
        if (root.existsSync()) root.deleteSync(recursive: true);
      } on FileSystemException {
        // Left for the system to clean.
      }
    }
  });
}
