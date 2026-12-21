import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../network/network_proxy_io.dart';
import '../../network/tls.dart';
import 'model_plugin_transport.dart';
import 'plugin_desktop_login.dart';

enum QoderLoginRoute { exchange, identity }

const _defaultTimeout = Duration(seconds: 20);
const _maxRequestBodyBytes = 32 * 1024;
const _maxResponseBodyBytes = 64 * 1024;
const _maxAuthorizationLength = 8 * 1024;
const _exchangePath = '/api/v1/jobToken/exchange';
const _identityPath = '/api/v1/userinfo';
final Uri _productionOrigin = Uri.parse('https://openapi.qoder.sh');
final RegExp _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');

const _notAllowed = ModelPluginException(
  ModelPluginFailure.invalidConfiguration,
  'Qoder login request is not allowed.',
);
const _invalidRequest = ModelPluginException(
  ModelPluginFailure.invalidConfiguration,
  'Qoder login request is invalid.',
);
const _cancelledError = ModelPluginException(
  ModelPluginFailure.cancelled,
  'Qoder login request was cancelled.',
);
const _timeoutError = ModelPluginException(
  ModelPluginFailure.timeout,
  'Qoder login request timed out.',
);
const _failed = ModelPluginException(
  ModelPluginFailure.requestFailed,
  'Qoder login request failed.',
);

final class QoderLoginHttp {
  QoderLoginHttp()
    : _origin = _productionOrigin,
      _loopback = false,
      _timeout = _defaultTimeout;

  @visibleForTesting
  QoderLoginHttp.loopback(Uri origin, {Duration timeout = _defaultTimeout})
    : _origin = _loopbackOrigin(origin),
      _loopback = true,
      _timeout = timeout > Duration.zero
          ? timeout
          : throw ArgumentError.value(timeout, 'timeout');

  final Uri _origin;
  final bool _loopback;
  final Duration _timeout;

  Future<Map<String, dynamic>> request(
    QoderLoginRoute route, {
    required Future<void> cancelled,
    List<int>? body,
    String? authorization,
  }) async {
    if (!_loopback &&
        !pluginPatLoginApprovedSites.contains(ModelPluginSite.qoder)) {
      throw _notAllowed;
    }
    final exchange = route == QoderLoginRoute.exchange;
    if (exchange) {
      if (authorization != null ||
          body == null ||
          body.isEmpty ||
          body.length > _maxRequestBodyBytes) {
        throw _invalidRequest;
      }
    } else if (body != null ||
        authorization == null ||
        authorization.isEmpty ||
        authorization.length > _maxAuthorizationLength ||
        _controlCharacters.hasMatch(authorization)) {
      throw _invalidRequest;
    }

    final abort = _Abort();
    unawaited(
      cancelled.then<void>(
        (_) => abort.stop(_cancelledError),
        onError: (Object _) => abort.stop(_cancelledError),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    if (abort.aborted) throw abort.failure;

    final timer = Timer(_timeout, () => abort.stop(_timeoutError));
    try {
      return await Future.any<Map<String, dynamic>>([
        _send(route, abort, body: body, authorization: authorization),
        abort.whenStopped,
      ]);
    } finally {
      timer.cancel();
    }
  }

  Future<Map<String, dynamic>> _send(
    QoderLoginRoute route,
    _Abort abort, {
    List<int>? body,
    String? authorization,
  }) async {
    try {
      final HttpClient created;
      if (_loopback) {
        created = HttpClient()..findProxy = ((_) => 'DIRECT');
      } else {
        final proxy = await NetworkProxy.instance.resolve();
        if (abort.aborted) throw abort.failure;
        final context = await upstreamSecurityContext();
        if (abort.aborted) throw abort.failure;
        created = HttpClient(context: context)..findProxy = proxy.findProxy;
      }
      final client = created..autoUncompress = false;
      abort.attach(client);
      if (abort.aborted) throw abort.failure;

      final exchange = route == QoderLoginRoute.exchange;
      final request = await client.openUrl(
        exchange ? 'POST' : 'GET',
        _origin.replace(path: exchange ? _exchangePath : _identityPath),
      );
      if (abort.aborted) throw abort.failure;
      request.followRedirects = false;
      request.headers.removeAll(HttpHeaders.acceptEncodingHeader);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (exchange) {
        request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        request.contentLength = body!.length;
        request.add(body);
      } else {
        request.headers.set(HttpHeaders.authorizationHeader, authorization!);
      }

      final response = await request.close();
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if (response.statusCode != HttpStatus.ok ||
          (encoding != null && encoding.toLowerCase() != 'identity') ||
          response.contentLength > _maxResponseBodyBytes) {
        throw _failed;
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        if (bytes.length + chunk.length > _maxResponseBodyBytes) throw _failed;
        bytes.addAll(chunk);
      }
      if (abort.aborted) throw abort.failure;
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) throw _failed;
      return decoded;
    } on Object {
      throw abort.aborted ? abort.failure : _failed;
    } finally {
      abort.close();
    }
  }
}

Uri _loopbackOrigin(Uri origin) {
  if ((origin.scheme != 'http' && origin.scheme != 'https') ||
      !origin.hasAuthority ||
      origin.userInfo.isNotEmpty ||
      origin.host != '127.0.0.1' ||
      !origin.hasPort ||
      origin.port <= 0 ||
      origin.port > 65535 ||
      origin.hasQuery ||
      origin.hasFragment ||
      origin.path.isNotEmpty) {
    throw ArgumentError('Loopback origin must be http(s)://127.0.0.1:<port>.');
  }
  return Uri(scheme: origin.scheme, host: '127.0.0.1', port: origin.port);
}

class _Abort {
  final Completer<void> _signal = Completer<void>();
  HttpClient? _client;
  ModelPluginException? _cause;

  bool get aborted => _cause != null;

  ModelPluginException get failure => _cause ?? _failed;

  Future<Map<String, dynamic>> get whenStopped =>
      _signal.future.then<Map<String, dynamic>>((_) => throw failure);

  void attach(HttpClient client) {
    _client = client;
    if (aborted) close();
  }

  void stop(ModelPluginException cause) {
    if (_cause != null) return;
    _cause = cause;
    if (!_signal.isCompleted) _signal.complete();
    close();
  }

  void close() {
    final client = _client;
    _client = null;
    if (client == null) return;
    try {
      client.close(force: true);
    } on Object {
      // Already closed.
    }
  }
}
