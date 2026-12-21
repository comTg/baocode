import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/plugins/qoder_login_http.dart';
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter_test/flutter_test.dart';

const _sampleBody = '{"personal_token":"sample-pat-1"}';
const _sampleAuth = 'Bearer sample-test-token';
const _fixedNotAllowed = 'Qoder login request is not allowed.';
const _fixedInvalid = 'Qoder login request is invalid.';
const _fixedCancelled = 'Qoder login request was cancelled.';
const _fixedTimeout = 'Qoder login request timed out.';
const _fixedFailed = 'Qoder login request failed.';

final Future<void> _never = Completer<void>().future;

class _Captured {
  _Captured(HttpRequest request, this.body)
    : method = request.method,
      path = request.uri.path,
      query = request.uri.query,
      accept = request.headers.value(HttpHeaders.acceptHeader),
      contentType = request.headers.value(HttpHeaders.contentTypeHeader),
      authorization = request.headers.value(HttpHeaders.authorizationHeader),
      cookie = request.headers.value(HttpHeaders.cookieHeader);

  final String method;
  final String path;
  final String query;
  final String? accept;
  final String? contentType;
  final String? authorization;
  final String? cookie;
  final List<int> body;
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

Future<HttpServer> _serve(
  Future<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() async {
    await server.close(force: true);
  });
  server.listen((request) async {
    try {
      await handler(request);
    } on Object {
      // The client may close the connection early.
    }
  });
  return server;
}

QoderLoginHttp _http(
  HttpServer server, {
  Duration timeout = const Duration(seconds: 5),
}) => QoderLoginHttp.loopback(
  Uri.parse('http://127.0.0.1:${server.port}'),
  timeout: timeout,
);

Future<List<int>> _readAll(HttpRequest request) async {
  final bytes = <int>[];
  await for (final chunk in request) {
    bytes.addAll(chunk);
  }
  return bytes;
}

Future<void> _replyJson(HttpRequest request, String body) async {
  request.response.headers.contentType = ContentType.json;
  request.response.write(body);
  await request.response.close();
}

Future<Map<String, dynamic>> _exchange(
  QoderLoginHttp http, {
  List<int>? body,
  String? authorization,
  Future<void>? cancelled,
}) => http.request(
  QoderLoginRoute.exchange,
  cancelled: cancelled ?? _never,
  body: body ?? utf8.encode(_sampleBody),
  authorization: authorization,
);

Future<Map<String, dynamic>> _identity(
  QoderLoginHttp http, {
  String? authorization = _sampleAuth,
  List<int>? body,
  Future<void>? cancelled,
}) => http.request(
  QoderLoginRoute.identity,
  cancelled: cancelled ?? _never,
  authorization: authorization,
  body: body,
);

Future<void> _expectFailure(
  Future<Map<String, dynamic>> future,
  ModelPluginFailure failure,
  String message, {
  List<String> forbidden = const <String>[],
}) async {
  try {
    await future;
    fail('Expected ModelPluginException');
  } on ModelPluginException catch (error) {
    expect(error.failure, failure);
    expect(error.message, message);
    expect(error.code, isNull);
    for (final text in forbidden) {
      expect(error.toString(), isNot(contains(text)));
    }
  }
}

void main() {
  setUpAll(() => HttpOverrides.global = null);

  test('exchange sends a POST with fixed JSON headers', () async {
    final captured = Completer<_Captured>();
    final server = await _serve((request) async {
      final body = await _readAll(request);
      captured.complete(_Captured(request, body));
      await _replyJson(
        request,
        '{"token":"sample-token","expires_at":1700000000000}',
      );
    });
    final result = await _exchange(_http(server))
        .timeout(const Duration(seconds: 5));
    expect(result, {'token': 'sample-token', 'expires_at': 1700000000000});
    final seen = await captured.future;
    expect(seen.method, 'POST');
    expect(seen.path, '/api/v1/jobToken/exchange');
    expect(seen.query, isEmpty);
    expect(seen.accept, 'application/json');
    expect(seen.contentType, 'application/json');
    expect(seen.authorization, isNull);
    expect(seen.cookie, isNull);
    expect(utf8.decode(seen.body), _sampleBody);
  });

  test('identity sends a GET with authorization and no body', () async {
    final captured = Completer<_Captured>();
    final server = await _serve((request) async {
      final body = await _readAll(request);
      captured.complete(_Captured(request, body));
      await _replyJson(request, '{"uid":"sample-user","name":"Sample"}');
    });
    final result = await _identity(_http(server))
        .timeout(const Duration(seconds: 5));
    expect(result, {'uid': 'sample-user', 'name': 'Sample'});
    final seen = await captured.future;
    expect(seen.method, 'GET');
    expect(seen.path, '/api/v1/userinfo');
    expect(seen.query, isEmpty);
    expect(seen.accept, 'application/json');
    expect(seen.contentType, isNull);
    expect(seen.authorization, _sampleAuth);
    expect(seen.body, isEmpty);
  });

  test('each request uses a fresh client without shared cookies', () async {
    var requests = 0;
    final cookies = <String?>[];
    final server = await _serve((request) async {
      requests++;
      cookies.add(request.headers.value(HttpHeaders.cookieHeader));
      await _readAll(request);
      if (requests == 1) {
        request.response.headers.add(
          HttpHeaders.setCookieHeader,
          'session=sample; Path=/',
        );
      }
      await _replyJson(request, '{}');
    });
    final http = _http(server);
    expect(await _identity(http), isEmpty);
    expect(await _identity(http), isEmpty);
    expect(requests, 2);
    expect(cookies, [null, null]);
  });

  test('loopback transport forces DIRECT without the app proxy', () async {
    final original = NetworkProxy.instance;
    final tracking = _TrackingProxy();
    NetworkProxy.instance = tracking;
    addTearDown(() => NetworkProxy.instance = original);
    final server = await _serve((request) async {
      await _readAll(request);
      await _replyJson(request, '{}');
    });
    await _identity(_http(server));
    await _exchange(_http(server));
    expect(tracking.resolveCalls, 0);
    expect(tracking.findProxyCalls, 0);
  });

  test(
    'production transport stays closed while the site is unapproved',
    () async {
      expect(
        pluginPatLoginApprovedSites.contains(ModelPluginSite.qoder),
        isFalse,
      );
      final original = NetworkProxy.instance;
      final tracking = _TrackingProxy();
      NetworkProxy.instance = tracking;
      addTearDown(() => NetworkProxy.instance = original);
      final http = QoderLoginHttp();
      await _expectFailure(
        _exchange(http),
        ModelPluginFailure.invalidConfiguration,
        _fixedNotAllowed,
        forbidden: [_sampleBody, _sampleAuth],
      );
      await _expectFailure(
        _identity(http),
        ModelPluginFailure.invalidConfiguration,
        _fixedNotAllowed,
        forbidden: [_sampleAuth],
      );
      expect(tracking.resolveCalls, 0);
      expect(tracking.findProxyCalls, 0);
    },
  );

  test('loopback origin accepts only exact 127.0.0.1 http(s) origins', () {
    for (final valid in <String>[
      'http://127.0.0.1:1',
      'http://127.0.0.1:65535',
      'https://127.0.0.1:8443',
    ]) {
      expect(
        () => QoderLoginHttp.loopback(Uri.parse(valid)),
        returnsNormally,
        reason: valid,
      );
    }
    for (final invalid in <String>[
      'http://localhost:8080',
      'http://example.com:8080',
      'http://127.0.0.2:8080',
      'http://0.0.0.0:8080',
      'http://[::1]:8080',
      'ftp://127.0.0.1:8080',
      '//127.0.0.1:8080',
      'http://127.0.0.1',
      'https://127.0.0.1',
      'http://127.0.0.1:0',
      'http://127.0.0.1:8080/',
      'http://127.0.0.1:8080/path',
      'http://127.0.0.1:8080?query=1',
      'http://127.0.0.1:8080#fragment',
      'http://user@127.0.0.1:8080',
      'http://user:pass@127.0.0.1:8080',
    ]) {
      expect(
        () => QoderLoginHttp.loopback(Uri.parse(invalid)),
        throwsArgumentError,
        reason: invalid,
      );
    }
    for (final oversized in <String>[
      'http://127.0.0.1:65536',
      'http://127.0.0.1:70000',
    ]) {
      expect(
        () => QoderLoginHttp.loopback(Uri.parse(oversized)),
        throwsA(anyOf(isA<ArgumentError>(), isA<FormatException>())),
        reason: oversized,
      );
    }
    expect(
      () => QoderLoginHttp.loopback(
        Uri.parse('http://127.0.0.1:8080'),
        timeout: Duration.zero,
      ),
      throwsArgumentError,
    );
  });

  test('request shapes are validated before any outbound connection', () async {
    var hits = 0;
    final server = await _serve((request) async {
      hits++;
      await _readAll(request);
      await _replyJson(request, '{}');
    });
    final http = _http(server);
    final valid = utf8.encode(_sampleBody);
    final oversized = List<int>.filled(32 * 1024 + 1, 0x61);
    final longAuth = 'Bearer ${'a' * (8 * 1024)}';
    final invalidCalls = <Future<Map<String, dynamic>> Function()>[
      () => http.request(QoderLoginRoute.exchange, cancelled: _never),
      () => _exchange(http, body: <int>[]),
      () => _exchange(http, body: oversized),
      () => _exchange(http, authorization: _sampleAuth),
      () => http.request(QoderLoginRoute.identity, cancelled: _never),
      () => _identity(http, authorization: ''),
      () => _identity(http, authorization: 'Bearer sample\nInjected: yes'),
      () => _identity(http, authorization: 'Bearer sample\rInjected: yes'),
      () => _identity(http, authorization: 'Bearer sample\x00'),
      () => _identity(http, authorization: 'Bearer sample\x7f'),
      () => _identity(http, authorization: longAuth),
      () => _identity(http, body: <int>[]),
      () => _identity(http, body: valid),
    ];
    for (final call in invalidCalls) {
      await _expectFailure(
        call(),
        ModelPluginFailure.invalidConfiguration,
        _fixedInvalid,
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(hits, 0);

    final padding = 'a' * (32 * 1024 - 8);
    final maxBody = utf8.encode('{"p":"$padding"}');
    expect(maxBody.length, 32 * 1024);
    final result = await _exchange(
      http,
      body: maxBody,
    ).timeout(const Duration(seconds: 5));
    expect(result, isEmpty);
    expect(hits, 1);
  });

  test(
    'already cancelled requests fail before any outbound connection',
    () async {
      var hits = 0;
      final server = await _serve((request) async {
        hits++;
        await _readAll(request);
        await _replyJson(request, '{}');
      });
      final http = _http(server);
      final completed = Completer<void>()..complete();
      await _expectFailure(
        _exchange(http, cancelled: completed.future),
        ModelPluginFailure.cancelled,
        _fixedCancelled,
        forbidden: [_sampleBody],
      );
      final errored = Completer<void>();
      final pending = _identity(http, cancelled: errored.future);
      errored.completeError(StateError('sample-cancel-detail'));
      await _expectFailure(
        pending,
        ModelPluginFailure.cancelled,
        _fixedCancelled,
        forbidden: [_sampleAuth, 'sample-cancel-detail'],
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(hits, 0);
    },
  );

  test(
    'cancellation aborts an in-flight request and late connection',
    () async {
      final arrived = Completer<void>();
      final release = Completer<void>();
      final server = await _serve((request) async {
        await _readAll(request);
        if (!arrived.isCompleted) arrived.complete();
        await release.future;
        await _replyJson(request, '{"late":true}');
      });
      final cancel = Completer<void>();
      final pending = _exchange(
        _http(server, timeout: const Duration(seconds: 5)),
        cancelled: cancel.future,
      );
      await arrived.future.timeout(const Duration(seconds: 5));
      final watch = Stopwatch()..start();
      cancel.complete();
      await _expectFailure(
        pending,
        ModelPluginFailure.cancelled,
        _fixedCancelled,
        forbidden: [_sampleBody],
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    },
  );

  test('timeout covers the response body and closes the connection', () async {
    final release = Completer<void>();
    final server = await _serve((request) async {
      await _readAll(request);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"partial":');
      await request.response.flush();
      await release.future;
      await request.response.close();
    });
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
    });
    final watch = Stopwatch()..start();
    await _expectFailure(
      _identity(_http(server, timeout: const Duration(milliseconds: 150))),
      ModelPluginFailure.timeout,
      _fixedTimeout,
      forbidden: [_sampleAuth],
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  test('redirects are not followed', () async {
    var targetHits = 0;
    final server = await _serve((request) async {
      await _readAll(request);
      if (request.uri.path == '/redirected') {
        targetHits++;
        await _replyJson(request, '{"redirected":true}');
        return;
      }
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(HttpHeaders.locationHeader, '/redirected');
      await request.response.close();
    });
    await _expectFailure(
      _exchange(_http(server)),
      ModelPluginFailure.requestFailed,
      _fixedFailed,
      forbidden: [_sampleBody],
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(targetHits, 0);
  });

  test('non-200 responses are rejected with a fixed error', () async {
    final statuses = <int>[
      HttpStatus.unauthorized,
      HttpStatus.internalServerError,
      HttpStatus.noContent,
    ];
    var index = 0;
    final server = await _serve((request) async {
      await _readAll(request);
      final status = statuses[index++];
      request.response.statusCode = status;
      if (status != HttpStatus.noContent) {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"error":"sample-error-detail"}');
      }
      await request.response.close();
    });
    for (var i = 0; i < statuses.length; i++) {
      await _expectFailure(
        _identity(_http(server)),
        ModelPluginFailure.requestFailed,
        _fixedFailed,
        forbidden: [_sampleAuth, 'sample-error-detail'],
      );
    }
    expect(index, statuses.length);
  });

  test('responses over 64 KiB are rejected even when chunked', () async {
    final server = await _serve((request) async {
      await _readAll(request);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"pad":"');
      final chunk = List<int>.filled(1024, 0x61);
      for (var i = 0; i < 70; i++) {
        request.response.add(chunk);
        await request.response.flush();
      }
      request.response.write('"}');
      await request.response.close();
    });
    await _expectFailure(
      _identity(_http(server)),
      ModelPluginFailure.requestFailed,
      _fixedFailed,
      forbidden: [_sampleAuth],
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  test('a 64 KiB JSON response is accepted', () async {
    final padding = 'a' * (64 * 1024 - 10);
    final payload = '{"pad":"$padding"}';
    expect(utf8.encode(payload).length, 64 * 1024);
    final server = await _serve((request) async {
      await _readAll(request);
      await _replyJson(request, payload);
    });
    final result = await _identity(_http(server));
    expect(result['pad'], padding);
  });

  test('compressed responses are rejected without auto-decoding', () async {
    String? acceptEncoding;
    final server = await _serve((request) async {
      await _readAll(request);
      acceptEncoding = request.headers.value(HttpHeaders.acceptEncodingHeader);
      request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      request.response.headers.contentType = ContentType.json;
      request.response.add(gzip.encode(utf8.encode('{"uid":"sample-user"}')));
      await request.response.close();
    });
    await _expectFailure(
      _identity(_http(server)),
      ModelPluginFailure.requestFailed,
      _fixedFailed,
      forbidden: [_sampleAuth, 'sample-user'],
    );
    expect(acceptEncoding, isNull);
  });

  test('malformed or non-object JSON responses are rejected', () async {
    final payloads = <List<int>>[
      utf8.encode('not json secret-response-marker'),
      utf8.encode('[1,2,3]'),
      utf8.encode('"string"'),
      <int>[0xff, 0xfe, 0xfd],
      <int>[],
      utf8.encode('{"pad":"secret-response-marker"'),
    ];
    for (final payload in payloads) {
      final server = await _serve((request) async {
        await _readAll(request);
        request.response.headers.contentType = ContentType.json;
        request.response.add(payload);
        await request.response.close();
      });
      await _expectFailure(
        _identity(_http(server)),
        ModelPluginFailure.requestFailed,
        _fixedFailed,
        forbidden: [_sampleAuth, 'secret-response-marker', '127.0.0.1'],
      );
      await server.close(force: true);
    }
  });

  test('transport exceptions are sanitized', () async {
    final server = await _serve((request) async {
      await _readAll(request);
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    });
    await _expectFailure(
      _exchange(_http(server)),
      ModelPluginFailure.requestFailed,
      _fixedFailed,
      forbidden: [_sampleBody, _sampleAuth, '127.0.0.1', '${server.port}'],
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close(force: true);
    await _expectFailure(
      _identity(
        QoderLoginHttp.loopback(
          Uri.parse('http://127.0.0.1:$port'),
          timeout: const Duration(seconds: 2),
        ),
      ),
      ModelPluginFailure.requestFailed,
      _fixedFailed,
      forbidden: [_sampleAuth, '$port', '127.0.0.1'],
    );
  });
}
