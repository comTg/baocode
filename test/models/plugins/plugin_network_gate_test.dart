import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_network_gate.dart';
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter_test/flutter_test.dart';

const _uid = 'sample-user';
const _model = 'sample-model';
const _notAllowed = 'Plugin network request is not allowed.';
const _cancelled = 'Plugin network request was cancelled.';
const _timedOut = 'Plugin network request timed out.';
const _failed = 'Plugin network request failed.';
const _catalogPath = '/algo/api/v2/model/list';
const _catalogQuery = 'Encode=1';
const _chatPath = '/algo/api/v2/service/pro/sse/agent_chat_generation';
const _chatQuery = 'FetchKeys=llm_model_result&AgentId=agent_common&Encode=1';
const _catalogUrl = 'https://api3.qoder.sh$_catalogPath?$_catalogQuery';
const _chatUrl = 'https://api3.qoder.sh$_chatPath?$_chatQuery';
const _cnCatalogUrl =
    'https://gateway.qoder.com.cn$_catalogPath?$_catalogQuery';

final Future<void> _never = Completer<void>().future;

class _TrustFixtureCA extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(
        SecurityContext()
          ..setTrustedCertificates('test/network/fixtures/ca.pem'),
      );
}

class _TrackingProxy extends NetworkProxy {
  _TrackingProxy()
    : super(
        system: () async => const ProxyRoute.direct(),
        environment: () async => const <String, String>{},
      );

  int resolveCalls = 0;
  int findProxyCalls = 0;

  @override
  Future<ProxyRoute> resolve({Duration maxAge = Duration.zero}) {
    resolveCalls++;
    return Future<ProxyRoute>.value(const ProxyRoute.direct());
  }

  @override
  String findProxy(Uri url) {
    findProxyCalls++;
    return 'DIRECT';
  }
}

class _Reply {
  _Reply(this.head, this.body);

  final PluginNetworkHead head;
  final List<int> body;
  String get text => utf8.decode(body);
}

Future<HttpServer> _serve(
  Future<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    SecurityContext()
      ..useCertificateChain('test/network/fixtures/server.pem')
      ..usePrivateKey('test/network/fixtures/server.key'),
  );
  addTearDown(() async {
    await server.close(force: true);
  });
  server.listen((request) async {
    try {
      await handler(request);
    } on Object {
      // The client may abort the connection.
    }
  });
  return server;
}

Future<List<int>> _read(HttpRequest request) async {
  final bytes = <int>[];
  await for (final chunk in request) {
    bytes.addAll(chunk);
  }
  return bytes;
}

PluginNetworkGate _gate(
  HttpServer server, {
  ModelPluginSite site = ModelPluginSite.qoder,
  String uid = _uid,
  DateTime Function()? now,
}) => PluginNetworkGate.loopback(
  Uri.parse('https://127.0.0.1:${server.port}'),
  site: site,
  uid: uid,
  now: now,
);

List<(String, String)> _catalogHeaders({
  String user = _uid,
  String policy = 'disagree',
}) => [
  ('Accept', 'application/json'),
  ('Cosy-User', user),
  ('Cosy-Data-Policy', policy),
];

List<(String, String)> _chatHeaders({
  String user = _uid,
  String policy = 'disagree',
  String? modelKey = _model,
  List<(String, String)> extra = const [],
}) => [
  ('Accept', 'text/event-stream'),
  ('Content-Type', 'application/json'),
  ('Cosy-User', user),
  ('Cosy-Data-Policy', policy),
  if (modelKey != null) ('X-Model-Key', modelKey),
  ...extra,
];

PluginNetworkRequest _catalogRequest({
  String url = _catalogUrl,
  String method = 'GET',
  List<(String, String)>? headers,
  List<int>? body,
}) => PluginNetworkRequest(
  method: method,
  url: url,
  headers: headers ?? _catalogHeaders(),
  body: body,
);

PluginNetworkRequest _chatRequest({
  String url = _chatUrl,
  String method = 'POST',
  String model = _model,
  List<(String, String)>? headers,
  List<int>? body,
}) => PluginNetworkRequest(
  method: method,
  url: url,
  headers: headers ?? _chatHeaders(modelKey: model),
  body: body ?? utf8.encode('{"model":"$model","stream":true,"messages":[]}'),
);

Future<_Reply> _perform(
  PluginNetworkGate gate,
  PluginNetworkGrant grant,
  PluginNetworkRequest request, {
  Future<void>? cancelled,
  Future<void> Function(PluginNetworkHead head)? onHead,
  Future<void> Function(int index, List<int> chunk)? onChunk,
}) async {
  final heads = <PluginNetworkHead>[];
  final body = <int>[];
  await gate.perform(
    grant,
    request,
    cancelled: cancelled ?? _never,
    onHead: (head) async {
      heads.add(head);
      if (onHead != null) await onHead(head);
    },
    onChunk: (index, chunk) async {
      body.addAll(chunk);
      if (onChunk != null) await onChunk(index, chunk);
    },
  );
  expect(heads, hasLength(1));
  return _Reply(heads.single, body);
}

Future<void> _reject(
  Future<void> future, {
  ModelPluginFailure failure = ModelPluginFailure.invalidConfiguration,
  String message = _notAllowed,
}) async {
  try {
    await future;
    fail('Expected ModelPluginException');
  } on ModelPluginException catch (error) {
    expect(error.failure, failure);
    expect(error.message, message);
    expect(error.code, isNull);
  }
}

int _hits = 0;

Future<HttpServer> _zeroServer() => _serve((request) async {
  _hits++;
  await _read(request);
  request.response.headers.contentType = ContentType.json;
  request.response.write('{}');
  await request.response.close();
});

void main() {
  setUp(() {
    _hits = 0;
    final original = HttpOverrides.current;
    HttpOverrides.global = _TrustFixtureCA();
    addTearDown(() => HttpOverrides.global = original);
  });

  test('catalog sends one exact GET and returns the response', () async {
    final captured = Completer<_CapturedRequest>();
    final server = await _serve((request) async {
      final body = await _read(request);
      captured.complete(_CapturedRequest(request, body));
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"app":[],"chat":[]}');
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    expect(grant.operationId, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(grant.expiresAt.difference(grant.issuedAt).inSeconds, 30);
    final reply = await _perform(
      gate,
      grant,
      _catalogRequest(
        headers: [
          ..._catalogHeaders(),
          ('Accept-Encoding', 'identity'),
          ('Cache-Control', 'no-cache'),
        ],
      ),
    ).timeout(const Duration(seconds: 5));
    expect(reply.head.statusCode, 200);
    expect(reply.head.contentType, contains('application/json'));
    expect(reply.text, '{"app":[],"chat":[]}');
    final seen = await captured.future;
    expect(seen.method, 'GET');
    expect(seen.path, _catalogPath);
    expect(seen.query, _catalogQuery);
    expect(seen.body, isEmpty);
    expect(seen.header('accept'), 'application/json');
    expect(seen.header('cosy-user'), _uid);
    expect(seen.header('cosy-data-policy'), 'disagree');
    expect(seen.header('accept-encoding'), 'identity');
    expect(gate.isViolated(grant.operationId), isFalse);
  });

  test('qoder-cn catalog uses its fixed gateway origin', () async {
    var hits = 0;
    final server = await _serve((request) async {
      hits++;
      await _read(request);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{}');
      await request.response.close();
    });
    final gate = _gate(server, site: ModelPluginSite.qoderCn);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    await _perform(
      gate,
      grant,
      _catalogRequest(url: _cnCatalogUrl),
    ).timeout(const Duration(seconds: 5));
    expect(hits, 1);
    expect(grant.site, ModelPluginSite.qoderCn);
  });

  test('chat sends one exact POST with headers and body', () async {
    final captured = Completer<_CapturedRequest>();
    final server = await _serve((request) async {
      final body = await _read(request);
      captured.complete(_CapturedRequest(request, body));
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      request.response.write('data: {"ok":true}\n\n');
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.chat, model: _model);
    final request = _chatRequest(
      headers: _chatHeaders(
        extra: const [
          ('Authorization', 'Bearer sample'),
          ('X-Model-Source', 'magpie'),
          ('X-Request-Id', 'sample-request'),
        ],
      ),
    );
    final reply = await _perform(
      gate,
      grant,
      request,
    ).timeout(const Duration(seconds: 5));
    expect(reply.head.statusCode, 200);
    expect(reply.head.contentType, contains('text/event-stream'));
    expect(reply.text, 'data: {"ok":true}\n\n');
    final seen = await captured.future;
    expect(seen.method, 'POST');
    expect(seen.path, _chatPath);
    expect(seen.query, _chatQuery);
    expect(seen.body, request.body);
    expect(seen.header('x-model-key'), _model);
    expect(seen.header('authorization'), 'Bearer sample');
    expect(seen.header('x-model-source'), 'magpie');
    expect(seen.header('x-request-id'), 'sample-request');
    expect(seen.header('cosy-user'), _uid);
    expect(seen.header('cosy-data-policy'), 'disagree');
  });

  test('production gates stay closed while approval lists are empty', () async {
    expect(pluginNetworkApprovedSites, isEmpty);
    final original = NetworkProxy.instance;
    final tracking = _TrackingProxy();
    NetworkProxy.instance = tracking;
    addTearDown(() => NetworkProxy.instance = original);
    for (final site in ModelPluginSite.values) {
      final gate = PluginNetworkGate(site: site, uid: _uid);
      final grant = site == ModelPluginSite.qoder
          ? gate.issue(PluginNetworkOperation.catalog)
          : gate.issue(PluginNetworkOperation.catalog);
      final request = site == ModelPluginSite.qoder
          ? _catalogRequest()
          : _catalogRequest(url: _cnCatalogUrl);
      await _reject(_perform(gate, grant, request));
      expect(gate.isViolated(grant.operationId), isTrue);
    }
    expect(tracking.resolveCalls, 0);
    expect(tracking.findProxyCalls, 0);
  });

  test('one grant permits one request and never a second', () async {
    var hits = 0;
    final server = await _serve((request) async {
      hits++;
      await _read(request);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{}');
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    await _perform(
      gate,
      grant,
      _catalogRequest(),
    ).timeout(const Duration(seconds: 5));
    expect(hits, 1);
    await _reject(
      _perform(
        gate,
        grant,
        _catalogRequest(
          url: 'https://api3.qoder.sh/algo/api/v2/model/list?Encode=1',
        ),
      ),
    );
    expect(hits, 1);
    expect(gate.isViolated(grant.operationId), isTrue);
  });

  test(
    'expired, revoked and mismatched grants are rejected with zero hits',
    () async {
      final server = await _zeroServer();
      var now = DateTime.utc(2026, 1, 1, 12);
      final gate = _gate(server, now: () => now);
      final expired = gate.issue(PluginNetworkOperation.catalog);
      now = now.add(const Duration(seconds: 30));
      await _reject(_perform(gate, expired, _catalogRequest()));
      expect(gate.isViolated(expired.operationId), isTrue);

      final revoked = gate.issue(PluginNetworkOperation.catalog);
      gate.revoke();
      await _reject(_perform(gate, revoked, _catalogRequest()));
      expect(gate.isViolated(revoked.operationId), isTrue);

      final catalogGrant = gate.issue(PluginNetworkOperation.catalog);
      await _reject(_perform(gate, catalogGrant, _chatRequest()));
      final chatGrant = gate.issue(PluginNetworkOperation.chat, model: _model);
      await _reject(_perform(gate, chatGrant, _catalogRequest()));

      final cnGate = _gate(server, site: ModelPluginSite.qoderCn);
      final cnGrant = cnGate.issue(PluginNetworkOperation.catalog);
      await _reject(
        _perform(gate, cnGrant, _catalogRequest(url: _cnCatalogUrl)),
      );
      expect(_hits, 0);
    },
  );

  test('invalid URLs, methods, bodies and models are rejected with zero hits', () async {
    final server = await _zeroServer();
    final gate = _gate(server);
    final catalog = gate.issue(PluginNetworkOperation.catalog);
    final chat = gate.issue(PluginNetworkOperation.chat, model: _model);
    final requests = <(PluginNetworkGrant, PluginNetworkRequest)>[
      (catalog, _catalogRequest(method: 'POST')),
      (
        catalog,
        _catalogRequest(url: 'https://api3.qoder.sh$_catalogPath?Encode=0'),
      ),
      (
        catalog,
        _catalogRequest(url: 'https://api3.qoder.sh/algo/api/v2/model/list'),
      ),
      (
        catalog,
        _catalogRequest(
          url: 'http://api3.qoder.sh$_catalogPath?$_catalogQuery',
        ),
      ),
      (
        catalog,
        _catalogRequest(
          url: 'https://api3.qoder.sh.evil.test$_catalogPath?$_catalogQuery',
        ),
      ),
      (
        catalog,
        _catalogRequest(
          url: 'https://user@api3.qoder.sh$_catalogPath?$_catalogQuery',
        ),
      ),
      (catalog, _catalogRequest(url: '$_catalogUrl#fragment')),
      (
        catalog,
        _catalogRequest(
          url: 'https://gateway.qoder.com.cn$_catalogPath?$_catalogQuery',
        ),
      ),
      (catalog, _catalogRequest(body: utf8.encode('{}'))),
      (chat, _chatRequest(method: 'GET')),
      (
        chat,
        _chatRequest(
          url:
              'https://api3.qoder.sh$_chatPath?FetchKeys=llm_model_result&AgentId=agent_common&Encode=0',
        ),
      ),
      (chat, _chatRequest(body: <int>[])),
      (chat, _chatRequest(body: List<int>.filled(4 * 1024 * 1024 + 1, 0x61))),
    ];
    for (final (grant, request) in requests) {
      final fresh = grant.operation == PluginNetworkOperation.catalog
          ? gate.issue(PluginNetworkOperation.catalog)
          : gate.issue(PluginNetworkOperation.chat, model: _model);
      await _reject(_perform(gate, fresh, request));
    }
    expect(_hits, 0);
  });

  test('header whitelist, duplicates, controls and values are rejected with zero hits', () async {
    final server = await _zeroServer();
    final gate = _gate(server);
    final base = _catalogHeaders();
    final invalidHeaders = <List<(String, String)>>[
      [('Cosy-Paid-Confirmed', 'true'), ...base],
      [('Cookie', 'a=b'), ...base],
      [('Host', 'api3.qoder.sh'), ...base],
      [('Content-Length', '0'), ...base],
      [('Transfer-Encoding', 'chunked'), ...base],
      [('Connection', 'keep-alive'), ...base],
      [('Proxy-Authorization', 'Basic x'), ...base],
      [('X-Magpie-Test', '1'), ...base],
      [('X-Not-Allowed', '1'), ...base],
      [('', 'x'), ...base],
      [('Accept', 'application/json'), ...base],
      [('accept', 'application/json'), ...base],
      [('User-Agent', 'a' * (8 * 1024 + 1)), ...base],
      [('User-Agent', 'sample\r\nInjected: yes'), ...base],
      [('User-Agent', 'sample\x00'), ...base],
      [('User-Agent', 'sample\x7f'), ...base],
      [('Accept-Encoding', 'gzip'), ...base],
      [('Cosy-User', 'other-user'), ...base.where((h) => h.$1 != 'Cosy-User')],
      [
        ('Cosy-Data-Policy', 'agree'),
        ...base.where((h) => h.$1 != 'Cosy-Data-Policy'),
      ],
      [for (var i = 0; i < 41; i++) ('X-Extra-$i', 'value'), ...base],
    ];
    for (final headers in invalidHeaders) {
      final grant = gate.issue(PluginNetworkOperation.catalog);
      await _reject(_perform(gate, grant, _catalogRequest(headers: headers)));
    }
    for (final modelKey in <String?>[null, 'other-model']) {
      final chatGrant = gate.issue(PluginNetworkOperation.chat, model: _model);
      await _reject(
        _perform(
          gate,
          chatGrant,
          _chatRequest(headers: _chatHeaders(modelKey: modelKey)),
        ),
      );
    }
    final emptyUserGrant = gate.issue(PluginNetworkOperation.catalog);
    await _reject(
      _perform(
        gate,
        emptyUserGrant,
        _catalogRequest(headers: _catalogHeaders(user: '')),
      ),
    );
    expect(_hits, 0);
  });

  test(
    'a rejected presentation burns the grant for every later attempt',
    () async {
      final server = await _zeroServer();
      final gate = _gate(server);
      final grant = gate.issue(PluginNetworkOperation.catalog);
      await _reject(
        _perform(
          gate,
          grant,
          _catalogRequest(
            headers: [('Cosy-Paid-Confirmed', 'true'), ..._catalogHeaders()],
          ),
        ),
      );
      expect(gate.isViolated(grant.operationId), isTrue);
      await _reject(_perform(gate, grant, _catalogRequest()));
      expect(_hits, 0);
    },
  );

  test('issue validates operation and model', () {
    final gate = PluginNetworkGate(site: ModelPluginSite.qoder, uid: _uid);
    expect(() => gate.issue(PluginNetworkOperation.chat), throwsArgumentError);
    expect(
      () => gate.issue(PluginNetworkOperation.chat, model: 'bad/model'),
      throwsArgumentError,
    );
    expect(
      () => gate.issue(PluginNetworkOperation.catalog, model: _model),
      throwsArgumentError,
    );
  });

  test('constructors require valid uid and positive timeouts', () {
    final origin = Uri.parse('https://127.0.0.1:1');
    for (final uid in ['', 'a' * 129, 'bad\nuid', 'bad\x00uid', 'bad\x7fuid']) {
      expect(
        () => PluginNetworkGate(site: ModelPluginSite.qoder, uid: uid),
        throwsArgumentError,
      );
      expect(
        () => PluginNetworkGate.loopback(
          origin,
          site: ModelPluginSite.qoder,
          uid: uid,
        ),
        throwsArgumentError,
      );
    }
    expect(
      PluginNetworkGate(site: ModelPluginSite.qoder, uid: 'a' * 128).uid,
      'a' * 128,
    );
    expect(
      () => PluginNetworkGate(
        site: ModelPluginSite.qoder,
        uid: _uid,
        idleTimeout: Duration.zero,
      ),
      throwsArgumentError,
    );
    expect(
      () => PluginNetworkGate.loopback(
        origin,
        site: ModelPluginSite.qoder,
        uid: _uid,
        timeout: const Duration(milliseconds: -1),
      ),
      throwsArgumentError,
    );
    expect(
      () => PluginNetworkGate.loopback(
        origin,
        site: ModelPluginSite.qoder,
        uid: _uid,
        idleTimeout: Duration.zero,
      ),
      throwsArgumentError,
    );
  });

  test('redirects are returned as-is and never followed', () async {
    var redirectedHits = 0;
    final server = await _serve((request) async {
      await _read(request);
      if (request.uri.path == '/redirected') {
        redirectedHits++;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"redirected":true}');
        await request.response.close();
        return;
      }
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(HttpHeaders.locationHeader, '/redirected');
      request.response.headers.contentType = ContentType.text;
      request.response.write('redirect-body');
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    final reply = await _perform(
      gate,
      grant,
      _catalogRequest(),
    ).timeout(const Duration(seconds: 5));
    expect(reply.head.statusCode, HttpStatus.found);
    expect(reply.text, 'redirect-body');
    expect(redirectedHits, 0);
  });

  test('compressed responses are rejected without auto-decoding', () async {
    String? acceptEncoding;
    final server = await _serve((request) async {
      await _read(request);
      acceptEncoding = request.headers.value(HttpHeaders.acceptEncodingHeader);
      request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      request.response.headers.contentType = ContentType.json;
      request.response.add(gzip.encode(utf8.encode('{"uid":"sample-user"}')));
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    await _reject(
      _perform(gate, grant, _catalogRequest()),
      failure: ModelPluginFailure.requestFailed,
      message: _failed,
    );
    expect(acceptEncoding, isNull);
  });

  test('chunked catalog responses over 1 MiB are rejected', () async {
    final server = await _serve((request) async {
      await _read(request);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"pad":"');
      final chunk = List<int>.filled(16 * 1024, 0x61);
      for (var i = 0; i < 65; i++) {
        request.response.add(chunk);
        await request.response.flush();
      }
      request.response.write('"}');
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    await _reject(
      _perform(gate, grant, _catalogRequest()),
      failure: ModelPluginFailure.requestFailed,
      message: _failed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  test('cancellation aborts an in-flight request', () async {
    final arrived = Completer<void>();
    final release = Completer<void>();
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
    });
    final server = await _serve((request) async {
      await _read(request);
      if (!arrived.isCompleted) arrived.complete();
      await release.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"late":true}');
      await request.response.close();
    });
    final gate = _gate(server);
    final grant = gate.issue(PluginNetworkOperation.catalog);
    final cancel = Completer<void>();
    final pending = _perform(
      gate,
      grant,
      _catalogRequest(),
      cancelled: cancel.future,
    );
    await arrived.future.timeout(const Duration(seconds: 5));
    final watch = Stopwatch()..start();
    cancel.complete();
    await _reject(
      pending,
      failure: ModelPluginFailure.cancelled,
      message: _cancelled,
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('timeout covers the response body and closes the connection', () async {
    final release = Completer<void>();
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
    });
    final server = await _serve((request) async {
      await _read(request);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"partial":');
      await request.response.flush();
      await release.future;
      await request.response.close();
    });
    final gate = PluginNetworkGate.loopback(
      Uri.parse('https://127.0.0.1:${server.port}'),
      site: ModelPluginSite.qoder,
      uid: _uid,
      timeout: const Duration(milliseconds: 150),
    );
    final grant = gate.issue(PluginNetworkOperation.catalog);
    final watch = Stopwatch()..start();
    await _reject(
      _perform(gate, grant, _catalogRequest()),
      failure: ModelPluginFailure.timeout,
      message: _timedOut,
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test(
    'chat total duration may exceed timeout when idle gaps stay bounded',
    () async {
      final writes = <int>[];
      final server = await _serve((request) async {
        await _read(request);
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.write('data: one\n\n');
        await request.response.flush();
        writes.add(1);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        request.response.write('data: two\n\n');
        await request.response.flush();
        writes.add(2);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        request.response.write('data: three\n\n');
        await request.response.flush();
        writes.add(3);
        await request.response.close();
      });
      final gate = PluginNetworkGate.loopback(
        Uri.parse('https://127.0.0.1:${server.port}'),
        site: ModelPluginSite.qoder,
        uid: _uid,
        timeout: const Duration(milliseconds: 250),
        idleTimeout: const Duration(milliseconds: 1000),
      );
      final grant = gate.issue(PluginNetworkOperation.chat, model: _model);
      final watch = Stopwatch()..start();
      final reply = await _perform(
        gate,
        grant,
        _chatRequest(),
      ).timeout(const Duration(seconds: 5));
      expect(watch.elapsed, greaterThan(const Duration(milliseconds: 250)));
      expect(reply.text, contains('data: one'));
      expect(reply.text, contains('data: two'));
      expect(reply.text, contains('data: three'));
      expect(writes, [1, 2, 3]);
    },
  );

  test(
    'chat idle gap beyond idleTimeout times out and closes the connection',
    () async {
      final closed = Completer<void>();
      final server = await _serve((request) async {
        await _read(request);
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.listen(
          (_) {},
          onDone: () {
            if (!closed.isCompleted) closed.complete();
          },
          onError: (Object _) {
            if (!closed.isCompleted) closed.complete();
          },
        );
        socket.add(
          utf8.encode(
            'HTTP/1.1 200 OK\r\n'
            'Content-Type: text/event-stream\r\n'
            'Transfer-Encoding: chunked\r\n'
            '\r\n',
          ),
        );
        final first = utf8.encode('data: first\n\n');
        socket.add(utf8.encode('${first.length.toRadixString(16)}\r\n'));
        socket.add(first);
        socket.add(utf8.encode('\r\n'));
        await socket.flush();
        await closed.future.timeout(const Duration(seconds: 5));
        socket.destroy();
      });
      final gate = PluginNetworkGate.loopback(
        Uri.parse('https://127.0.0.1:${server.port}'),
        site: ModelPluginSite.qoder,
        uid: _uid,
        timeout: const Duration(seconds: 2),
        idleTimeout: const Duration(milliseconds: 150),
      );
      final grant = gate.issue(PluginNetworkOperation.chat, model: _model);
      final watch = Stopwatch()..start();
      await _reject(
        _perform(gate, grant, _chatRequest()),
        failure: ModelPluginFailure.timeout,
        message: _timedOut,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      await closed.future.timeout(const Duration(seconds: 3));
    },
  );

  test(
    'chunks are bounded to 16 KiB, wait for callbacks and pause idle timeout',
    () async {
      var payloadBytes = 0;
      final payload = List<int>.generate(48 * 1024, (i) => i % 251);
      final server = await _serve((request) async {
        await _read(request);
        request.response.headers.contentType = ContentType.json;
        request.response.contentLength = payload.length;
        request.response.add(payload);
        await request.response.close();
      });
      final gate = PluginNetworkGate.loopback(
        Uri.parse('https://127.0.0.1:${server.port}'),
        site: ModelPluginSite.qoder,
        uid: _uid,
        timeout: const Duration(seconds: 2),
        idleTimeout: const Duration(milliseconds: 100),
      );
      final grant = gate.issue(PluginNetworkOperation.chat, model: _model);
      final entered = Completer<void>();
      final resume = Completer<void>();
      addTearDown(() async {
        if (!resume.isCompleted) resume.complete();
      });
      var calls = 0;
      final collected = <int>[];
      final pending = _perform(
        gate,
        grant,
        _chatRequest(),
        onChunk: (index, chunk) async {
          calls++;
          expect(index, calls);
          expect(chunk.length, lessThanOrEqualTo(16 * 1024));
          if (index == 1) {
            entered.complete();
            await resume.future;
          }
          payloadBytes += chunk.length;
          collected.addAll(chunk);
        },
      );
      await entered.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(calls, 1);
      resume.complete();
      final reply = await pending.timeout(const Duration(seconds: 5));
      expect(calls, greaterThanOrEqualTo(3));
      expect(payloadBytes, payload.length);
      expect(collected, payload);
      expect(reply.body, payload);
    },
  );

  test(
    'cancellation aborts a chat request while chunk ack is pending',
    () async {
      final arrived = Completer<void>();
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
      });
      final server = await _serve((request) async {
        await _read(request);
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.contentLength = 64 * 1024;
        request.response.add(List<int>.filled(64 * 1024, 0x61));
        await request.response.close();
      });
      final gate = PluginNetworkGate.loopback(
        Uri.parse('https://127.0.0.1:${server.port}'),
        site: ModelPluginSite.qoder,
        uid: _uid,
        timeout: const Duration(seconds: 2),
        idleTimeout: const Duration(seconds: 10),
      );
      final grant = gate.issue(PluginNetworkOperation.chat, model: _model);
      final cancel = Completer<void>();
      final pending = _perform(
        gate,
        grant,
        _chatRequest(),
        cancelled: cancel.future,
        onChunk: (index, chunk) async {
          if (!arrived.isCompleted) arrived.complete();
          await release.future;
        },
      );
      await arrived.future.timeout(const Duration(seconds: 5));
      final watch = Stopwatch()..start();
      cancel.complete();
      await _reject(
        pending,
        failure: ModelPluginFailure.cancelled,
        message: _cancelled,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    },
  );
}

class _CapturedRequest {
  _CapturedRequest(HttpRequest request, this.body)
    : method = request.method,
      path = request.uri.path,
      query = request.uri.query,
      headers = request.headers;

  final String method;
  final String path;
  final String query;
  final List<int> body;
  final HttpHeaders headers;

  String? header(String name) => headers.value(name);
}
