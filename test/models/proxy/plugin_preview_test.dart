import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart'
    show AnthropicClient, ApiConfig, ApiError, ModelRequest, RetryInfo;
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart'
    show ModelPluginSite;
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/usage/usage_ledger.dart';
import 'package:baocode/usage/usage_record.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fictional upstream on this machine: answers every request as OpenAI Chat
/// SSE and keeps what it was asked. Only used to prove preview requests never
/// reach it.
class _FakeUpstream {
  _FakeUpstream._(this._server);

  static Future<_FakeUpstream> start() async {
    final upstream = _FakeUpstream._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    upstream._server.listen(upstream._handle);
    return upstream;
  }

  final HttpServer _server;
  final List<({String path, String text})> requests = [];

  String get base => 'http://127.0.0.1:${_server.port}/v1';

  Future<void> _handle(HttpRequest request) async {
    final text = await utf8.decodeStream(request);
    requests.add((path: request.uri.path, text: text));
    request.response
      ..statusCode = 200
      ..headers.contentType = ContentType('text', 'event-stream');
    request.response.write(
      _sse({
        'id': 'chatcmpl-upstream',
        'object': 'chat.completion.chunk',
        'created': 1,
        'model': 'gpt-5',
        'choices': [
          {
            'index': 0,
            'delta': {'role': 'assistant', 'content': 'upstream'},
            'finish_reason': null,
          },
        ],
      }),
    );
    request.response.write(
      _sse({
        'id': 'chatcmpl-upstream',
        'object': 'chat.completion.chunk',
        'created': 1,
        'model': 'gpt-5',
        'choices': [
          {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
        ],
      }),
    );
    request.response.write('data: [DONE]\n\n');
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}

typedef _Turn = Stream<List<int>> Function(PluginPreviewRequest request);

/// A scripted simulated channel: each site answers from its queued turns, in
/// order, and every call is kept.
class _ScriptedResponder implements PluginPreviewResponder {
  final Map<ModelPluginSite, List<_Turn>> _turns = {
    for (final site in ModelPluginSite.values) site: [],
  };
  final List<PluginPreviewRequest> requests = [];

  int get calls => requests.length;

  void on(ModelPluginSite site, _Turn turn) => _turns[site]!.add(turn);

  @override
  Stream<List<int>> respond(PluginPreviewRequest request) {
    requests.add(request);
    final queue = _turns[request.site];
    if (queue == null || queue.isEmpty) {
      throw StateError('unexpected preview call for ${request.site}');
    }
    return queue.removeAt(0)(request);
  }
}

String _sse(Map<String, Object?> chunk) => 'data: ${jsonEncode(chunk)}\n\n';

const _qoderCatalog = PluginPreviewCatalog(
  synced: true,
  models: [
    PluginPreviewModel(id: 'qoder-preview-chat', label: 'Qoder Preview Chat'),
    PluginPreviewModel(
      id: 'qoder-preview-reasoner',
      label: 'Qoder Preview Reasoner',
    ),
  ],
);

const _cnCatalog = PluginPreviewCatalog(
  synced: true,
  models: [
    PluginPreviewModel(
      id: 'qoder-cn-preview-chat',
      label: 'Qoder CN Preview Chat',
    ),
    PluginPreviewModel(
      id: 'qoder-cn-preview-reasoner',
      label: 'Qoder CN Preview Reasoner',
    ),
  ],
);

Map<String, Object?> _chunk({
  required String model,
  Map<String, Object?>? delta,
  String? finishReason,
  List<Object?>? choices,
  Map<String, Object?>? usage,
}) {
  final chunk = <String, Object?>{
    'id': 'chatcmpl-preview',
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

/// Splits [bytes] at [cut], where [cut] is inside the UTF-8 encoding of
/// [marker] in [text].
List<List<int>> _splitInside(String text, String marker, int offset) {
  final bytes = utf8.encode(text);
  final pattern = utf8.encode(marker);
  var at = -1;
  for (var i = 0; i + pattern.length <= bytes.length; i++) {
    var matches = true;
    for (var j = 0; j < pattern.length; j++) {
      if (bytes[i + j] != pattern[j]) {
        matches = false;
        break;
      }
    }
    if (matches) {
      at = i;
      break;
    }
  }
  expect(at, greaterThanOrEqualTo(0));
  final cut = at + offset;
  expect(cut, greaterThan(0));
  expect(cut, lessThan(bytes.length));
  return [bytes.sublist(0, cut), bytes.sublist(cut)];
}

Map<String, Object?> _decodeData(String line) =>
    (jsonDecode(line.substring(6)) as Map).cast<String, Object?>();

Map<String, Object?> _asMap(Object? value) =>
    (value as Map).cast<String, Object?>();

List<Map<String, Object?>> _asMapList(Object? value) => [
  for (final item in value as List) _asMap(item),
];

typedef _ProxyAnswer = ({
  int status,
  String text,
  List<Map<String, Object?>> data,
});

Future<_ProxyAnswer> _post(
  Uri url,
  Map<String, Object?> body, {
  Map<String, String> headers = const {'authorization': 'Bearer tok'},
  List<String> requestClasses = const ['main'],
}) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(url);
    headers.forEach(request.headers.set);
    for (final requestClass in requestClasses) {
      request.headers.add('x-claude-code-request-class', requestClass);
    }
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
    final response = await request.close();
    final text = await utf8.decodeStream(response);
    return (
      status: response.statusCode,
      text: text,
      data: [
        for (final line in const LineSplitter().convert(text))
          if (line.startsWith('data: ') && line.trim() != 'data: [DONE]')
            _decodeData(line),
      ],
    );
  } finally {
    client.close(force: true);
  }
}

Future<Uri> _messagesUrl(ModelProxy proxy, String providerId) async {
  final endpoint = await proxy.endpoint(providerId);
  expect(endpoint.token, 'tok');
  expect(Uri.parse(endpoint.baseUrl).host, '127.0.0.1');
  return Uri.parse('${endpoint.baseUrl}/v1/messages');
}

ModelProxy _proxyFor(
  ModelProviders providers, {
  PluginPreviewRegistry? preview,
  UsageLedger Function()? usage,
}) => ModelProxy(
  provider: providers.provider,
  key: (_) async => 'sk-upstream',
  findProxy: (_) => 'DIRECT',
  usage: usage,
  pluginPreview: preview,
  token: 'tok',
);

void main() {
  late _ScriptedResponder responder;
  late PluginPreviewRegistry registry;
  late ModelProviders providers;
  late UsageLedger ledger;
  late MemoryUsageStorage storage;
  late ModelProxy proxy;

  const session = '11111111-2222-3333-4444-555555555555';
  const tools = [
    {
      'name': 'Read',
      'description': 'Reads a file',
      'input_schema': {
        'type': 'object',
        'properties': {
          'file_path': {'type': 'string'},
          'offset': {'type': 'integer'},
        },
      },
    },
  ];

  Map<String, Object?> request({
    required String model,
    List<Map<String, Object?>>? messages,
    List<Map<String, Object?>> toolList = tools,
    bool stream = true,
  }) => {
    'model': model,
    'stream': stream,
    'max_tokens': 256,
    'metadata': {
      'user_id': jsonEncode({'session_id': session}),
    },
    'tools': toolList,
    'messages':
        messages ??
        [
          {'role': 'user', 'content': '请读取文件'},
        ],
  };

  setUp(() {
    // Real sockets, on this machine: not the test binding's 400s.
    HttpOverrides.global = null;
    responder = _ScriptedResponder();
    registry = PluginPreviewRegistry(
      responder: responder,
      catalogs: const {
        ModelPluginSite.qoder: _qoderCatalog,
        ModelPluginSite.qoderCn: _cnCatalog,
      },
    );
    providers = registry.memorySelection();
    storage = MemoryUsageStorage();
    ledger = UsageLedger(storage);
    proxy = _proxyFor(providers, preview: registry, usage: () => ledger);
  });

  tearDown(() async {
    await proxy.close();
    ledger.dispose();
    providers.dispose();
  });

  test('双站点的只读预览目录经 ModelProviders.memory 选择和解析，保留绑定身份', () {
    expect(registry.providers, hasLength(2));
    final qoder = registry.providerFor(ModelPluginSite.qoder)!;
    final cn = registry.providerFor(ModelPluginSite.qoderCn)!;

    expect(qoder.id, pluginPreviewQoderId);
    expect(cn.id, pluginPreviewQoderCnId);
    expect(qoder.name, 'Qoder（社区插件）');
    expect(cn.name, 'Qoder CN（社区插件）');
    expect(qoder.protocol, ProviderProtocol.openaiChat);
    expect(cn.protocol, ProviderProtocol.openaiChat);
    expect(qoder.enabled, isTrue);
    expect(cn.enabled, isTrue);
    expect(qoder.host, endsWith('.invalid'));
    expect(cn.host, endsWith('.invalid'));
    expect(() => registry.providers.clear(), throwsA(isA<UnsupportedError>()));
    expect(
      () => registry.providers.remove(qoder),
      throwsA(isA<UnsupportedError>()),
    );

    // The memory store keeps the exact bound objects: identity, not a JSON copy.
    expect(providers.provider(qoder.id), same(qoder));
    expect(providers.provider(cn.id), same(cn));

    final refs = providers.proxyModelRefs;
    expect(refs, [
      for (final model in qoder.enabledModels) modelRef(qoder.id, model.id),
      for (final model in cn.enabledModels) modelRef(cn.id, model.id),
    ]);
    expect(refs, contains('@$pluginPreviewQoderId/qoder-preview-chat'));
    expect(refs, contains('@$pluginPreviewQoderId/qoder-preview-reasoner'));
    expect(refs, contains('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'));
    expect(
      refs,
      contains('@$pluginPreviewQoderCnId/qoder-cn-preview-reasoner'),
    );
    for (final ref in refs) {
      final resolved = providers.resolve(ref);
      expect(resolved, isNotNull);
      final (provider, model) = resolved!;
      expect(modelRef(provider.id, model.id), ref);
      expect(provider, same(providers.provider(parseModelRef(ref)!.provider)));
    }
  });

  test('只注入 responder 不会自动生成已同步目录，只有显式同步且合规的目录才可选', () {
    final bare = PluginPreviewRegistry(responder: responder);
    final bareSelection = bare.memorySelection();
    addTearDown(bareSelection.dispose);
    expect(bare.providers, isEmpty);
    expect(bare.providerFor(ModelPluginSite.qoder), isNull);
    expect(bare.providerFor(ModelPluginSite.qoderCn), isNull);
    expect(bareSelection.providers, isEmpty);
    expect(bareSelection.proxyModelRefs, isEmpty);

    void expectRejected(PluginPreviewCatalog catalog) {
      final local = PluginPreviewRegistry(
        responder: responder,
        catalogs: {ModelPluginSite.qoder: catalog},
      );
      final memory = local.memorySelection();
      addTearDown(memory.dispose);
      expect(local.providerFor(ModelPluginSite.qoder), isNotNull);
      expect(local.providerFor(ModelPluginSite.qoder)!.models, isEmpty);
      expect(memory.enabled, isEmpty);
      expect(memory.proxyModelRefs, isEmpty);
    }

    expectRejected(
      const PluginPreviewCatalog(
        synced: false,
        models: [
          PluginPreviewModel(id: 'qoder-preview-chat', label: 'Qoder Preview'),
        ],
      ),
    );
    expectRejected(
      const PluginPreviewCatalog(
        synced: true,
        models: [PluginPreviewModel(id: 'bad id', label: 'Bad Id')],
      ),
    );
    expectRejected(
      const PluginPreviewCatalog(
        synced: true,
        models: [
          PluginPreviewModel(id: 'qoder-preview-chat', label: 'One'),
          PluginPreviewModel(id: 'qoder-preview-chat', label: 'Two'),
        ],
      ),
    );
    expectRejected(
      const PluginPreviewCatalog(
        synced: true,
        models: [PluginPreviewModel(id: 'qoder-preview-chat', label: '')],
      ),
    );
    expectRejected(
      const PluginPreviewCatalog(
        synced: true,
        models: [
          PluginPreviewModel(id: 'qoder-preview-chat', label: 'Bad\nLabel'),
        ],
      ),
    );
    expectRejected(
      PluginPreviewCatalog(
        synced: true,
        models: List.generate(
          65,
          (i) => PluginPreviewModel(id: 'qoder-model-$i', label: 'Model $i'),
        ),
      ),
    );
  });

  test('只有非空、已同步且明确可用的目录模型进入选择器', () {
    final partial = PluginPreviewRegistry(
      responder: responder,
      catalogs: const {
        ModelPluginSite.qoder: PluginPreviewCatalog(
          synced: false,
          models: [
            PluginPreviewModel(
              id: 'qoder-preview-chat',
              label: 'Qoder Preview',
            ),
          ],
        ),
        ModelPluginSite.qoderCn: PluginPreviewCatalog(
          synced: true,
          models: [
            PluginPreviewModel(
              id: 'qoder-cn-preview-unavailable',
              label: 'Unavailable',
              available: false,
            ),
            PluginPreviewModel(
              id: 'qoder-cn-preview-chat',
              label: 'Qoder CN Preview',
            ),
          ],
        ),
      },
    );
    final memory = partial.memorySelection();
    addTearDown(memory.dispose);

    final qoder = partial.providerFor(ModelPluginSite.qoder)!;
    final cn = partial.providerFor(ModelPluginSite.qoderCn)!;
    expect(qoder.enabledModels, isEmpty);
    expect(cn.enabledModels.map((model) => model.id), [
      'qoder-cn-preview-chat',
    ]);
    expect(cn.model('qoder-cn-preview-unavailable')?.enabled, isFalse);
    expect(memory.providers, hasLength(2));
    expect(memory.enabled.map((provider) => provider.id), [cn.id]);
    expect(memory.proxyModelRefs, [
      '@$pluginPreviewQoderCnId/qoder-cn-preview-chat',
    ]);

    final empty = PluginPreviewRegistry(
      responder: responder,
      catalogs: const {
        ModelPluginSite.qoder: PluginPreviewCatalog(synced: true, models: []),
      },
    );
    final emptyMemory = empty.memorySelection();
    addTearDown(emptyMemory.dispose);
    expect(empty.providerFor(ModelPluginSite.qoder)!.enabledModels, isEmpty);
    expect(emptyMemory.enabled, isEmpty);
    expect(emptyMemory.proxyModelRefs, isEmpty);

    final unsynced = PluginPreviewRegistry(
      responder: responder,
      catalogs: const {
        ModelPluginSite.qoder: PluginPreviewCatalog.unsynchronized(),
      },
    );
    final unsyncedMemory = unsynced.memorySelection();
    addTearDown(unsyncedMemory.dispose);
    expect(unsynced.providerFor(ModelPluginSite.qoder)!.models, isEmpty);
    expect(unsynced.providerFor(ModelPluginSite.qoderCn), isNull);
  });

  test('禁用、解绑、移除、错站和未知模型都拒绝，不走预览、HTTP 或 ACP', () async {
    final upstream = await _FakeUpstream.start();
    addTearDown(upstream.close);

    final qoderUrl = await _messagesUrl(proxy, pluginPreviewQoderId);
    final cnUrl = await _messagesUrl(proxy, pluginPreviewQoderCnId);
    final qoderRef = '@$pluginPreviewQoderId/qoder-preview-chat';
    final cnRef = '@$pluginPreviewQoderCnId/qoder-cn-preview-chat';

    // Disabled site.
    registry.disable(ModelPluginSite.qoder);
    expect(registry.providerFor(ModelPluginSite.qoder), isNull);
    final disabled = await _post(qoderUrl, request(model: qoderRef));
    expect(disabled.status, 404);
    expect(disabled.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.calls, 0);
    expect(upstream.requests, isEmpty);

    // Unbound site.
    registry.enable(ModelPluginSite.qoder);
    registry.unbind(ModelPluginSite.qoder);
    expect(registry.providerFor(ModelPluginSite.qoder), isNull);
    final unbound = await _post(qoderUrl, request(model: qoderRef));
    expect(unbound.status, 404);
    expect(unbound.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.calls, 0);

    // Wrong site: the CN path with the global ref, and the CN ref naming a
    // model only the global catalog has.
    final wrongPath = await _post(cnUrl, request(model: qoderRef));
    expect(wrongPath.status, 404);
    expect(wrongPath.text, contains(pluginPreviewUnavailableMessage));
    final wrongModel = await _post(cnUrl, request(model: qoderRef));
    expect(wrongModel.status, 404);
    final otherSiteModel = await _post(
      cnUrl,
      request(model: '@$pluginPreviewQoderCnId/qoder-preview-chat'),
    );
    expect(otherSiteModel.status, 400);
    expect(otherSiteModel.text, contains(pluginPreviewModelMessage));

    // Unknown model and a model explicitly unavailable in the catalog.
    final unknown = await _post(
      cnUrl,
      request(model: '@$pluginPreviewQoderCnId/qoder-cn-preview-unknown'),
    );
    expect(unknown.status, 400);
    expect(unknown.text, contains(pluginPreviewModelMessage));

    final partial = PluginPreviewRegistry(
      responder: responder,
      catalogs: const {
        ModelPluginSite.qoderCn: PluginPreviewCatalog(
          synced: true,
          models: [
            PluginPreviewModel(
              id: 'qoder-cn-preview-unavailable',
              label: 'Unavailable',
              available: false,
            ),
            PluginPreviewModel(
              id: 'qoder-cn-preview-chat',
              label: 'Qoder CN Preview',
            ),
          ],
        ),
      },
    );
    final partialMemory = partial.memorySelection();
    addTearDown(partialMemory.dispose);
    final partialProxy = _proxyFor(partialMemory, preview: partial);
    addTearDown(partialProxy.close);
    final unavailable = await _post(
      await _messagesUrl(partialProxy, pluginPreviewQoderCnId),
      request(model: '@$pluginPreviewQoderCnId/qoder-cn-preview-unavailable'),
    );
    expect(unavailable.status, 400);
    expect(unavailable.text, contains(pluginPreviewModelMessage));
    expect(responder.calls, 0);

    // Non-streaming is refused explicitly rather than falling back.
    final nonStream = await _post(cnUrl, request(model: cnRef, stream: false));
    expect(nonStream.status, 400);
    expect(nonStream.text, contains(pluginPreviewStreamOnlyMessage));
    expect(responder.calls, 0);
    final noStream = await _post(
      cnUrl,
      {...request(model: cnRef)}..remove('stream'),
    );
    expect(noStream.status, 400);
    expect(noStream.text, contains(pluginPreviewStreamOnlyMessage));
    expect(responder.calls, 0);

    // An ACP provider is not an HTTP upstream and never answers through
    // preview.
    final acp = ModelProvider(
      id: 'qoder-agent',
      name: 'Qoder',
      protocol: ProviderProtocol.qoder,
      models: const [ProviderModel(id: 'qoder')],
    );
    final acpMemory = ModelProviders.memory(providers: [acp]);
    addTearDown(acpMemory.dispose);
    final acpProxy = _proxyFor(acpMemory, preview: registry);
    addTearDown(acpProxy.close);
    final acpAnswer = await _post(
      await _messagesUrl(acpProxy, acp.id),
      request(model: 'qoder'),
    );
    expect(acpAnswer.status, 400);
    expect(acpAnswer.text, contains('ACP agents are not HTTP upstreams.'));
    expect(responder.calls, 0);
    expect(upstream.requests, isEmpty);

    // Removing the bound provider from the selection store ends routing.
    providers.remove(pluginPreviewQoderCnId);
    final removed = await _post(cnUrl, request(model: cnRef));
    expect(removed.status, 404);
    expect(removed.text, contains('No such provider'));
    expect(responder.calls, 0);
    expect(upstream.requests, isEmpty);
  });

  test('同名伪造 provider 不能劫持预览；未注入预览时拒绝且正常上游不受影响', () async {
    final upstream = await _FakeUpstream.start();
    addTearDown(upstream.close);
    final forged = ModelProvider(
      id: pluginPreviewQoderId,
      name: 'Qoder（社区插件）',
      protocol: ProviderProtocol.openaiChat,
      baseUrl: upstream.base,
      models: const [ProviderModel(id: 'qoder-preview-chat')],
    );
    final normal = ModelProvider(
      id: 'gw',
      name: 'Gateway',
      protocol: ProviderProtocol.openaiChat,
      baseUrl: upstream.base,
      models: const [ProviderModel(id: 'gpt-5')],
    );
    final memory = ModelProviders.memory(providers: [forged, normal]);
    addTearDown(memory.dispose);

    final withPreview = _proxyFor(memory, preview: registry);
    addTearDown(withPreview.close);
    final forgedUrl = await _messagesUrl(withPreview, pluginPreviewQoderId);
    final rejected = await _post(
      forgedUrl,
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(rejected.status, 404);
    expect(rejected.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.calls, 0);
    expect(upstream.requests, isEmpty);

    // The normal upstream is byte-for-byte still an ordinary HTTP forward.
    final ok = await _post(
      await _messagesUrl(withPreview, 'gw'),
      request(model: 'gpt-5'),
    );
    expect(ok.status, 200);
    expect(ok.text, contains('upstream'));
    expect(upstream.requests, hasLength(1));
    expect(upstream.requests.single.path, '/v1/chat/completions');
    expect(upstream.requests.single.text, contains('"model":"gpt-5"'));

    // Without an injected preview, a reserved id from settings cannot reach
    // HTTP either.
    final plain = _proxyFor(memory);
    addTearDown(plain.close);
    final none = await _post(
      await _messagesUrl(plain, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(none.status, 404);
    expect(none.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.calls, 0);
    expect(upstream.requests, hasLength(1));
  });

  test('预览仅准入唯一 main 请求类，其余在转发、用量和回退前以固定 422 拒绝', () async {
    const ref = '@$pluginPreviewQoderId/qoder-preview-chat';
    final url = await _messagesUrl(proxy, pluginPreviewQoderId);
    final rejected = <(String, List<String>)>[
      ('missing', const []),
      ('auxiliary', const ['auxiliary']),
      ('subagent', const ['subagent']),
      ('compaction', const ['compaction']),
      ('unknown', const ['unknown-request-class-XYZ']),
      ('multi', const ['main', 'auxiliary']),
      ('duplicate', const ['main', 'main']),
    ];
    for (final (label, classes) in rejected) {
      final answer = await _post(
        url,
        request(model: ref),
        requestClasses: classes,
      );
      expect(answer.status, 422, reason: label);
      expect(
        answer.text,
        contains(pluginPreviewMainOnlyMessage),
        reason: label,
      );
      expect(answer.data, isEmpty, reason: label);
      for (final value in classes) {
        if (value == 'main') continue;
        expect(answer.text, isNot(contains(value)), reason: label);
      }
    }
    final auxiliaryOtherModel = await _post(
      url,
      request(model: 'claude-haiku-4-5'),
      requestClasses: const ['auxiliary'],
    );
    expect(auxiliaryOtherModel.status, 422);
    expect(auxiliaryOtherModel.text, contains(pluginPreviewMainOnlyMessage));
    expect(responder.calls, 0);
    ledger.flush();
    expect(await ledger.ofSession(session), isEmpty);

    // count_tokens stays a local estimate without the classification header.
    final counted = await _post(
      Uri.parse('$url/count_tokens'),
      request(model: ref, stream: false),
      requestClasses: const [],
    );
    expect(counted.status, 200);
    expect(_asMap(jsonDecode(counted.text)), contains('input_tokens'));
    expect(responder.calls, 0);
    ledger.flush();
    expect(await ledger.ofSession(session), isEmpty);

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '主请求正常'},
          ),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(model: 'qoder-preview-chat', delta: {}, finishReason: 'stop'),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            choices: const [],
            usage: {'prompt_tokens': 5, 'completion_tokens': 3},
          ),
        ),
      );
      yield utf8.encode('data: [DONE]\n\n');
    });
    final ok = await _post(url, request(model: ref));
    expect(ok.status, 200);
    expect(ok.text, contains('主请求正常'));
    expect(responder.calls, 1);
    ledger.flush();
    final calls = await ledger.ofSession(session);
    expect(calls, hasLength(1));
    expect(calls.single.input, 5);
    expect(calls.single.output, 3);
    expect(calls.single.status, 200);
  });

  test('qoder 端到端：首段先于尾段、中文 UTF-8 分片、工具多段参数、真实用量与第二轮 tool_result', () async {
    final qoder = providers.provider(pluginPreviewQoderId)!;
    final cn = providers.provider(pluginPreviewQoderCnId)!;
    expect(
      providers.proxyModelRefs,
      contains('@${qoder.id}/qoder-preview-chat'),
    );
    expect(responder.requests, isEmpty);

    final releaseTail = Completer<void>();
    final firstEvent = _sse(
      _chunk(
        model: 'qoder-preview-chat',
        delta: {'role': 'assistant', 'content': '第一段：你好'},
      ),
    );
    final pieces = _splitInside(firstEvent, '好', 1);
    final tail = [
      _sse(
        _chunk(
          model: 'qoder-preview-chat',
          delta: {
            'tool_calls': [
              {
                'index': 0,
                'id': 'call_read_1',
                'type': 'function',
                'function': {'name': 'Read', 'arguments': '{"file_path":"中'},
              },
            ],
          },
        ),
      ),
      _sse(
        _chunk(
          model: 'qoder-preview-chat',
          delta: {
            'tool_calls': [
              {
                'index': 0,
                'function': {'arguments': '文.txt","offset":1}'},
              },
            ],
          },
        ),
      ),
      _sse(
        _chunk(
          model: 'qoder-preview-chat',
          delta: {},
          finishReason: 'tool_calls',
        ),
      ),
      _sse(
        _chunk(
          model: 'qoder-preview-chat',
          choices: const [],
          usage: {
            'prompt_tokens': 42,
            'completion_tokens': 8,
            'total_tokens': 50,
          },
        ),
      ),
      'data: [DONE]\n\n',
    ];

    responder.on(ModelPluginSite.qoder, (request) async* {
      expect(request.site, ModelPluginSite.qoder);
      expect(request.model, 'qoder-preview-chat');
      expect(request.body['model'], 'qoder-preview-chat');
      expect(request.body['stream'], isTrue);
      final bodyTools = _asMapList(request.body['tools']);
      expect(bodyTools.single['type'], 'function');
      expect(_asMap(bodyTools.single['function'])['name'], 'Read');
      for (final part in pieces) {
        yield part;
      }
      await releaseTail.future;
      for (final event in tail) {
        yield utf8.encode(event);
      }
    });

    final url = await _messagesUrl(proxy, qoder.id);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final asked = await client.postUrl(url);
    asked.headers
      ..set('authorization', 'Bearer tok')
      ..set('x-claude-code-request-class', 'main')
      ..contentType = ContentType.json;
    asked.write(jsonEncode(request(model: '@${qoder.id}/qoder-preview-chat')));
    final answer = await asked.close();
    expect(answer.statusCode, 200);

    final events = <Map<String, Object?>>[];
    final firstSeen = Completer<void>();
    final finished = Completer<void>();
    answer
        .transform(const Utf8Decoder(allowMalformed: false))
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (!line.startsWith('data: ')) return;
            final event = _decodeData(line);
            events.add(event);
            if (event['type'] == 'content_block_delta' &&
                _asMap(event['delta'])['text'] == '第一段：你好') {
              if (!firstSeen.isCompleted) firstSeen.complete();
            }
          },
          onError: finished.completeError,
          onDone: finished.complete,
        );

    // The first segment arrives while the tail is still held by the channel.
    await firstSeen.future.timeout(const Duration(seconds: 5));
    expect(releaseTail.isCompleted, isFalse);
    expect(events.any((event) => event['type'] == 'message_stop'), isFalse);
    releaseTail.complete();
    await finished.future.timeout(const Duration(seconds: 5));

    expect(events.first['type'], 'message_start');
    expect(events.last['type'], 'message_stop');
    final textDeltas = [
      for (final event in events)
        if (event['type'] == 'content_block_delta' &&
            _asMap(event['delta'])['type'] == 'text_delta')
          _asMap(event['delta'])['text'] as String,
    ];
    expect(textDeltas.join(), '第一段：你好');

    final starts = [
      for (final event in events)
        if (event['type'] == 'content_block_start')
          _asMap(event['content_block']),
    ];
    expect(starts.map((block) => block['type']), ['text', 'tool_use']);
    expect(starts.last['id'], 'call_read_1');
    expect(starts.last['name'], 'Read');
    final partialJson = [
      for (final event in events)
        if (event['type'] == 'content_block_delta' &&
            _asMap(event['delta'])['type'] == 'input_json_delta')
          _asMap(event['delta'])['partial_json'] as String,
    ].join();
    expect(partialJson, '{"file_path":"中文.txt","offset":1}');
    expect(jsonDecode(partialJson), {'file_path': '中文.txt', 'offset': 1});
    final delta = events.singleWhere(
      (event) => event['type'] == 'message_delta',
    );
    expect(_asMap(delta['delta'])['stop_reason'], 'tool_use');
    expect(_asMap(delta['usage']), {'input_tokens': 42, 'output_tokens': 8});

    ledger.flush();
    final firstCall = (await ledger.ofSession(session)).single;
    expect(firstCall.provider, qoder.id);
    expect(firstCall.providerName, qoder.name);
    expect(firstCall.protocol, ProviderProtocol.openaiChat.name);
    expect(firstCall.model, 'qoder-preview-chat');
    expect(firstCall.input, 42);
    expect(firstCall.output, 8);
    expect(firstCall.stopReason, 'tool_use');
    expect(firstCall.status, 200);
    expect(firstCall.failed, isFalse);

    // Second round: the tool_result goes back through the preview, converted
    // to OpenAI's tool message, without calling any other path.
    responder.on(ModelPluginSite.qoder, (request) async* {
      expect(request.site, ModelPluginSite.qoder);
      final messages = _asMapList(request.body['messages']);
      final assistant = messages.singleWhere(
        (message) => message['role'] == 'assistant',
      );
      final toolCalls = _asMapList(assistant['tool_calls']);
      expect(toolCalls.single['id'], 'call_read_1');
      expect(_asMap(toolCalls.single['function'])['name'], 'Read');
      expect(
        jsonDecode(_asMap(toolCalls.single['function'])['arguments'] as String),
        {'file_path': '中文.txt', 'offset': 1},
      );
      final tool = messages.singleWhere((message) => message['role'] == 'tool');
      expect(tool['tool_call_id'], 'call_read_1');
      expect(tool['content'], '文件内容');
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '读取完成：'},
          ),
        ),
      );
      yield utf8.encode(
        _sse(_chunk(model: 'qoder-preview-chat', delta: {'content': '文件内容'})),
      );
      yield utf8.encode(
        _sse(
          _chunk(model: 'qoder-preview-chat', delta: {}, finishReason: 'stop'),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            choices: const [],
            usage: {
              'prompt_tokens': 60,
              'completion_tokens': 5,
              'total_tokens': 65,
            },
          ),
        ),
      );
      yield utf8.encode('data: [DONE]\n\n');
    });

    final second = await _post(
      url,
      request(
        model: '@${qoder.id}/qoder-preview-chat',
        messages: [
          {'role': 'user', 'content': '请读取文件'},
          {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': '第一段：你好'},
              {
                'type': 'tool_use',
                'id': 'call_read_1',
                'name': 'Read',
                'input': {'file_path': '中文.txt', 'offset': 1},
              },
            ],
          },
          {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'call_read_1',
                'content': '文件内容',
              },
            ],
          },
        ],
      ),
    );
    expect(second.status, 200);
    final secondText = [
      for (final event in second.data)
        if (event['type'] == 'content_block_delta' &&
            _asMap(event['delta'])['type'] == 'text_delta')
          _asMap(event['delta'])['text'] as String,
    ].join();
    expect(secondText, '读取完成：文件内容');
    final secondDelta = second.data.singleWhere(
      (event) => event['type'] == 'message_delta',
    );
    expect(_asMap(secondDelta['delta'])['stop_reason'], 'end_turn');
    expect(_asMap(secondDelta['usage']), {
      'input_tokens': 60,
      'output_tokens': 5,
    });
    expect(responder.calls, 2);

    ledger.flush();
    final calls = await ledger.ofSession(session);
    expect(calls, hasLength(2));
    expect(calls.last.input, 60);
    expect(calls.last.output, 5);
    expect(calls.last.stopReason, 'end_turn');
    expect(calls.last.provider, qoder.id);
    expect(calls.last.providerName, 'Qoder（社区插件）');
    expect(cn.id, pluginPreviewQoderCnId);
  });

  test('qoder-cn 端到端：独立站点、中文流式与项目输入不能注入预览通道', () async {
    final cn = providers.provider(pluginPreviewQoderCnId)!;
    expect(cn.name, 'Qoder CN（社区插件）');
    expect(
      providers.proxyModelRefs,
      contains('@${cn.id}/qoder-cn-preview-chat'),
    );

    responder.on(ModelPluginSite.qoderCn, (request) async* {
      expect(request.site, ModelPluginSite.qoderCn);
      expect(request.model, 'qoder-cn-preview-chat');
      // Only converted Messages fields reach the simulated channel: no
      // project-supplied endpoint, token, headers, or arbitrary execution.
      for (final injected in [
        'endpoint',
        'base_url',
        'baseUrl',
        'api_key',
        'apiKey',
        'headers',
        'authorization',
        'secret',
        'project_secret',
      ]) {
        expect(request.body.containsKey(injected), isFalse, reason: injected);
      }
      expect(request.body['model'], 'qoder-cn-preview-chat');
      expect(request.body['stream'], isTrue);
      expect(cn.baseUrl, 'https://baocode-plugin-preview.invalid/v1');
      final secondEvent = _sse(
        _chunk(model: 'qoder-cn-preview-chat', delta: {'content': '中文第二段'}),
      );
      final pieces = _splitInside(secondEvent, '文', 2);
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-cn-preview-chat',
            delta: {'role': 'assistant', 'content': '第一段'},
          ),
        ),
      );
      for (final piece in pieces) {
        yield piece;
      }
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-cn-preview-chat',
            delta: {},
            finishReason: 'stop',
          ),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-cn-preview-chat',
            choices: const [],
            usage: {
              'prompt_tokens': 11,
              'completion_tokens': 7,
              'total_tokens': 18,
            },
          ),
        ),
      );
      yield utf8.encode('data: [DONE]\n\n');
    });

    final answer = await _post(await _messagesUrl(proxy, cn.id), {
      ...request(model: '@${cn.id}/qoder-cn-preview-chat', toolList: const []),
      'endpoint': 'http://127.0.0.1:9/v1',
      'base_url': 'http://127.0.0.1:9/v1',
      'headers': {'authorization': 'Bearer injected'},
      'api_key': 'sk-injected',
      'project_secret': 'must-not-leak',
    });
    expect(answer.status, 200);
    final text = [
      for (final event in answer.data)
        if (event['type'] == 'content_block_delta' &&
            _asMap(event['delta'])['type'] == 'text_delta')
          _asMap(event['delta'])['text'] as String,
    ].join();
    expect(text, '第一段中文第二段');
    final delta = answer.data.singleWhere(
      (event) => event['type'] == 'message_delta',
    );
    expect(_asMap(delta['usage']), {'input_tokens': 11, 'output_tokens': 7});
    expect(responder.calls, 1);
    expect(responder.requests.single.site, ModelPluginSite.qoderCn);

    ledger.flush();
    final call = (await ledger.ofSession(session)).single;
    expect(call.provider, pluginPreviewQoderCnId);
    expect(call.providerName, 'Qoder CN（社区插件）');
    expect(call.input, 11);
    expect(call.output, 7);
    expect(call.stopReason, 'end_turn');
  });

  test('只有 web_search 工具、带注入字段的预览请求仍由预览应答，不走内建搜索', () async {
    responder.on(ModelPluginSite.qoder, (request) async* {
      expect(request.site, ModelPluginSite.qoder);
      expect(request.body['model'], 'qoder-preview-chat');
      for (final injected in [
        'endpoint',
        'headers',
        'api_key',
        'web_search',
        'secret',
      ]) {
        expect(request.body.containsKey(injected), isFalse, reason: injected);
      }
      final bodyTools = _asMapList(request.body['tools']);
      expect(_asMap(bodyTools.single['function'])['name'], 'web_search');
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '预览应答'},
          ),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(model: 'qoder-preview-chat', delta: {}, finishReason: 'stop'),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            choices: const [],
            usage: {'prompt_tokens': 9, 'completion_tokens': 3},
          ),
        ),
      );
      yield utf8.encode('data: [DONE]\n\n');
    });

    final answer = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      {
        ...request(
          model: '@$pluginPreviewQoderId/qoder-preview-chat',
          toolList: const [
            {'type': 'web_search_20250305', 'name': 'web_search'},
          ],
        ),
        'endpoint': 'http://127.0.0.1:9/v1',
        'headers': {'x-api-key': 'injected'},
        'api_key': 'sk-injected',
        'secret': 'must-not-leak',
      },
    );
    expect(answer.status, 200);
    expect(answer.text, contains('预览应答'));
    expect(
      answer.data.any(
        (event) =>
            _asMap(event['content_block'] ?? const {})['type'] ==
            'server_tool_use',
      ),
      isFalse,
    );
    expect(responder.calls, 1);
  });

  test('预览错误脱敏、不泄露原始异常/地址/令牌，且不重试', () async {
    final logs = <String>[];
    final originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalPrint);

    const secretMessage =
        'raw https://secret.example/v1?token=sk-secret 项目机密应该被隐藏';
    responder.on(ModelPluginSite.qoder, (_) => throw StateError(secretMessage));
    final failed = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(failed.status, 502);
    expect(failed.text, contains(pluginPreviewFailedMessage));
    for (final raw in ['secret', 'https://', 'sk-secret', '项目机密', 'raw']) {
      expect(failed.text, isNot(contains(raw)), reason: raw);
    }
    expect(responder.calls, 1);

    // A channel error after content started becomes a sanitized Anthropic
    // error event, not a raw exception, and still does not retry.
    responder.on(ModelPluginSite.qoderCn, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-cn-preview-chat',
            delta: {'role': 'assistant', 'content': '部分'},
          ),
        ),
      );
      throw StateError(secretMessage);
    });
    final broken = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderCnId),
      request(model: '@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(broken.status, 200);
    expect(broken.text, contains('部分'));
    expect(broken.text, contains(pluginPreviewFailedMessage));
    for (final raw in ['secret', 'https://', 'sk-secret', '项目机密', 'raw']) {
      expect(broken.text, isNot(contains(raw)), reason: raw);
    }
    final errorEvent = broken.data.singleWhere(
      (event) => event['type'] == 'error',
    );
    expect(_asMap(errorEvent['error'])['message'], pluginPreviewFailedMessage);
    expect(
      broken.data.any((event) => event['type'] == 'message_stop'),
      isFalse,
    );
    expect(responder.calls, 2);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(responder.calls, 2);
    expect(logs.join('\n'), isNot(contains('secret')));
    expect(logs.join('\n'), isNot(contains('项目机密')));
  });

  test('回归：真实 AnthropicClient 非零重试在首段前/后预览失败均不重试不重发', () async {
    final endpoint = await proxy.endpoint(pluginPreviewQoderId);
    final client = AnthropicClient(
      ApiConfig(
        baseUrl: endpoint.baseUrl,
        authToken: endpoint.token,
        maxRetries: 1,
      ),
    );
    Future<
      ({
        ApiError? error,
        List<Map<String, Object?>> events,
        List<RetryInfo> retries,
      })
    >
    ask() async {
      final events = <Map<String, Object?>>[];
      final retries = <RetryInfo>[];
      ApiError? error;
      try {
        await for (final event in client.stream(
          ModelRequest(
            request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
            headers: const {'x-claude-code-request-class': 'main'},
          ),
          onRetry: retries.add,
        )) {
          events.add(event);
        }
      } on ApiError catch (caught) {
        error = caught;
      }
      return (error: error, events: events, retries: retries);
    }

    const secretBefore =
        'PREVIEW_RETRY_SECRET_BEFORE https://secret.example/?token=sk-before';
    responder.on(ModelPluginSite.qoder, (_) => throw StateError(secretBefore));
    final before = await ask();
    expect(before.error, isA<ApiError>());
    expect(before.error!.retryable, isFalse);
    expect(before.error!.status, 502);
    expect(before.error!.type, 'api_error');
    expect(before.error!.message, pluginPreviewFailedMessage);
    expect(before.error.toString(), isNot(contains('PREVIEW_RETRY_SECRET')));
    expect(before.error.toString(), isNot(contains('secret.example')));
    expect(before.error.toString(), isNot(contains('sk-before')));
    expect(before.events, isEmpty);
    expect(before.retries, isEmpty);
    expect(responder.calls, 1);

    const secretAfter =
        'PREVIEW_RETRY_SECRET_AFTER https://secret.example/?token=sk-after';
    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '首段'},
          ),
        ),
      );
      throw StateError(secretAfter);
    });
    final after = await ask();
    expect(after.error, isA<ApiError>());
    expect(after.error!.retryable, isFalse);
    expect(after.error!.type, 'plugin_preview_error');
    expect(after.error!.status, isNull);
    expect(after.error!.message, pluginPreviewFailedMessage);
    expect(after.error.toString(), isNot(contains('PREVIEW_RETRY_SECRET')));
    expect(after.error.toString(), isNot(contains('secret.example')));
    expect(after.error.toString(), isNot(contains('sk-after')));
    expect(
      after.events.any((event) => event['type'] == 'stream_restart'),
      isFalse,
    );
    expect(
      after.events.any((event) => event['type'] == 'message_stop'),
      isFalse,
    );
    expect(
      after.events.any((event) => event['type'] == 'message_start'),
      isTrue,
    );
    expect(after.retries, isEmpty);
    expect(responder.calls, 2);

    ledger.flush();
    final calls = await ledger.ofSession(session);
    expect(calls, hasLength(2));
    expect(calls.first.status, 502);
    expect(calls.first.failed, isTrue);
    expect(calls.first.error, pluginPreviewFailedMessage);
    expect(calls.last.status, 200);
    expect(calls.last.failed, isTrue);
    expect(calls.last.error, pluginPreviewFailedMessage);
  });

  test('严格流式终止：空流、仅 [DONE]、截断、畸形 UTF-8/JSON 与异常帧都脱敏失败', () async {
    final url = await _messagesUrl(proxy, pluginPreviewQoderId);
    final ref = '@$pluginPreviewQoderId/qoder-preview-chat';

    responder.on(ModelPluginSite.qoder, (_) async* {});
    final empty = await _post(url, request(model: ref));
    expect(empty.status, 502);
    expect(empty.text, contains(pluginPreviewFailedMessage));
    expect(empty.data, isEmpty);

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode('data: [DONE]\n\n');
    });
    final onlyDone = await _post(url, request(model: ref));
    expect(onlyDone.status, 502);
    expect(onlyDone.text, contains(pluginPreviewFailedMessage));
    expect(onlyDone.data, isEmpty);

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '被截断'},
          ),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(model: 'qoder-preview-chat', delta: {}, finishReason: 'stop'),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            choices: const [],
            usage: {'prompt_tokens': 3, 'completion_tokens': 2},
          ),
        ),
      );
    });
    final truncated = await _post(url, request(model: ref));
    expect(truncated.status, 200);
    expect(truncated.text, contains('被截断'));
    expect(truncated.text, contains(pluginPreviewFailedMessage));
    expect(
      truncated.data.any((event) => event['type'] == 'message_stop'),
      isFalse,
    );
    expect(
      truncated.data.any((event) => event['type'] == 'message_delta'),
      isTrue,
    );
    final truncError = truncated.data.singleWhere(
      (event) => event['type'] == 'error',
    );
    expect(_asMap(truncError['error'])['message'], pluginPreviewFailedMessage);

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '好'},
          ),
        ),
      );
      yield const [0xff, 0xfe];
    });
    final badUtf8 = await _post(url, request(model: ref));
    expect(badUtf8.status, 200);
    expect(badUtf8.text, contains('好'));
    expect(badUtf8.text, contains(pluginPreviewFailedMessage));
    expect(
      badUtf8.data.any((event) => event['type'] == 'message_stop'),
      isFalse,
    );
    expect(badUtf8.data.any((event) => event['type'] == 'error'), isTrue);

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode('data: {"broken"\n\n');
    });
    final malformed = await _post(url, request(model: ref));
    expect(malformed.status, 502);
    expect(malformed.text, contains(pluginPreviewFailedMessage));

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode('event: ping\n\n');
    });
    final anomalous = await _post(url, request(model: ref));
    expect(anomalous.status, 502);
    expect(anomalous.text, contains(pluginPreviewFailedMessage));

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode('data: {"choices":"bad"}\n\n');
    });
    final badChoices = await _post(url, request(model: ref));
    expect(badChoices.status, 502);
    expect(badChoices.text, contains(pluginPreviewFailedMessage));

    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode('data: []\n\n');
    });
    final badShape = await _post(url, request(model: ref));
    expect(badShape.status, 502);
    expect(badShape.text, contains(pluginPreviewFailedMessage));

    expect(responder.calls, 8);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(responder.calls, 8);
  });

  test('回归：成功首段后遇含敏感原文的 JSON error 帧即脱敏失败，不完成、不重试、不 trace', () async {
    final logs = <String>[];
    final originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalPrint);
    ledger.trace = true;

    const secretPrompt = 'FIRST_PROMPT_SECRET_EFGH';
    const secretError =
        'ERROR_FRAME_SECRET_ABCD https://secret.example/v1?token=sk-error-frame';
    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '首段成功'},
          ),
        ),
      );
      yield utf8.encode(
        'data: ${jsonEncode({
          'error': {'message': secretError, 'type': 'server_error'},
        })}\n\n',
      );
      yield utf8.encode('data: [DONE]\n\n');
    });

    final answer = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      request(
        model: '@$pluginPreviewQoderId/qoder-preview-chat',
        messages: [
          {'role': 'user', 'content': secretPrompt},
        ],
      ),
    );
    expect(answer.status, 200);
    expect(answer.text, contains('首段成功'));
    expect(answer.text, contains(pluginPreviewFailedMessage));
    final errors = [
      for (final event in answer.data)
        if (event['type'] == 'error') event,
    ];
    expect(errors, hasLength(1));
    expect(
      _asMap(errors.single['error'])['message'],
      pluginPreviewFailedMessage,
    );
    expect(
      answer.data.any((event) => event['type'] == 'message_stop'),
      isFalse,
    );
    for (final raw in [
      'ERROR_FRAME_SECRET',
      'secret.example',
      'sk-error-frame',
      secretPrompt,
      'raw',
    ]) {
      expect(answer.text, isNot(contains(raw)), reason: raw);
    }
    expect(responder.calls, 1);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(responder.calls, 1);

    ledger.flush();
    final call = (await ledger.ofSession(session)).single;
    expect(call.traceId, isNull);
    expect(await ledger.traceOf(call), isNull);
    expect(storage.traces, isEmpty);
    expect(ledger.traced, 0);
    expect(call.status, 200);
    expect(call.error, pluginPreviewFailedMessage);
    expect(call.failed, isTrue);
    final kept = storage.lines.values.expand((lines) => lines).join('\n');
    for (final raw in [
      'ERROR_FRAME_SECRET',
      'secret.example',
      'sk-error-frame',
      secretPrompt,
    ]) {
      expect(kept, isNot(contains(raw)), reason: raw);
    }
    expect(logs.join('\n'), isNot(contains('ERROR_FRAME_SECRET')));
    expect(logs.join('\n'), isNot(contains('secret.example')));
  });

  test('[DONE] 后立即停止读取并取消订阅，不等待通道关闭', () async {
    final cancelled = Completer<void>();
    late final StreamController<List<int>> channel;
    channel = StreamController<List<int>>(
      onListen: () {
        channel.add(
          utf8.encode(
            _sse(
              _chunk(
                model: 'qoder-preview-chat',
                delta: {'role': 'assistant', 'content': '已完成'},
              ),
            ),
          ),
        );
        channel.add(
          utf8.encode(
            _sse(
              _chunk(
                model: 'qoder-preview-chat',
                delta: {},
                finishReason: 'stop',
              ),
            ),
          ),
        );
        channel.add(
          utf8.encode(
            'data: ${jsonEncode({
              'usage': {'prompt_tokens': 4, 'completion_tokens': 2},
            })}\n\n',
          ),
        );
        channel.add(utf8.encode('data: [DONE]\n\n'));
        // Never closed on purpose.
      },
      onCancel: () {
        if (!cancelled.isCompleted) cancelled.complete();
      },
    );
    responder.on(ModelPluginSite.qoder, (_) => channel.stream);

    final answer = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    ).timeout(const Duration(seconds: 5));
    expect(answer.status, 200);
    expect(answer.text, contains('已完成'));
    expect(answer.data.last['type'], 'message_stop');
    expect(
      answer.data.where((event) => event['type'] == 'message_stop'),
      hasLength(1),
    );
    expect(answer.data.any((event) => event['type'] == 'error'), isFalse);
    await cancelled.future.timeout(const Duration(seconds: 5));
    expect(channel.hasListener, isFalse);
    expect(responder.calls, 1);

    ledger.flush();
    final call = (await ledger.ofSession(session)).single;
    expect(call.input, 4);
    expect(call.output, 2);
    expect(call.failed, isFalse);
    expect(call.status, 200);
  });

  test('禁用、启用与解绑后刷新只读快照，旧快照身份失效', () async {
    final localResponder = _ScriptedResponder();
    final localRegistry = PluginPreviewRegistry(
      responder: localResponder,
      catalogs: const {
        ModelPluginSite.qoder: _qoderCatalog,
        ModelPluginSite.qoderCn: _cnCatalog,
      },
    );
    final first = localRegistry.memorySelection();
    addTearDown(first.dispose);
    final firstProxy = _proxyFor(first, preview: localRegistry);
    addTearDown(firstProxy.close);
    final oldQoder = first.provider(pluginPreviewQoderId)!;
    expect(localRegistry.bindingFor(oldQoder), isNotNull);

    localResponder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': 'ok'},
          ),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(model: 'qoder-preview-chat', delta: {}, finishReason: 'stop'),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            choices: const [],
            usage: {'prompt_tokens': 1, 'completion_tokens': 1},
          ),
        ),
      );
      yield utf8.encode('data: [DONE]\n\n');
    });

    localRegistry.disable(ModelPluginSite.qoder);
    expect(localRegistry.providerFor(ModelPluginSite.qoder), isNull);
    final disabled = await _post(
      await _messagesUrl(firstProxy, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(disabled.status, 404);
    expect(disabled.text, contains(pluginPreviewUnavailableMessage));
    expect(localResponder.calls, 0);

    final afterDisable = localRegistry.memorySelection();
    addTearDown(afterDisable.dispose);
    expect(afterDisable.provider(pluginPreviewQoderId), isNull);
    expect(afterDisable.enabled.map((provider) => provider.id), [
      pluginPreviewQoderCnId,
    ]);
    expect(
      afterDisable.proxyModelRefs.where(
        (ref) => parseModelRef(ref)?.provider == pluginPreviewQoderId,
      ),
      isEmpty,
    );

    localRegistry.enable(ModelPluginSite.qoder);
    expect(localRegistry.providerFor(ModelPluginSite.qoder), isNull);
    final reenabled = localRegistry.memorySelection();
    addTearDown(reenabled.dispose);
    final newQoder = reenabled.provider(pluginPreviewQoderId)!;
    expect(newQoder, isNot(same(oldQoder)));
    expect(
      reenabled.proxyModelRefs,
      contains('@$pluginPreviewQoderId/qoder-preview-chat'),
    );

    final stale = await _post(
      await _messagesUrl(firstProxy, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(stale.status, 404);
    expect(stale.text, contains(pluginPreviewUnavailableMessage));
    expect(localResponder.calls, 0);

    final renewedProxy = _proxyFor(reenabled, preview: localRegistry);
    addTearDown(renewedProxy.close);
    final ok = await _post(
      await _messagesUrl(renewedProxy, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(ok.status, 200);
    expect(ok.text, contains('message_stop'));
    expect(localResponder.calls, 1);

    localRegistry.unbind(ModelPluginSite.qoder);
    final afterUnbind = localRegistry.memorySelection();
    addTearDown(afterUnbind.dispose);
    expect(afterUnbind.provider(pluginPreviewQoderId), isNull);
    expect(
      afterUnbind.proxyModelRefs.where(
        (ref) => parseModelRef(ref)?.provider == pluginPreviewQoderId,
      ),
      isEmpty,
    );
    final unbound = await _post(
      await _messagesUrl(renewedProxy, pluginPreviewQoderId),
      request(model: '@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(unbound.status, 404);
    expect(unbound.text, contains(pluginPreviewUnavailableMessage));
    expect(localResponder.calls, 1);
  });

  test('开启 UsageTrace 时预览不记录原始请求/流与异常，只保留 token 用量', () async {
    final logs = <String>[];
    final originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalPrint);
    ledger.trace = true;

    const secretPrompt = 'TRACE_PROMPT_SECRET_123';
    const secretOutput = 'TRACE_OUTPUT_SECRET_456';
    const secretError =
        'TRACE_ERROR_SECRET_789 https://secret.example/v1?token=sk-trace';
    responder.on(ModelPluginSite.qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': secretOutput},
          ),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(model: 'qoder-preview-chat', delta: {}, finishReason: 'stop'),
        ),
      );
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            choices: const [],
            usage: {'prompt_tokens': 12, 'completion_tokens': 5},
          ),
        ),
      );
      yield utf8.encode('data: [DONE]\n\n');
    });
    final ok = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      request(
        model: '@$pluginPreviewQoderId/qoder-preview-chat',
        messages: [
          {'role': 'user', 'content': secretPrompt},
        ],
      ),
    );
    expect(ok.status, 200);
    expect(ok.text, contains(secretOutput));
    ledger.flush();
    final call = (await ledger.ofSession(session)).single;
    expect(call.input, 12);
    expect(call.output, 5);
    expect(call.traceId, isNull);
    expect(await ledger.traceOf(call), isNull);
    expect(storage.traces, isEmpty);
    expect(ledger.traced, 0);
    final firstKept = storage.lines.values.expand((lines) => lines).join('\n');
    for (final secret in [secretPrompt, secretOutput, 'sk-upstream', 'tok']) {
      expect(firstKept, isNot(contains(secret)), reason: secret);
    }

    responder.on(ModelPluginSite.qoder, (_) => throw StateError(secretError));
    final failed = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      request(
        model: '@$pluginPreviewQoderId/qoder-preview-chat',
        messages: [
          {'role': 'user', 'content': secretPrompt},
        ],
      ),
    );
    expect(failed.status, 502);
    expect(failed.text, contains(pluginPreviewFailedMessage));
    for (final raw in [
      'TRACE_ERROR_SECRET',
      'https://',
      'sk-trace',
      secretPrompt,
      'raw',
    ]) {
      expect(failed.text, isNot(contains(raw)), reason: raw);
    }
    ledger.flush();
    final calls = await ledger.ofSession(session);
    expect(calls, hasLength(2));
    final failure = calls.last;
    expect(failure.traceId, isNull);
    expect(failure.error, pluginPreviewFailedMessage);
    expect(await ledger.traceOf(failure), isNull);
    expect(storage.traces, isEmpty);
    expect(ledger.traced, 0);
    final allKept = storage.lines.values.expand((lines) => lines).join('\n');
    for (final raw in [
      'TRACE_ERROR_SECRET',
      'sk-trace',
      'secret.example',
      secretPrompt,
      secretOutput,
    ]) {
      expect(allKept, isNot(contains(raw)), reason: raw);
    }
    expect(logs.join('\n'), isNot(contains('TRACE_ERROR_SECRET')));
    expect(logs.join('\n'), isNot(contains('secret.example')));
    expect(responder.calls, 2);
  });

  test('客户端断开/取消传播到模拟通道，不自动重发', () async {
    final firstChunk = _sse(
      _chunk(
        model: 'qoder-preview-chat',
        delta: {'role': 'assistant', 'content': '开始'},
      ),
    );
    final cancelled = Completer<void>();
    late final StreamController<List<int>> channel;
    channel = StreamController<List<int>>(
      onListen: () {
        // Keep the simulated channel open after its first event, as a slow
        // model would.
        channel.add(utf8.encode(firstChunk));
      },
      onCancel: () {
        if (!cancelled.isCompleted) cancelled.complete();
      },
    );
    responder.on(ModelPluginSite.qoder, (_) => channel.stream);

    final client = HttpClient();
    final asked = await client.postUrl(
      await _messagesUrl(proxy, pluginPreviewQoderId),
    );
    asked.headers
      ..set('authorization', 'Bearer tok')
      ..set('x-claude-code-request-class', 'main')
      ..contentType = ContentType.json;
    asked.write(
      jsonEncode(request(model: '@$pluginPreviewQoderId/qoder-preview-chat')),
    );
    final answer = await asked.close();
    expect(answer.statusCode, 200);
    await answer.first;
    expect(ledger.underway(session), hasLength(1));

    // Claude Code gives up: the socket closes, and the simulated channel is
    // cancelled rather than read to the end or retried.
    client.close(force: true);
    await cancelled.future.timeout(const Duration(seconds: 5));
    for (var i = 0; i < 200 && ledger.underway(session).isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ledger.underway(session), isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(responder.calls, 1);
    expect(channel.hasListener, isFalse);

    ledger.flush();
    final call = (await ledger.ofSession(session)).single;
    expect(call.cancelled, isTrue);
    expect(call.failed, isFalse);
    expect(call.status, UsageCall.cancelledStatus);
    expect(call.error, isNull);
  });
}
