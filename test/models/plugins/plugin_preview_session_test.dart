import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/plugins/plugin_preview_host.dart';
import 'package:baocode/models/plugins/plugin_preview_session.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _qoder = ModelPluginSite.qoder;
const _cn = ModelPluginSite.qoderCn;
const _authPurpose = PluginOfflinePurpose.simulatedAuth;
const _patPurpose = PluginOfflinePurpose.simulatedPat;
const _catalogPurpose = PluginOfflinePurpose.simulatedCatalog;

final PluginOfflinePackage _fixturePackage = PluginOfflinePackage(
  name: modelPluginPackageName,
  version: '0.2.109',
  digest: '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
);

final String? _testNode = () {
  final raw = Platform.environment['BAOCODE_TEST_NODE']?.trim();
  return raw == null || raw.isEmpty ? null : raw;
}();

class _Clock {
  _Clock(this.now);

  DateTime now;

  DateTime call() => now;

  int get millis => now.millisecondsSinceEpoch;

  void advance(Duration duration) {
    now = now.add(duration);
  }
}

class _FakeChannel implements PluginPreviewChannel {
  _FakeChannel({PluginOfflineResult? result}) {
    if (result != null) complete(result);
  }

  final Completer<PluginOfflineResult> _result =
      Completer<PluginOfflineResult>();
  final Completer<void> started = Completer<void>();
  int cancelCalls = 0;

  void complete(PluginOfflineResult result) {
    if (!_result.isCompleted) _result.complete(result);
  }

  void fail(Object error, [StackTrace? stack]) {
    if (!_result.isCompleted) _result.completeError(error, stack);
  }

  @override
  Future<PluginOfflineResult> run() {
    if (!started.isCompleted) started.complete();
    return _result.future;
  }

  @override
  void cancel() {
    cancelCalls++;
  }
}

class _ChannelScript {
  final List<({ModelPluginSite site, PluginOfflinePurpose purpose})> opened =
      [];
  final Map<String, List<_FakeChannel>> _queued = {};

  static String _key(ModelPluginSite site, PluginOfflinePurpose purpose) =>
      '${site.wireName}:${purpose.wireName}';

  void enqueue(
    ModelPluginSite site,
    PluginOfflinePurpose purpose,
    _FakeChannel channel,
  ) {
    _queued.putIfAbsent(_key(site, purpose), () => []).add(channel);
  }

  PluginPreviewChannel call(
    ModelPluginSite site,
    PluginOfflinePurpose purpose,
  ) {
    opened.add((site: site, purpose: purpose));
    final queue = _queued[_key(site, purpose)];
    if (queue == null || queue.isEmpty) {
      throw StateError(
        'unexpected channel for ${site.wireName}/${purpose.wireName}',
      );
    }
    return queue.removeAt(0);
  }

  int count(ModelPluginSite site, PluginOfflinePurpose purpose) => opened
      .where((entry) => entry.site == site && entry.purpose == purpose)
      .length;
}

PluginOfflineAuthResult _authResult(
  ModelPluginSite site,
  _Clock clock, {
  String? uid,
  Duration ttl = const Duration(hours: 1),
  String? token,
  String? identityUid,
  bool withIdentity = true,
}) {
  final id = uid ?? 'fixture-${site.wireName}';
  return PluginOfflineAuthResult(
    site: site,
    uid: id,
    expiresAtMillis: clock.millis + ttl.inMilliseconds,
    syntheticToken: token ?? 'synthetic-token-${site.wireName}',
    identity: withIdentity
        ? PluginOfflineIdentity(
            uid: identityUid ?? id,
            label: 'Fixture ${site.wireName}',
          )
        : null,
  );
}

PluginOfflineCatalogResult _catalogResult(
  ModelPluginSite site,
  List<PluginOfflineCatalogModel> models,
) => PluginOfflineCatalogResult(site: site, models: models);

PluginOfflineCatalogModel _model(String id, [String? name]) =>
    PluginOfflineCatalogModel(id: id, name: name ?? 'Model $id');

typedef _Turn = Stream<List<int>> Function(PluginPreviewRequest request);

class _ScriptedResponder implements PluginPreviewResponder {
  final Map<ModelPluginSite, List<_Turn>> _turns = {
    for (final site in ModelPluginSite.values) site: [],
  };
  final List<PluginPreviewRequest> requests = [];

  void on(ModelPluginSite site, _Turn turn) => _turns[site]!.add(turn);

  @override
  Stream<List<int>> respond(PluginPreviewRequest request) {
    requests.add(request);
    final queue = _turns[request.site];
    if (queue == null || queue.isEmpty) {
      throw StateError(
        'unexpected preview request ${request.site.wireName} '
        'raw https://secret.example/v1?token=sk-secret',
      );
    }
    return queue.removeAt(0)(request);
  }
}

String _sse(Map<String, Object?> chunk) => 'data: ${jsonEncode(chunk)}\n\n';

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

Stream<List<int>> _textTurn(String model, String text) async* {
  yield utf8.encode(
    _sse(_chunk(model: model, delta: {'role': 'assistant', 'content': text})),
  );
  yield utf8.encode(
    _sse(_chunk(model: model, delta: {}, finishReason: 'stop')),
  );
  yield utf8.encode(
    _sse(
      _chunk(
        model: model,
        choices: const [],
        usage: {
          'prompt_tokens': 10,
          'completion_tokens': 4,
          'total_tokens': 14,
        },
      ),
    ),
  );
  yield utf8.encode('data: [DONE]\n\n');
}

Map<String, Object?> _decodeData(String line) =>
    (jsonDecode(line.substring(6)) as Map).cast<String, Object?>();

Map<String, Object?> _request(String model) => {
  'model': model,
  'stream': true,
  'max_tokens': 64,
  'messages': [
    {'role': 'user', 'content': '请预览'},
  ],
};

typedef _ProxyAnswer = ({
  int status,
  String text,
  List<Map<String, Object?>> data,
});

class _LoopbackHttp extends HttpOverrides {}

Future<HttpClientRequest> _loopbackPost(HttpClient client, Uri url) async {
  expect(url.scheme, 'http');
  expect(url.host, InternetAddress.loopbackIPv4.address);
  client.findProxy = (_) => 'DIRECT';
  return (await client.postUrl(url))..followRedirects = false;
}

Future<_ProxyAnswer> _post(Uri url, Map<String, Object?> body) async {
  final client = _LoopbackHttp().createHttpClient(null);
  try {
    final request = await _loopbackPost(client, url);
    request.headers
      ..set('authorization', 'Bearer tok')
      ..set('x-claude-code-request-class', 'main')
      ..contentType = ContentType.json;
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
  ModelProviders selection,
  PluginPreviewRegistry registry,
) => ModelProxy(
  provider: selection.provider,
  key: (_) async => 'sk-upstream',
  findProxy: (_) => 'DIRECT',
  pluginPreview: registry,
  token: 'tok',
);

Future<ModelProxy> _openProxy(
  ModelProviders selection,
  PluginPreviewRegistry registry,
) async {
  final proxy = _proxyFor(selection, registry);
  addTearDown(() async {
    await proxy.close();
    selection.dispose();
  });
  return proxy;
}

void _expectEmptySelection(PluginPreviewSession session) {
  final selection = session.memorySelection();
  expect(selection.providers, isEmpty);
  expect(selection.proxyModelRefs, isEmpty);
  selection.dispose();
}

Future<PluginAccountSnapshot> _loginPat(
  PluginPreviewSession session,
  ModelPluginSite site,
) => session.login(site, method: PluginPreviewLoginMethod.pat);

Future<void> _eventually(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition was not met in time');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

Future<Process> _spawnFixture(
  String node,
  String script,
  Directory workDirectory,
) => Process.start(
  node,
  <String>[script],
  workingDirectory: workDirectory.path,
  environment: Platform.isWindows
      ? <String, String>{
          'SystemRoot':
              Platform.environment['SystemRoot'] ??
              Platform.environment['WINDIR'] ??
              r'C:\Windows',
          'TEMP': workDirectory.path,
          'TMP': workDirectory.path,
        }
      : <String, String>{
          'HOME': workDirectory.path,
          'TMPDIR': workDirectory.path,
          'LANG': 'C',
        },
  includeParentEnvironment: false,
  runInShell: false,
);

class _FixtureOfflineResponder implements PluginOfflineResponder {
  _FixtureOfflineResponder({required this.expiresAtMillis});

  final int expiresAtMillis;

  String _uid(ModelPluginSite site) => 'fixture-user-${site.wireName}';

  @override
  FutureOr<PluginOfflinePollStatus> poll({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
    required int pollIndex,
  }) => PluginOfflinePollStatus.approved;

  @override
  FutureOr<PluginOfflineSyntheticSession> exchange({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  }) => PluginOfflineSyntheticSession(
    uid: _uid(site),
    expiresAtMillis: expiresAtMillis,
    syntheticToken: 'synthetic-fixture-${site.wireName}',
  );

  @override
  FutureOr<PluginOfflineIdentity> identity({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  }) =>
      PluginOfflineIdentity(uid: _uid(site), label: 'Fixture ${site.wireName}');

  @override
  FutureOr<PluginOfflineCatalog> catalog({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  }) => const PluginOfflineCatalog(
    models: [
      PluginOfflineCatalogModel(id: 'fixture-model-1', name: 'Fixture 模型一'),
      PluginOfflineCatalogModel(id: 'fixture-model-2', name: 'Fixture 模型二'),
    ],
  );
}

void main() {
  test('登录不发布，显式同步后由真实 loopback ModelProxy 流式应答，双站独立', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock, uid: 'user-qoder')),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [
          _model('qoder-preview-chat', 'Qoder Preview'),
        ]),
      ),
    );
    script.enqueue(
      _cn,
      _authPurpose,
      _FakeChannel(result: _authResult(_cn, clock, uid: 'user-cn')),
    );
    script.enqueue(
      _cn,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_cn, [
          _model('qoder-cn-preview-chat', 'Qoder CN Preview'),
        ]),
      ),
    );

    _expectEmptySelection(session);
    expect(session.providerFor(_qoder), isNull);
    expect(session.providerFor(_cn), isNull);
    expect(
      () => session.registry.responder.respond(
        const PluginPreviewRequest(
          site: _qoder,
          model: 'qoder-preview-chat',
          body: {'model': 'qoder-preview-chat', 'stream': true},
        ),
      ),
      throwsA(
        isA<PluginPreviewSessionException>().having(
          (error) => error.message,
          'message',
          pluginPreviewUnavailableMessage,
        ),
      ),
    );
    expect(responder.requests, isEmpty);

    final qoderAccount = await session.login(_qoder);
    expect(qoderAccount.status, PluginAccountStatus.connected);
    expect(qoderAccount.failure, isNull);
    expect(qoderAccount.modelsSynced, isFalse);
    expect(script.count(_qoder, _authPurpose), 1);
    expect(script.count(_qoder, _catalogPurpose), 0);
    _expectEmptySelection(session);
    expect(session.providerFor(_qoder), isNull);
    expect(responder.requests, isEmpty);

    expect(await session.syncCatalog(_qoder), isTrue);
    expect(script.count(_qoder, _catalogPurpose), 1);
    final selection = session.memorySelection();
    final qoderProvider = session.providerFor(_qoder);
    expect(qoderProvider, isNotNull);
    expect(qoderProvider!.id, pluginPreviewQoderId);
    expect(qoderProvider.enabledModels.map((model) => model.id), [
      'qoder-preview-chat',
    ]);
    expect(selection.provider(pluginPreviewQoderId), same(qoderProvider));
    expect(selection.provider(pluginPreviewQoderCnId), isNull);
    expect(selection.proxyModelRefs, [
      '@$pluginPreviewQoderId/qoder-preview-chat',
    ]);

    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', 'Qoder 模拟应答'));
    final proxy = await _openProxy(selection, session.registry);
    final qoderAnswer = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(qoderAnswer.status, 200);
    expect(qoderAnswer.text, contains('Qoder 模拟应答'));
    expect(qoderAnswer.data.last['type'], 'message_stop');
    expect(responder.requests, hasLength(1));
    expect(responder.requests.single.site, _qoder);
    expect(responder.requests.single.model, 'qoder-preview-chat');
    expect(responder.requests.single.body['model'], 'qoder-preview-chat');
    expect(responder.requests.single.body['stream'], isTrue);

    final cnRejected = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(cnRejected.status, 404);
    expect(responder.requests, hasLength(1));

    final cnAccount = await session.login(_cn);
    expect(cnAccount.status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_cn), isTrue);
    expect(session.snapshot(_qoder).status, PluginAccountStatus.connected);
    expect(session.snapshot(_qoder).failure, isNull);
    final both = session.memorySelection();
    expect(both.provider(pluginPreviewQoderId), isNotNull);
    expect(both.provider(pluginPreviewQoderCnId), isNotNull);
    expect(
      both.proxyModelRefs,
      containsAll([
        '@$pluginPreviewQoderId/qoder-preview-chat',
        '@$pluginPreviewQoderCnId/qoder-cn-preview-chat',
      ]),
    );

    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', 'Qoder 双站往返'));
    responder.on(_cn, (_) => _textTurn('qoder-cn-preview-chat', 'CN 模拟应答'));
    final bothProxy = await _openProxy(both, session.registry);
    final bothQoder = await _post(
      await _messagesUrl(bothProxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(bothQoder.status, 200);
    expect(bothQoder.text, contains('Qoder 双站往返'));
    final bothCn = await _post(
      await _messagesUrl(bothProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(bothCn.status, 200);
    expect(bothCn.text, contains('CN 模拟应答'));
    expect(responder.requests.map((request) => request.site), [
      _qoder,
      _qoder,
      _cn,
    ]);
  });

  test('重新同步与断开一站不影响另一站，旧选择身份失效', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _cn,
      _authPurpose,
      _FakeChannel(result: _authResult(_cn, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    script.enqueue(
      _cn,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_cn, [_model('qoder-cn-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    expect((await session.login(_cn)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_cn), isTrue);

    final first = session.memorySelection();
    final firstProxy = await _openProxy(first, session.registry);
    expect(first.provider(pluginPreviewQoderId), isNotNull);
    expect(first.provider(pluginPreviewQoderCnId), isNotNull);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [
          _model('qoder-preview-chat'),
          _model('qoder-preview-extra'),
        ]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    expect(session.snapshot(_cn).status, PluginAccountStatus.connected);
    expect(session.snapshot(_cn).failure, isNull);
    final second = session.memorySelection();
    expect(
      second
          .provider(pluginPreviewQoderId)!
          .enabledModels
          .map((model) => model.id),
      ['qoder-preview-chat', 'qoder-preview-extra'],
    );
    expect(
      second
          .provider(pluginPreviewQoderCnId)!
          .enabledModels
          .map((model) => model.id),
      ['qoder-cn-preview-chat'],
    );

    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', '新 Qoder'));
    responder.on(_cn, (_) => _textTurn('qoder-cn-preview-chat', '隔离 CN'));
    final secondProxy = await _openProxy(second, session.registry);
    final renewed = await _post(
      await _messagesUrl(secondProxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(renewed.status, 200);
    expect(renewed.text, contains('新 Qoder'));
    final isolatedCn = await _post(
      await _messagesUrl(secondProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(isolatedCn.status, 200);
    expect(isolatedCn.text, contains('隔离 CN'));

    final stale = await _post(
      await _messagesUrl(firstProxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(stale.status, 404);
    expect(stale.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.requests, hasLength(2));

    final disconnected = await session.disconnect(_qoder);
    expect(disconnected.status, PluginAccountStatus.disconnected);
    expect(disconnected.modelsSynced, isFalse);
    expect(session.providerFor(_qoder), isNull);
    expect(session.snapshot(_cn).status, PluginAccountStatus.connected);
    final third = session.memorySelection();
    expect(third.provider(pluginPreviewQoderId), isNull);
    expect(third.provider(pluginPreviewQoderCnId), isNotNull);
    final thirdProxy = await _openProxy(third, session.registry);
    responder.on(_cn, (_) => _textTurn('qoder-cn-preview-chat', '断开一站后 CN'));
    final cnAfter = await _post(
      await _messagesUrl(thirdProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(cnAfter.status, 200);
    expect(cnAfter.text, contains('断开一站后 CN'));
    expect(responder.requests.map((request) => request.site), [
      _qoder,
      _cn,
      _cn,
    ]);
  });

  test('只接受 v2 synthetic 授权结果，登录失败不可选且不泄露原始错误', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(
        result: _authResult(_qoder, clock, token: 'real-token-not-synthetic'),
      ),
    );
    final rejected = await session.login(_qoder);
    expect(rejected.status, isNot(PluginAccountStatus.connected));
    expect(rejected.failure, isNotNull);
    expect(rejected.modelsSynced, isFalse);
    expect(script.count(_qoder, _catalogPurpose), 0);
    _expectEmptySelection(session);

    final failing = _FakeChannel();
    script.enqueue(_cn, _authPurpose, failing);
    final pending = session.login(_cn);
    await failing.started.future.timeout(const Duration(seconds: 5));
    failing.fail(
      StateError('raw secret https://secret.example/v1?token=sk-secret'),
    );
    final failed = await pending;
    expect(failed.status, isNot(PluginAccountStatus.connected));
    expect(failed.failure, PluginAccountFailure.authFailed);
    expect(failed.toString(), isNot(contains('secret')));
    expect(session.snapshot(_cn).toString(), isNot(contains('secret')));
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _catalogResult(_qoder, [_model('wrong-result')])),
    );
    final wrongResult = await session.login(_qoder);
    expect(wrongResult.status, isNot(PluginAccountStatus.connected));
    expect(wrongResult.failure, PluginAccountFailure.authFailed);
    _expectEmptySelection(session);

    final throwingSession = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) {
        throw StateError('raw factory https://secret.example token=sk-secret');
      },
      now: clock.call,
    );
    addTearDown(throwingSession.close);
    final factoryFailed = await throwingSession.login(_qoder);
    expect(factoryFailed.status, isNot(PluginAccountStatus.connected));
    expect(factoryFailed.failure, PluginAccountFailure.authFailed);
    expect(factoryFailed.toString(), isNot(contains('secret')));
    _expectEmptySelection(throwingSession);
    expect(responder.requests, isEmpty);
  });

  test('同步失败、空目录、非法目录和通道错误都不发布，并使旧目录立即不可路由', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(result: _catalogResult(_qoder, const [])),
    );
    expect(await session.syncCatalog(_qoder), isFalse);
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(result: _catalogResult(_qoder, [_model('bad id')])),
    );
    expect(await session.syncCatalog(_qoder), isFalse);
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('dup'), _model('dup')]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isFalse);
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(result: _catalogResult(_qoder, [_model('ok', '')])),
    );
    expect(await session.syncCatalog(_qoder), isFalse);
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    expect(await session.syncCatalog(_qoder), isFalse);
    _expectEmptySelection(session);

    final failing = _FakeChannel();
    script.enqueue(_qoder, _catalogPurpose, failing);
    final pending = session.syncCatalog(_qoder);
    await failing.started.future.timeout(const Duration(seconds: 5));
    failing.fail(
      StateError('raw channel https://secret.example/v1?token=sk-secret'),
    );
    expect(await pending, isFalse);
    expect(session.snapshot(_qoder).toString(), isNot(contains('secret')));
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);
    expect(session.providerFor(_qoder), isNotNull);

    final failedResync = _FakeChannel();
    script.enqueue(_qoder, _catalogPurpose, failedResync);
    final resync = session.syncCatalog(_qoder);
    expect(session.providerFor(_qoder), isNull);
    final blocked = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(blocked.status, 404);
    expect(blocked.text, contains(pluginPreviewUnavailableMessage));
    await failedResync.started.future.timeout(const Duration(seconds: 5));
    failedResync.fail(StateError('raw resync https://secret.example token=sk'));
    expect(await resync, isFalse);
    expect(responder.requests, isEmpty);
    _expectEmptySelection(session);
  });

  test('过期立即作废目录、旧选择与正在监听的聊天，且不重试', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);

    final sourceCancelled = Completer<void>();
    late final StreamController<List<int>> source;
    source = StreamController<List<int>>(
      onCancel: () {
        if (!sourceCancelled.isCompleted) sourceCancelled.complete();
      },
    );
    responder.on(_qoder, (_) => source.stream);
    final received = <List<int>>[];
    Object? streamError;
    final done = Completer<void>();
    final subscription = session.registry.responder
        .respond(
          const PluginPreviewRequest(
            site: _qoder,
            model: 'qoder-preview-chat',
            body: {'model': 'qoder-preview-chat', 'stream': true},
          ),
        )
        .listen(
          received.add,
          onError: (Object error) {
            streamError = error;
          },
          onDone: done.complete,
        );
    source.add(
      utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '第一段'},
          ),
        ),
      ),
    );
    await _eventually(() => received.isNotEmpty);

    clock.advance(const Duration(hours: 2));
    final expiredSelection = session.memorySelection();
    expect(expiredSelection.providers, isEmpty);
    expiredSelection.dispose();
    expect(session.providerFor(_qoder), isNull);
    await sourceCancelled.future.timeout(const Duration(seconds: 5));
    await done.future.timeout(const Duration(seconds: 5));
    expect(streamError, isA<PluginPreviewSessionException>());
    expect(streamError.toString(), pluginPreviewUnavailableMessage);
    await subscription.cancel();

    final snapshot = session.snapshot(_qoder);
    expect(snapshot.status, PluginAccountStatus.needsRelogin);
    expect(snapshot.failure, PluginAccountFailure.sessionExpired);
    final blocked = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(blocked.status, 404);
    expect(blocked.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.requests, hasLength(1));
    expect(await session.syncCatalog(_qoder), isFalse);
    expect(script.count(_qoder, _catalogPurpose), 1);
    unawaited(source.close());
  });

  test('网关保持背压，断开活动聊天及时向下取消且不重试', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);

    var listens = 0;
    var pauses = 0;
    var resumes = 0;
    final sourceCancelled = Completer<void>();
    late final StreamController<List<int>> source;
    source = StreamController<List<int>>(
      onListen: () {
        listens++;
      },
      onPause: () {
        pauses++;
      },
      onResume: () {
        resumes++;
      },
      onCancel: () {
        if (!sourceCancelled.isCompleted) sourceCancelled.complete();
      },
    );
    responder.on(_qoder, (_) => source.stream);
    final gateEvents = <List<int>>[];
    final gateDone = Completer<void>();
    final gateSubscription = session.registry.responder
        .respond(
          const PluginPreviewRequest(
            site: _qoder,
            model: 'qoder-preview-chat',
            body: {'model': 'qoder-preview-chat', 'stream': true},
          ),
        )
        .listen(gateEvents.add, onDone: gateDone.complete);
    await _eventually(() => listens == 1);
    source.add([1, 2, 3]);
    await _eventually(() => gateEvents.length == 1);
    gateSubscription.pause();
    await _eventually(() => pauses == 1);
    source.add([4, 5, 6]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(gateEvents.length, 1);
    gateSubscription.resume();
    await _eventually(() => resumes == 1 && gateEvents.length == 2);
    expect(gateEvents[1], [4, 5, 6]);
    await gateSubscription.cancel();
    await sourceCancelled.future.timeout(const Duration(seconds: 5));
    expect(responder.requests, hasLength(1));
    unawaited(source.close());

    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);
    final activeCancelled = Completer<void>();
    late final StreamController<List<int>> active;
    active = StreamController<List<int>>(
      onCancel: () {
        if (!activeCancelled.isCompleted) activeCancelled.complete();
      },
    );
    responder.on(_qoder, (_) => active.stream);
    active.add(
      utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '开始'},
          ),
        ),
      ),
    );
    final client = _LoopbackHttp().createHttpClient(null);
    addTearDown(() => client.close(force: true));
    final asked = await _loopbackPost(
      client,
      await _messagesUrl(proxy, pluginPreviewQoderId),
    );
    asked.headers
      ..set('authorization', 'Bearer tok')
      ..set('x-claude-code-request-class', 'main')
      ..contentType = ContentType.json;
    asked.write(
      jsonEncode(_request('@$pluginPreviewQoderId/qoder-preview-chat')),
    );
    final answer = await asked.close();
    expect(answer.statusCode, 200);
    final lines = <String>[];
    final firstSeen = Completer<void>();
    final finished = Completer<void>();
    answer
        .transform(const Utf8Decoder(allowMalformed: false))
        .transform(const LineSplitter())
        .listen(
          (line) {
            lines.add(line);
            if (!line.startsWith('data: ') || line.trim() == 'data: [DONE]') {
              return;
            }
            final event = _decodeData(line);
            if (event['type'] == 'content_block_delta' &&
                (event['delta'] as Map?)?['text'] == '开始' &&
                !firstSeen.isCompleted) {
              firstSeen.complete();
            }
          },
          onError: (Object _) {
            if (!finished.isCompleted) finished.complete();
          },
          onDone: () {
            if (!finished.isCompleted) finished.complete();
          },
        );
    await firstSeen.future.timeout(const Duration(seconds: 5));
    final disconnected = await session.disconnect(_qoder);
    expect(disconnected.status, PluginAccountStatus.disconnected);
    expect(disconnected.modelsSynced, isFalse);
    await activeCancelled.future.timeout(const Duration(seconds: 5));
    await finished.future.timeout(const Duration(seconds: 5));
    final joined = lines.join('\n');
    expect(joined, contains('开始'));
    expect(joined, contains(pluginPreviewFailedMessage));
    expect(joined, isNot(contains('message_stop')));
    expect(joined, isNot(contains('sk-secret')));
    expect(responder.requests, hasLength(2));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(responder.requests, hasLength(2));

    final old = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(old.status, 404);
    expect(old.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.requests, hasLength(2));
    unawaited(active.close());
  });

  test('取消登录、重登切换与迟到目录结果不复活旧账号', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    final pendingAuth = _FakeChannel();
    script.enqueue(_qoder, _authPurpose, pendingAuth);
    final loginFuture = session.login(_qoder);
    await pendingAuth.started.future.timeout(const Duration(seconds: 5));
    expect(await session.syncCatalog(_qoder), isFalse);
    expect(script.count(_qoder, _catalogPurpose), 0);
    final duplicate = session.login(_qoder);
    expect(identical(loginFuture, duplicate), isTrue);
    final cancelFuture = session.cancel(_qoder);
    final cancelled = await cancelFuture;
    expect(cancelled.failure, PluginAccountFailure.cancelled);
    await _eventually(() => pendingAuth.cancelCalls > 0);
    final loginResult = await loginFuture;
    expect(loginResult.status, isNot(PluginAccountStatus.connected));
    expect(loginResult.failure, PluginAccountFailure.cancelled);
    pendingAuth.complete(_authResult(_qoder, clock, uid: 'late-user'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _expectEmptySelection(session);
    expect(await session.syncCatalog(_qoder), isFalse);
    expect(script.count(_qoder, _catalogPurpose), 0);
    expect(session.snapshot(_qoder).status, PluginAccountStatus.disconnected);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock, uid: 'user-a')),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat', 'A 目录')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    final selectionA = session.memorySelection();
    final proxyA = await _openProxy(selectionA, session.registry);
    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', 'A 应答'));
    final answerA = await _post(
      await _messagesUrl(proxyA, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(answerA.status, 200);
    expect(answerA.text, contains('A 应答'));

    final pendingCatalogA = _FakeChannel();
    script.enqueue(_qoder, _catalogPurpose, pendingCatalogA);
    final staleSync = session.syncCatalog(_qoder);
    await pendingCatalogA.started.future.timeout(const Duration(seconds: 5));
    expect(session.providerFor(_qoder), isNull);
    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(
        result: _authResult(
          _qoder,
          clock,
          uid: 'user-b',
          ttl: const Duration(hours: 2),
        ),
      ),
    );
    final rejectedSwitch = await session.login(_qoder);
    expect(rejectedSwitch.failure, PluginAccountFailure.identityMismatch);
    await _eventually(() => pendingCatalogA.cancelCalls > 0);
    final blockedOld = await _post(
      await _messagesUrl(proxyA, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(blockedOld.status, 404);
    await session.disconnect(_qoder);
    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(
        result: _authResult(
          _qoder,
          clock,
          uid: 'user-b',
          ttl: const Duration(hours: 2),
        ),
      ),
    );
    final loginB = await session.login(_qoder);
    expect(loginB.status, PluginAccountStatus.connected);
    expect(loginB.failure, isNull);
    pendingCatalogA.complete(
      _catalogResult(_qoder, [_model('qoder-preview-chat', 'A late')]),
    );
    expect(await staleSync, isFalse);
    _expectEmptySelection(session);
    expect(session.providerFor(_qoder), isNull);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat', 'B 目录')]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    final selectionB = session.memorySelection();
    final proxyB = await _openProxy(selectionB, session.registry);
    final staleA = await _post(
      await _messagesUrl(proxyA, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(staleA.status, 404);
    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', 'B 应答'));
    final answerB = await _post(
      await _messagesUrl(proxyB, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(answerB.status, 200);
    expect(answerB.text, contains('B 应答'));
    expect(session.snapshot(_qoder).status, PluginAccountStatus.connected);
    expect(responder.requests, hasLength(2));
  });

  test('同站同步互斥，双站点登录并行独立', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _cn,
      _authPurpose,
      _FakeChannel(result: _authResult(_cn, clock)),
    );
    final qoderLogin = session.login(_qoder);
    final cnLogin = session.login(_cn);
    expect((await qoderLogin).status, PluginAccountStatus.connected);
    expect((await cnLogin).status, PluginAccountStatus.connected);
    expect(script.count(_qoder, _authPurpose), 1);
    expect(script.count(_cn, _authPurpose), 1);

    final pendingCatalog = _FakeChannel();
    script.enqueue(_qoder, _catalogPurpose, pendingCatalog);
    final firstSync = session.syncCatalog(_qoder);
    await pendingCatalog.started.future.timeout(const Duration(seconds: 5));
    expect(await session.syncCatalog(_qoder), isFalse);
    expect(script.count(_qoder, _catalogPurpose), 1);
    expect(pendingCatalog.cancelCalls, 0);

    script.enqueue(
      _cn,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_cn, [_model('qoder-cn-preview-chat')]),
      ),
    );
    expect(await session.syncCatalog(_cn), isTrue);
    final cnSelection = session.memorySelection();
    expect(cnSelection.provider(pluginPreviewQoderId), isNull);
    expect(cnSelection.provider(pluginPreviewQoderCnId), isNotNull);
    cnSelection.dispose();

    pendingCatalog.complete(
      _catalogResult(_qoder, [_model('qoder-preview-chat')]),
    );
    expect(await firstSync, isTrue);
    final both = session.memorySelection();
    expect(both.provider(pluginPreviewQoderId), isNotNull);
    expect(both.provider(pluginPreviewQoderCnId), isNotNull);
    both.dispose();
  });

  test('原始 responder 异常脱敏且不重试，外部 registry 不能绕过会话网关', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);

    responder.on(
      _qoder,
      (_) => throw StateError(
        'raw https://secret.example/v1?token=sk-secret 项目机密',
      ),
    );
    final failed = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(failed.status, 502);
    expect(failed.text, contains(pluginPreviewFailedMessage));
    for (final raw in ['secret', 'https://', 'sk-secret', '项目机密', 'raw']) {
      expect(failed.text, isNot(contains(raw)), reason: raw);
    }
    expect(responder.requests, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(responder.requests, hasLength(1));

    responder.on(_qoder, (_) async* {
      yield utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '部分'},
          ),
        ),
      );
      throw StateError('raw stream https://secret.example token=sk-secret');
    });
    final broken = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(broken.status, 200);
    expect(broken.text, contains('部分'));
    expect(broken.text, contains(pluginPreviewFailedMessage));
    expect(
      broken.data.any((event) => event['type'] == 'message_stop'),
      isFalse,
    );
    for (final raw in ['secret', 'https://', 'sk-secret', 'raw']) {
      expect(broken.text, isNot(contains(raw)), reason: raw);
    }
    expect(responder.requests, hasLength(2));

    responder.on(
      _qoder,
      (_) => throw StateError('raw direct https://secret.example token=sk'),
    );
    Object? directError;
    try {
      await session.registry.responder
          .respond(
            const PluginPreviewRequest(
              site: _qoder,
              model: 'qoder-preview-chat',
              body: {'model': 'qoder-preview-chat', 'stream': true},
            ),
          )
          .toList();
    } on Object catch (error) {
      directError = error;
    }
    expect(directError, isA<PluginPreviewSessionException>());
    expect(directError.toString(), pluginPreviewFailedMessage);
    expect(directError.toString(), isNot(contains('secret')));
    expect(responder.requests, hasLength(3));

    final external = PluginPreviewRegistry(
      responder: session.registry.responder,
    );
    external.bind(
      _qoder,
      const PluginPreviewCatalog(
        synced: true,
        models: [PluginPreviewModel(id: 'qoder-preview-chat', label: 'forged')],
      ),
    );
    final externalSelection = external.memorySelection();
    addTearDown(externalSelection.dispose);
    expect(externalSelection.provider(pluginPreviewQoderId), isNotNull);
    final externalProxy = _proxyFor(externalSelection, external);
    addTearDown(externalProxy.close);
    await session.disconnect(_qoder);
    responder.on(_qoder, (_) => throw StateError('must not be called'));
    final bypass = await _post(
      await _messagesUrl(externalProxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(bypass.status, 502);
    expect(bypass.text, contains(pluginPreviewFailedMessage));
    expect(bypass.text, isNot(contains('must not be called')));
    expect(responder.requests, hasLength(3));
  });

  test('关闭会话立即使旧选择与活动聊天失败，且幂等', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);

    final sourceCancelled = Completer<void>();
    late final StreamController<List<int>> source;
    source = StreamController<List<int>>(
      onCancel: () {
        if (!sourceCancelled.isCompleted) sourceCancelled.complete();
      },
    );
    responder.on(_qoder, (_) => source.stream);
    final received = <List<int>>[];
    Object? streamError;
    final done = Completer<void>();
    session.registry.responder
        .respond(
          const PluginPreviewRequest(
            site: _qoder,
            model: 'qoder-preview-chat',
            body: {'model': 'qoder-preview-chat', 'stream': true},
          ),
        )
        .listen(
          received.add,
          onError: (Object error) {
            streamError = error;
          },
          onDone: done.complete,
        );
    source.add(
      utf8.encode(
        _sse(
          _chunk(
            model: 'qoder-preview-chat',
            delta: {'role': 'assistant', 'content': '关闭前'},
          ),
        ),
      ),
    );
    await _eventually(() => received.isNotEmpty);

    await session.close();
    await session.close();
    await sourceCancelled.future.timeout(const Duration(seconds: 5));
    await done.future.timeout(const Duration(seconds: 5));
    expect(streamError, isA<PluginPreviewSessionException>());
    expect(streamError.toString(), pluginPreviewUnavailableMessage);
    expect(session.providerFor(_qoder), isNull);
    _expectEmptySelection(session);
    expect(await session.syncCatalog(_qoder), isFalse);
    final stale = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(stale.status, 404);
    expect(responder.requests, hasLength(1));
    unawaited(source.close());
  });

  test('接受 PluginPreviewHostResponder 作为注入 responder，宿主失败脱敏', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final hostResponder = PluginPreviewHostResponder(hosts: {});
    addTearDown(hostResponder.close);
    final session = PluginPreviewSession(
      responder: hostResponder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);
    final answer = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(answer.status, 502);
    expect(answer.text, contains(pluginPreviewFailedMessage));
    expect(answer.text, isNot(contains('No plugin host')));
  });

  test('快照反映目录发布状态，过期与关闭后不再连接且关闭后登录被拒绝', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(session.snapshot(_qoder).modelsSynced, isFalse);
    expect(session.snapshot(_qoder).status, PluginAccountStatus.connected);

    final pending = _FakeChannel();
    script.enqueue(_qoder, _catalogPurpose, pending);
    final syncing = session.syncCatalog(_qoder);
    await pending.started.future.timeout(const Duration(seconds: 5));
    expect(session.snapshot(_qoder).modelsSynced, isFalse);
    pending.complete(_catalogResult(_qoder, [_model('qoder-preview-chat')]));
    expect(await syncing, isTrue);
    final synced = session.snapshot(_qoder);
    expect(synced.status, PluginAccountStatus.connected);
    expect(synced.modelsSynced, isTrue);

    final failing = _FakeChannel();
    script.enqueue(_qoder, _catalogPurpose, failing);
    final resync = session.syncCatalog(_qoder);
    expect(session.snapshot(_qoder).modelsSynced, isFalse);
    await failing.started.future.timeout(const Duration(seconds: 5));
    failing.fail(StateError('raw invalidated'));
    expect(await resync, isFalse);
    final failedSnapshot = session.snapshot(_qoder);
    expect(failedSnapshot.status, PluginAccountStatus.connected);
    expect(failedSnapshot.modelsSynced, isFalse);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    expect(session.snapshot(_qoder).modelsSynced, isTrue);
    clock.advance(const Duration(hours: 2));
    final expired = session.snapshot(_qoder);
    expect(expired.status, PluginAccountStatus.needsRelogin);
    expect(expired.failure, PluginAccountFailure.sessionExpired);
    expect(expired.modelsSynced, isFalse);

    await session.close();
    final closed = session.snapshot(_qoder);
    expect(closed.status, PluginAccountStatus.disconnected);
    expect(closed.failure, PluginAccountFailure.closed);
    expect(closed.modelsSynced, isFalse);
    final authOpens = script.count(_qoder, _authPurpose);
    final afterClose = await session.login(_qoder);
    expect(afterClose.status, PluginAccountStatus.disconnected);
    expect(afterClose.failure, PluginAccountFailure.closed);
    expect(afterClose.modelsSynced, isFalse);
    expect(script.count(_qoder, _authPurpose), authOpens);
    expect(session.snapshot(_qoder).status, PluginAccountStatus.disconnected);
  });

  test('未监听网关流不触发 responder，过期后监听只返回脱敏不可用', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);

    const request = PluginPreviewRequest(
      site: _qoder,
      model: 'qoder-preview-chat',
      body: {'model': 'qoder-preview-chat', 'stream': true},
    );
    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', '按需应答'));
    final deferred = session.registry.responder.respond(request);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(responder.requests, isEmpty);
    final chunks = await deferred.toList().timeout(const Duration(seconds: 5));
    expect(chunks, isNotEmpty);
    expect(responder.requests, hasLength(1));

    final expiredBeforeListen = session.registry.responder.respond(request);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(responder.requests, hasLength(1));
    clock.advance(const Duration(hours: 2));
    expect(session.snapshot(_qoder).modelsSynced, isFalse);
    Object? error;
    try {
      await expiredBeforeListen.toList();
    } on Object catch (caught) {
      error = caught;
    }
    expect(error, isA<PluginPreviewSessionException>());
    expect(error.toString(), pluginPreviewUnavailableMessage);
    expect(responder.requests, hasLength(1));
    _expectEmptySelection(session);
  });

  test('同步悬挂工厂与运行都可取消/超时，立即返回且迟到产物不重绑', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final responder = _ScriptedResponder();
    final pendingFactory = Completer<PluginPreviewChannel>();
    final lateFactoryChannel = _FakeChannel(
      result: _catalogResult(_qoder, [_model('late-factory-model')]),
    );
    final timeoutSession = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => purpose == _authPurpose
          ? _FakeChannel(result: _authResult(site, clock))
          : pendingFactory.future,
      now: clock.call,
      syncTimeout: const Duration(milliseconds: 60),
    );
    addTearDown(timeoutSession.close);

    expect(
      (await timeoutSession.login(_qoder)).status,
      PluginAccountStatus.connected,
    );
    final factoryWatch = Stopwatch()..start();
    expect(
      await timeoutSession
          .syncCatalog(_qoder)
          .timeout(const Duration(seconds: 2)),
      isFalse,
    );
    factoryWatch.stop();
    expect(factoryWatch.elapsedMilliseconds, lessThan(1500));
    _expectEmptySelection(timeoutSession);
    pendingFactory.complete(lateFactoryChannel);
    await _eventually(() => lateFactoryChannel.cancelCalls > 0);
    expect(lateFactoryChannel.cancelCalls, 1);
    expect(lateFactoryChannel.started.isCompleted, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _expectEmptySelection(timeoutSession);
    expect(timeoutSession.snapshot(_qoder).modelsSynced, isFalse);

    final hangingRun = _FakeChannel();
    final validCatalog = _FakeChannel(
      result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
    );
    var runOpens = 0;
    final runTimeoutSession = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) {
        if (purpose == _authPurpose) {
          return _FakeChannel(result: _authResult(site, clock));
        }
        runOpens++;
        return runOpens == 1 ? hangingRun : validCatalog;
      },
      now: clock.call,
      syncTimeout: const Duration(milliseconds: 60),
    );
    addTearDown(runTimeoutSession.close);
    expect(
      (await runTimeoutSession.login(_qoder)).status,
      PluginAccountStatus.connected,
    );
    expect(
      await runTimeoutSession
          .syncCatalog(_qoder)
          .timeout(const Duration(seconds: 2)),
      isFalse,
    );
    expect(hangingRun.cancelCalls, greaterThan(0));
    hangingRun.complete(_catalogResult(_qoder, [_model('late-run-model')]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _expectEmptySelection(runTimeoutSession);
    expect(runTimeoutSession.snapshot(_qoder).modelsSynced, isFalse);
    expect(await runTimeoutSession.syncCatalog(_qoder), isTrue);
    expect(runTimeoutSession.snapshot(_qoder).modelsSynced, isTrue);

    Future<void> verifyHangingSync({
      required String label,
      required bool hangingFactory,
      required Future<void> Function(PluginPreviewSession session) stop,
    }) async {
      final caseClock = _Clock(DateTime.utc(2026, 1, 1));
      final caseResponder = _ScriptedResponder();
      final lateChannel = _FakeChannel(
        result: _catalogResult(_qoder, [
          _model('late-${label.replaceAll('/', '-')}'),
        ]),
      );
      final PluginPreviewSession session;
      if (hangingFactory) {
        final open = Completer<PluginPreviewChannel>();
        session = PluginPreviewSession(
          responder: caseResponder,
          channelFactory: (site, purpose) => purpose == _authPurpose
              ? _FakeChannel(result: _authResult(site, caseClock))
              : open.future,
          now: caseClock.call,
          syncTimeout: const Duration(seconds: 30),
        );
        addTearDown(session.close);
        expect(
          (await session.login(_qoder)).status,
          PluginAccountStatus.connected,
          reason: label,
        );
        final pendingSync = session.syncCatalog(_qoder);
        await stop(session).timeout(const Duration(seconds: 2));
        expect(
          await pendingSync.timeout(const Duration(seconds: 2)),
          isFalse,
          reason: label,
        );
        open.complete(lateChannel);
      } else {
        final script = _ChannelScript();
        script.enqueue(
          _qoder,
          _authPurpose,
          _FakeChannel(result: _authResult(_qoder, caseClock)),
        );
        script.enqueue(_qoder, _catalogPurpose, lateChannel);
        session = PluginPreviewSession(
          responder: caseResponder,
          channelFactory: (site, purpose) => script.call(site, purpose),
          now: caseClock.call,
          syncTimeout: const Duration(seconds: 30),
        );
        addTearDown(session.close);
        expect(
          (await session.login(_qoder)).status,
          PluginAccountStatus.connected,
          reason: label,
        );
        final pendingSync = session.syncCatalog(_qoder);
        await lateChannel.started.future.timeout(const Duration(seconds: 5));
        await stop(session).timeout(const Duration(seconds: 2));
        expect(
          await pendingSync.timeout(const Duration(seconds: 2)),
          isFalse,
          reason: label,
        );
        lateChannel.complete(
          _catalogResult(_qoder, [
            _model('late-run-${label.replaceAll('/', '-')}'),
          ]),
        );
      }
      await _eventually(() => lateChannel.cancelCalls > 0);
      expect(lateChannel.cancelCalls, 1, reason: label);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      _expectEmptySelection(session);
      expect(session.snapshot(_qoder).modelsSynced, isFalse, reason: label);
    }

    final stops = <String, Future<void> Function(PluginPreviewSession)>{
      'cancel': (session) async {
        await session.cancel(_qoder);
      },
      'disconnect': (session) async {
        await session.disconnect(_qoder);
      },
      'close': (session) async {
        await session.close();
      },
    };
    for (final entry in stops.entries) {
      await verifyHangingSync(
        label: 'factory/${entry.key}',
        hangingFactory: true,
        stop: entry.value,
      );
      await verifyHangingSync(
        label: 'run/${entry.key}',
        hangingFactory: false,
        stop: entry.value,
      );
    }
  });

  test('关闭会话立即取消悬挂登录且不报告连接', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);
    final pendingAuth = _FakeChannel();
    script.enqueue(_qoder, _authPurpose, pendingAuth);
    final pendingLogin = session.login(_qoder);
    await pendingAuth.started.future.timeout(const Duration(seconds: 5));
    await session.close().timeout(const Duration(seconds: 2));
    expect(pendingAuth.cancelCalls, greaterThan(0));
    final result = await pendingLogin.timeout(const Duration(seconds: 2));
    expect(result.status, PluginAccountStatus.disconnected);
    expect(result.failure, PluginAccountFailure.closed);
    expect(result.modelsSynced, isFalse);
    final snapshot = session.snapshot(_qoder);
    expect(snapshot.status, PluginAccountStatus.disconnected);
    expect(snapshot.failure, PluginAccountFailure.closed);
    expect(snapshot.modelsSynced, isFalse);
    pendingAuth.complete(_authResult(_qoder, clock, uid: 'late-closed-user'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(session.providerFor(_qoder), isNull);
    _expectEmptySelection(session);
  });

  test('重新同步一站保持另一站旧选择代理可路由，重绑与重登作废旧绑定', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock)),
    );
    script.enqueue(
      _cn,
      _authPurpose,
      _FakeChannel(result: _authResult(_cn, clock)),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    script.enqueue(
      _cn,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_cn, [_model('qoder-cn-preview-chat')]),
      ),
    );
    expect((await session.login(_qoder)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_qoder), isTrue);
    expect((await session.login(_cn)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_cn), isTrue);

    final first = session.memorySelection();
    final firstQoder = first.provider(pluginPreviewQoderId)!;
    final firstCn = first.provider(pluginPreviewQoderCnId)!;
    final firstProxy = await _openProxy(first, session.registry);
    final oldQoderBinding = session.registry.bindingFor(firstQoder)!;
    final oldCnBinding = session.registry.bindingFor(firstCn)!;
    expect(oldQoderBinding.allowsModel('qoder-preview-chat'), isTrue);
    expect(oldCnBinding.allowsModel('qoder-cn-preview-chat'), isTrue);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [
          _model('qoder-preview-chat'),
          _model('qoder-preview-extra'),
        ]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    final second = session.memorySelection();
    final secondQoder = second.provider(pluginPreviewQoderId)!;
    final secondCn = second.provider(pluginPreviewQoderCnId)!;
    expect(secondQoder, isNot(same(firstQoder)));
    expect(secondCn, isNot(same(firstCn)));
    expect(session.registry.bindingFor(firstQoder), isNull);
    expect(session.registry.bindingFor(secondQoder), isNotNull);
    expect(session.registry.bindingFor(firstCn), same(oldCnBinding));
    expect(session.registry.bindingFor(secondCn), same(oldCnBinding));
    expect(oldQoderBinding.allowsModel('qoder-preview-chat'), isFalse);
    Object? oldQoderError;
    try {
      await oldQoderBinding
          .respond(
            modelId: 'qoder-preview-chat',
            body: const {'model': 'qoder-preview-chat', 'stream': true},
          )
          .toList();
    } on Object catch (error) {
      oldQoderError = error;
    }
    expect(oldQoderError, isNotNull);
    expect(oldQoderError.toString(), contains(pluginPreviewUnavailableMessage));
    expect(responder.requests, isEmpty);

    responder.on(_cn, (_) => _textTurn('qoder-cn-preview-chat', '旧选择 CN 可用'));
    final oldCnAnswer = await _post(
      await _messagesUrl(firstProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(oldCnAnswer.status, 200);
    expect(oldCnAnswer.text, contains('旧选择 CN 可用'));
    final oldQoderAnswer = await _post(
      await _messagesUrl(firstProxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(oldQoderAnswer.status, 404);
    expect(oldQoderAnswer.text, contains(pluginPreviewUnavailableMessage));

    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', '新选择 Qoder'));
    responder.on(_cn, (_) => _textTurn('qoder-cn-preview-chat', '新选择 CN'));
    final secondProxy = await _openProxy(second, session.registry);
    final renewedQoder = await _post(
      await _messagesUrl(secondProxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(renewedQoder.status, 200);
    expect(renewedQoder.text, contains('新选择 Qoder'));
    final renewedCn = await _post(
      await _messagesUrl(secondProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(renewedCn.status, 200);
    expect(renewedCn.text, contains('新选择 CN'));
    expect(responder.requests, hasLength(3));

    final disconnected = await session.disconnect(_cn);
    expect(disconnected.status, PluginAccountStatus.disconnected);
    expect(oldCnBinding.allowsModel('qoder-cn-preview-chat'), isFalse);
    Object? oldCnError;
    try {
      await oldCnBinding
          .respond(
            modelId: 'qoder-cn-preview-chat',
            body: const {'model': 'qoder-cn-preview-chat', 'stream': true},
          )
          .toList();
    } on Object catch (error) {
      oldCnError = error;
    }
    expect(oldCnError, isNotNull);
    expect(oldCnError.toString(), contains(pluginPreviewUnavailableMessage));
    expect(session.registry.bindingFor(firstCn), isNull);
    expect(session.registry.bindingFor(secondCn), isNull);
    final oldProxyAfterDisconnect = await _post(
      await _messagesUrl(firstProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(oldProxyAfterDisconnect.status, 404);
    expect(responder.requests, hasLength(3));

    script.enqueue(
      _cn,
      _authPurpose,
      _FakeChannel(result: _authResult(_cn, clock)),
    );
    script.enqueue(
      _cn,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_cn, [_model('qoder-cn-preview-chat')]),
      ),
    );
    expect((await session.login(_cn)).status, PluginAccountStatus.connected);
    expect(await session.syncCatalog(_cn), isTrue);
    final third = session.memorySelection();
    final thirdCn = third.provider(pluginPreviewQoderCnId)!;
    final newCnBinding = session.registry.bindingFor(thirdCn)!;
    expect(newCnBinding, isNot(same(oldCnBinding)));
    expect(oldCnBinding.allowsModel('qoder-cn-preview-chat'), isFalse);
    expect(session.registry.bindingFor(firstCn), isNull);
    expect(session.registry.bindingFor(secondCn), isNull);
    expect(session.registry.bindingFor(thirdCn), same(newCnBinding));
    Object? reloginOldBindingError;
    try {
      await oldCnBinding
          .respond(
            modelId: 'qoder-cn-preview-chat',
            body: const {'model': 'qoder-cn-preview-chat', 'stream': true},
          )
          .toList();
    } on Object catch (error) {
      reloginOldBindingError = error;
    }
    expect(reloginOldBindingError, isNotNull);
    expect(
      reloginOldBindingError.toString(),
      contains(pluginPreviewUnavailableMessage),
    );
    responder.on(_cn, (_) => _textTurn('qoder-cn-preview-chat', '重登 CN 新绑定'));
    final thirdProxy = await _openProxy(third, session.registry);
    final reloggedCn = await _post(
      await _messagesUrl(thirdProxy, pluginPreviewQoderCnId),
      _request('@$pluginPreviewQoderCnId/qoder-cn-preview-chat'),
    );
    expect(reloggedCn.status, 200);
    expect(reloggedCn.text, contains('重登 CN 新绑定'));
    expect(responder.requests, hasLength(4));
  });

  test('普通注册表保持快照身份失效语义，显式保留仅按绑定代次弱引用', () async {
    final responder = _ScriptedResponder();
    const catalog = PluginPreviewCatalog(
      synced: true,
      models: [PluginPreviewModel(id: 'm', label: 'M')],
    );

    final plain = PluginPreviewRegistry(responder: responder);
    plain.bind(_qoder, catalog);
    final plainFirst = plain.memorySelection();
    addTearDown(plainFirst.dispose);
    final plainFirstProvider = plainFirst.provider(pluginPreviewQoderId)!;
    final plainBinding = plain.bindingFor(plainFirstProvider)!;
    expect(plainBinding.allowsModel('m'), isTrue);
    final plainSecond = plain.memorySelection();
    addTearDown(plainSecond.dispose);
    final plainSecondProvider = plainSecond.provider(pluginPreviewQoderId)!;
    expect(plainSecondProvider, isNot(same(plainFirstProvider)));
    expect(plain.bindingFor(plainFirstProvider), isNull);
    expect(plain.bindingFor(plainSecondProvider), same(plainBinding));

    final retained = PluginPreviewRegistry(
      responder: responder,
      retainHistoricalProviders: true,
    );
    retained.bind(_qoder, catalog);
    final retainedFirst = retained.memorySelection();
    addTearDown(retainedFirst.dispose);
    final retainedFirstProvider = retainedFirst.provider(pluginPreviewQoderId)!;
    final retainedOldBinding = retained.bindingFor(retainedFirstProvider)!;
    final retainedSecond = retained.memorySelection();
    addTearDown(retainedSecond.dispose);
    final retainedSecondProvider = retainedSecond.provider(
      pluginPreviewQoderId,
    )!;
    expect(retainedSecondProvider, isNot(same(retainedFirstProvider)));
    expect(
      retained.bindingFor(retainedFirstProvider),
      same(retainedOldBinding),
    );
    expect(
      retained.bindingFor(retainedSecondProvider),
      same(retainedOldBinding),
    );

    retained.bind(_qoder, catalog);
    final retainedThird = retained.memorySelection();
    addTearDown(retainedThird.dispose);
    final retainedThirdProvider = retainedThird.provider(pluginPreviewQoderId)!;
    expect(retained.bindingFor(retainedFirstProvider), isNull);
    expect(retained.bindingFor(retainedSecondProvider), isNull);
    expect(
      retained.bindingFor(retainedThirdProvider),
      isNot(same(retainedOldBinding)),
    );
    expect(retainedOldBinding.allowsModel('m'), isFalse);
    Object? retiredError;
    try {
      await retainedOldBinding
          .respond(modelId: 'm', body: const {'model': 'm', 'stream': true})
          .toList();
    } on Object catch (error) {
      retiredError = error;
    }
    expect(retiredError, isNotNull);
    expect(retiredError.toString(), contains(pluginPreviewUnavailableMessage));

    retained.disable(_qoder);
    retained.enable(_qoder);
    final retainedFourth = retained.memorySelection();
    addTearDown(retainedFourth.dispose);
    final retainedFourthProvider = retainedFourth.provider(
      pluginPreviewQoderId,
    )!;
    expect(retained.bindingFor(retainedThirdProvider), isNull);
    expect(retained.bindingFor(retainedFourthProvider), isNotNull);
    expect(responder.requests, isEmpty);
  });

  test('PAT 仅接受同站 synthetic 与有效身份，未同步不可选，同步后代理可用', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    for (final result in [
      _authResult(_qoder, clock, token: 'pt-raw-pat-value'),
      _authResult(_qoder, clock, withIdentity: false),
      _authResult(
        _qoder,
        clock,
        uid: 'pat-user-qoder',
        identityUid: 'other-user',
      ),
    ]) {
      script.enqueue(_qoder, _patPurpose, _FakeChannel(result: result));
      final rejected = await _loginPat(session, _qoder);
      expect(rejected.status, isNot(PluginAccountStatus.connected));
      expect(rejected.failure, PluginAccountFailure.authFailed);
    }
    expect(script.count(_qoder, _authPurpose), 0);
    expect(script.count(_qoder, _patPurpose), 3);
    _expectEmptySelection(session);

    script.enqueue(
      _qoder,
      _patPurpose,
      _FakeChannel(result: _authResult(_qoder, clock, uid: 'pat-user-qoder')),
    );
    script.enqueue(
      _cn,
      _patPurpose,
      _FakeChannel(result: _authResult(_cn, clock, uid: 'pat-user-cn')),
    );
    final qoderAccount = await _loginPat(session, _qoder);
    final cnAccount = await _loginPat(session, _cn);
    expect(qoderAccount.status, PluginAccountStatus.connected);
    expect(cnAccount.status, PluginAccountStatus.connected);
    expect(qoderAccount.modelsSynced, isFalse);
    expect(session.providerFor(_qoder), isNull);
    expect(session.providerFor(_cn), isNull);
    _expectEmptySelection(session);
    expect(script.count(_qoder, _authPurpose), 0);
    expect(script.count(_cn, _authPurpose), 0);

    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [_model('qoder-preview-chat')]),
      ),
    );
    script.enqueue(
      _cn,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_cn, [_model('qoder-cn-preview-chat')]),
      ),
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    expect(await session.syncCatalog(_cn), isTrue);
    final selection = session.memorySelection();
    expect(selection.provider(pluginPreviewQoderId), isNotNull);
    expect(selection.provider(pluginPreviewQoderCnId), isNotNull);
    final proxy = await _openProxy(selection, session.registry);
    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', 'PAT 代理应答'));
    final answer = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(answer.status, 200);
    expect(answer.text, contains('PAT 代理应答'));
    expect(responder.requests.single.site, _qoder);
  });

  test('PAT 登录跨方式互斥且无副作用，可取消，重登作废旧会话与代理', () async {
    final clock = _Clock(DateTime.utc(2026, 1, 1));
    final script = _ChannelScript();
    final responder = _ScriptedResponder();
    final session = PluginPreviewSession(
      responder: responder,
      channelFactory: (site, purpose) => script.call(site, purpose),
      now: clock.call,
    );
    addTearDown(session.close);

    final pendingPat = _FakeChannel();
    script.enqueue(_qoder, _patPurpose, pendingPat);
    final patLogin = _loginPat(session, _qoder);
    await pendingPat.started.future.timeout(const Duration(seconds: 5));
    final browserConflict = await session.login(_qoder);
    expect(browserConflict.status, PluginAccountStatus.disconnected);
    expect(browserConflict.failure, PluginAccountFailure.busy);
    expect(browserConflict.modelsSynced, isFalse);
    expect(script.count(_qoder, _authPurpose), 0);
    expect(script.count(_qoder, _patPurpose), 1);
    expect(pendingPat.cancelCalls, 0);
    expect(identical(patLogin, _loginPat(session, _qoder)), isTrue);
    expect(script.count(_qoder, _patPurpose), 1);

    expect(
      (await session.cancel(_qoder)).failure,
      PluginAccountFailure.cancelled,
    );
    await _eventually(() => pendingPat.cancelCalls > 0);
    final cancelledLogin = await patLogin;
    expect(cancelledLogin.status, isNot(PluginAccountStatus.connected));
    expect(cancelledLogin.failure, PluginAccountFailure.cancelled);
    pendingPat.complete(_authResult(_qoder, clock, uid: 'pat-user-qoder'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _expectEmptySelection(session);
    expect(await session.syncCatalog(_qoder), isFalse);
    expect(script.count(_qoder, _catalogPurpose), 0);

    script.enqueue(
      _qoder,
      _patPurpose,
      _FakeChannel(result: _authResult(_qoder, clock, uid: 'pat-user-qoder')),
    );
    script.enqueue(
      _qoder,
      _catalogPurpose,
      _FakeChannel(
        result: _catalogResult(_qoder, [
          _model('qoder-preview-chat', 'PAT 目录'),
        ]),
      ),
    );
    expect(
      (await _loginPat(session, _qoder)).status,
      PluginAccountStatus.connected,
    );
    expect(await session.syncCatalog(_qoder), isTrue);
    final selection = session.memorySelection();
    final proxy = await _openProxy(selection, session.registry);
    responder.on(_qoder, (_) => _textTurn('qoder-preview-chat', 'PAT 首次'));
    final first = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(first.status, 200);
    expect(first.text, contains('PAT 首次'));

    script.enqueue(
      _qoder,
      _authPurpose,
      _FakeChannel(result: _authResult(_qoder, clock, uid: 'pat-user-qoder')),
    );
    final relogin = await session.login(_qoder);
    expect(relogin.status, PluginAccountStatus.connected);
    expect(relogin.failure, isNull);
    expect(script.count(_qoder, _authPurpose), 1);
    expect(session.providerFor(_qoder), isNull);
    _expectEmptySelection(session);
    final stale = await _post(
      await _messagesUrl(proxy, pluginPreviewQoderId),
      _request('@$pluginPreviewQoderId/qoder-preview-chat'),
    );
    expect(stale.status, 404);
    expect(stale.text, contains(pluginPreviewUnavailableMessage));
    expect(responder.requests, hasLength(1));
  });

  test(
    '真实 offline-host.mjs v2 fixture 完成授权、目录同步与 loopback 流式应答',
    () async {
      final node = _testNode!;
      expect(
        p.isAbsolute(node),
        isTrue,
        reason: 'BAOCODE_TEST_NODE must be an absolute executable path.',
      );
      expect(File(node).existsSync(), isTrue);
      final fixtureScript = p.normalize(
        p.join(
          Directory.current.path,
          'test',
          'models',
          'plugins',
          'fixtures',
          'offline-host.mjs',
        ),
      );
      expect(File(fixtureScript).existsSync(), isTrue);

      final clock = _Clock(DateTime.utc(2026, 1, 1));
      final spawnedProcesses = <Process>[];
      final workDirectories = <Directory>[];
      final opened = <({ModelPluginSite site, PluginOfflinePurpose purpose})>[];
      final offlineResponder = _FixtureOfflineResponder(
        expiresAtMillis: clock.millis + const Duration(hours: 1).inMilliseconds,
      );
      Future<PluginPreviewChannel> channelFactory(
        ModelPluginSite site,
        PluginOfflinePurpose purpose,
      ) async {
        final workDirectory = await Directory.systemTemp.createTemp(
          'baocode-preview-session-fixture-',
        );
        workDirectories.add(workDirectory);
        final process = await _spawnFixture(node, fixtureScript, workDirectory);
        spawnedProcesses.add(process);
        final channel = PluginOfflineChannel(
          process: ModelPluginProcess.fromProcess(process),
          site: site,
          package: _fixturePackage,
          purpose: purpose,
          responder: offlineResponder,
          timeout: const Duration(seconds: 10),
          pollInterval: const Duration(milliseconds: 10),
          maxPolls: 3,
        );
        opened.add((site: site, purpose: purpose));
        return PluginPreviewOfflineChannel(channel);
      }

      addTearDown(() async {
        for (final process in spawnedProcesses) {
          try {
            process.kill();
          } on Object {
            // Already gone.
          }
        }
        for (final process in spawnedProcesses) {
          try {
            await process.exitCode.timeout(const Duration(seconds: 5));
          } on Object {
            // Best effort reap.
          }
        }
        for (final directory in workDirectories) {
          try {
            await directory.delete(recursive: true);
          } on FileSystemException {
            // Best effort cleanup.
          }
        }
      });

      final responder = _ScriptedResponder();
      final session = PluginPreviewSession(
        responder: responder,
        channelFactory: channelFactory,
        now: clock.call,
      );
      addTearDown(session.close);

      final account = await session.login(_qoder);
      expect(account.status, PluginAccountStatus.connected);
      expect(account.failure, isNull);
      expect(account.modelsSynced, isFalse);
      _expectEmptySelection(session);

      expect(await session.syncCatalog(_qoder), isTrue);
      expect(
        opened.map(
          (entry) => '${entry.site.wireName}:${entry.purpose.wireName}',
        ),
        ['qoder:simulated-auth', 'qoder:simulated-catalog'],
      );
      final selection = session.memorySelection();
      final provider = selection.provider(pluginPreviewQoderId);
      expect(provider, isNotNull);
      expect(provider!.models.map((model) => '${model.id}:${model.label}'), [
        'fixture-model-1:Fixture 模型一',
        'fixture-model-2:Fixture 模型二',
      ]);
      responder.on(
        _qoder,
        (_) => _textTurn('fixture-model-1', '真实 v2 fixture 应答'),
      );
      final proxy = await _openProxy(selection, session.registry);
      final answer = await _post(
        await _messagesUrl(proxy, pluginPreviewQoderId),
        _request('@$pluginPreviewQoderId/fixture-model-1'),
      );
      expect(answer.status, 200);
      expect(answer.text, contains('真实 v2 fixture 应答'));
      expect(answer.data.last['type'], 'message_stop');
      expect(responder.requests.single.site, _qoder);
      expect(responder.requests.single.model, 'fixture-model-1');

      final disconnected = await session.disconnect(_qoder);
      expect(disconnected.status, PluginAccountStatus.disconnected);
      final old = await _post(
        await _messagesUrl(proxy, pluginPreviewQoderId),
        _request('@$pluginPreviewQoderId/fixture-model-1'),
      );
      expect(old.status, 404);
      expect(old.text, contains(pluginPreviewUnavailableMessage));
      expect(responder.requests, hasLength(1));
    },
    skip: _testNode == null
        ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
        : false,
  );
}
