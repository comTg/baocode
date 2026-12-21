import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../network/network_proxy_io.dart';
import '../../network/tls.dart';
import 'model_plugin_transport.dart';

const Set<ModelPluginSite> pluginNetworkApprovedSites = <ModelPluginSite>{};

const _defaultTimeout = Duration(seconds: 20);
const _defaultIdleTimeout = Duration(seconds: 90);
const _grantValidity = Duration(seconds: 30);
const _maxChatBodyBytes = 4 * 1024 * 1024;
const _maxCatalogResponseBytes = 1024 * 1024;
const _maxChunkBytes = 16 * 1024;
const _maxHeaderCount = 40;
const _maxHeaderValueBytes = 8 * 1024;
const _maxResponseContentTypeBytes = 4 * 1024;
const _catalogPath = '/algo/api/v2/model/list';
const _catalogQuery = 'Encode=1';
const _chatPath = '/algo/api/v2/service/pro/sse/agent_chat_generation';
const _chatQuery = 'FetchKeys=llm_model_result&AgentId=agent_common&Encode=1';

const Map<ModelPluginSite, String> _productionOrigins = {
  ModelPluginSite.qoder: 'https://api3.qoder.sh',
  ModelPluginSite.qoderCn: 'https://gateway.qoder.com.cn',
};

const Set<String> _allowedHeaders = <String>{
  'accept',
  'accept-encoding',
  'content-type',
  'authorization',
  'cache-control',
  'user-agent',
  'login-version',
  'x-request-id',
  'x-model-key',
  'x-model-source',
  'cosy-business-product',
  'cosy-business-type',
  'cosy-clientip',
  'cosy-clienttype',
  'cosy-data-policy',
  'cosy-date',
  'cosy-key',
  'cosy-machineid',
  'cosy-machinetoken',
  'cosy-machinetype',
  'cosy-machineos',
  'cosy-machinecode',
  'cosy-machinehostname',
  'cosy-scene',
  'cosy-user',
  'cosy-version',
};

const Set<String> _forbiddenHeaders = <String>{
  'cosy-paid-confirmed',
  'cookie',
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
};

final RegExp _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _modelPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');
final Random _random = Random.secure();

const _notAllowed = ModelPluginException(
  ModelPluginFailure.invalidConfiguration,
  'Plugin network request is not allowed.',
);
const _cancelledError = ModelPluginException(
  ModelPluginFailure.cancelled,
  'Plugin network request was cancelled.',
);
const _timeoutError = ModelPluginException(
  ModelPluginFailure.timeout,
  'Plugin network request timed out.',
);
const _failed = ModelPluginException(
  ModelPluginFailure.requestFailed,
  'Plugin network request failed.',
);

enum PluginNetworkOperation { catalog, chat }

final class PluginNetworkGrant {
  const PluginNetworkGrant._({
    required this.site,
    required this.accountGeneration,
    required this.operation,
    required this.operationId,
    required this.model,
    required this.issuedAt,
    required this.expiresAt,
  });

  final ModelPluginSite site;
  final int accountGeneration;
  final PluginNetworkOperation operation;
  final String operationId;
  final String? model;
  final DateTime issuedAt;
  final DateTime expiresAt;
}

final class PluginNetworkRequest {
  const PluginNetworkRequest({
    required this.method,
    required this.url,
    required this.headers,
    this.body,
  });

  final String method;
  final String url;

  /// `(name, value)` pairs, in order. Names are validated case-insensitively.
  final List<(String, String)> headers;
  final List<int>? body;
}

final class PluginNetworkHead {
  const PluginNetworkHead({
    required this.statusCode,
    required this.contentType,
  });

  final int statusCode;
  final String? contentType;
}

final class PluginNetworkGate {
  PluginNetworkGate({
    required ModelPluginSite site,
    required String uid,
    Duration idleTimeout = _defaultIdleTimeout,
    DateTime Function()? now,
  }) : this._(
         site,
         _validUid(uid),
         _productionOrigin(site),
         _productionOrigin(site),
         false,
         _defaultTimeout,
         _positiveDuration(idleTimeout, 'idleTimeout'),
         now ?? DateTime.now,
       );

  @visibleForTesting
  PluginNetworkGate.loopback(
    Uri origin, {
    required ModelPluginSite site,
    required String uid,
    Duration timeout = _defaultTimeout,
    Duration idleTimeout = _defaultIdleTimeout,
    DateTime Function()? now,
  }) : this._(
         site,
         _validUid(uid),
         _productionOrigin(site),
         _loopbackOrigin(origin),
         true,
         _positiveDuration(timeout, 'timeout'),
         _positiveDuration(idleTimeout, 'idleTimeout'),
         now ?? DateTime.now,
       );

  PluginNetworkGate._(
    this.site,
    this.uid,
    this._origin,
    this._dialOrigin,
    this._loopback,
    this._timeout,
    this._idleTimeout,
    this._now,
  );

  final ModelPluginSite site;
  final String uid;
  final Uri _origin;
  final Uri _dialOrigin;
  final bool _loopback;
  final Duration _timeout;
  final Duration _idleTimeout;
  final DateTime Function() _now;

  int _generation = 0;
  final Set<String> _used = <String>{};
  final Set<String> _violations = <String>{};

  int get generation => _generation;

  void revoke() {
    _generation++;
  }

  bool isViolated(String operationId) => _violations.contains(operationId);

  PluginNetworkGrant issue(PluginNetworkOperation operation, {String? model}) {
    if (operation == PluginNetworkOperation.chat) {
      if (model == null || !_modelPattern.hasMatch(model)) {
        throw ArgumentError.value(model, 'model');
      }
    } else if (model != null) {
      throw ArgumentError.value(model, 'model');
    }
    final issued = _now().toUtc();
    final operationId = _newOperationId();
    return PluginNetworkGrant._(
      site: site,
      accountGeneration: _generation,
      operation: operation,
      operationId: operationId,
      model: model,
      issuedAt: issued,
      expiresAt: issued.add(_grantValidity),
    );
  }

  Future<void> perform(
    PluginNetworkGrant grant,
    PluginNetworkRequest request, {
    required Future<void> cancelled,
    required Future<void> Function(PluginNetworkHead head) onHead,
    required Future<void> Function(int index, List<int> chunk) onChunk,
  }) async {
    final validated = _validate(grant, request);
    final abort = _Abort();
    unawaited(
      cancelled.then<void>(
        (_) => abort.stop(_cancelledError),
        onError: (Object _) => abort.stop(_cancelledError),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    if (abort.aborted) throw abort.failure;
    await Future.any<void>([
      _send(validated, abort, onHead: onHead, onChunk: onChunk),
      abort.whenStopped,
    ]);
  }

  _ValidatedRequest _validate(
    PluginNetworkGrant grant,
    PluginNetworkRequest request,
  ) {
    Never reject() {
      _violations.add(grant.operationId);
      throw _notAllowed;
    }

    if (_used.contains(grant.operationId) ||
        _violations.contains(grant.operationId)) {
      reject();
    }
    _used.add(grant.operationId);
    if (!_loopback && !pluginNetworkApprovedSites.contains(site)) reject();
    if (grant.site != site ||
        grant.accountGeneration != _generation ||
        grant.operation != PluginNetworkOperation.catalog &&
            grant.operation != PluginNetworkOperation.chat) {
      reject();
    }
    final now = _now().toUtc();
    if (!now.isBefore(grant.expiresAt) || now.isBefore(grant.issuedAt)) {
      reject();
    }
    if (grant.operation == PluginNetworkOperation.chat &&
        (grant.model == null || !_modelPattern.hasMatch(grant.model!))) {
      reject();
    }

    final uri = Uri.tryParse(request.url);
    if (uri == null ||
        uri.scheme != _origin.scheme ||
        uri.host != _origin.host ||
        uri.port != _origin.port ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      reject();
    }
    final catalog = grant.operation == PluginNetworkOperation.catalog;
    if (catalog) {
      if (request.method != 'GET' ||
          uri.path != _catalogPath ||
          uri.query != _catalogQuery ||
          request.body != null) {
        reject();
      }
    } else if (request.method != 'POST' ||
        uri.path != _chatPath ||
        uri.query != _chatQuery ||
        request.body == null ||
        request.body!.isEmpty ||
        request.body!.length > _maxChatBodyBytes) {
      reject();
    }

    if (request.headers.length > _maxHeaderCount) reject();
    final seen = <String>{};
    String? user;
    String? dataPolicy;
    String? modelKey;
    for (final (name, value) in request.headers) {
      final lower = name.toLowerCase();
      if (lower.isEmpty ||
          _forbiddenHeaders.contains(lower) ||
          lower.startsWith('proxy-') ||
          lower.startsWith('x-magpie-') ||
          !_allowedHeaders.contains(lower) ||
          !seen.add(lower)) {
        reject();
      }
      if (utf8.encode(value).length > _maxHeaderValueBytes ||
          _controlCharacters.hasMatch(value)) {
        reject();
      }
      if (lower == 'accept-encoding' && value != 'identity') reject();
      if (lower == 'cosy-user') user = value;
      if (lower == 'cosy-data-policy') dataPolicy = value;
      if (lower == 'x-model-key') modelKey = value;
    }
    if (user != uid) reject();
    if (dataPolicy != 'disagree') reject();
    if (!catalog && (grant.model == null || modelKey != grant.model)) reject();

    return _ValidatedRequest(
      catalog: catalog,
      uri: uri,
      method: request.method,
      headers: List<(String, String)>.unmodifiable(request.headers),
      body: request.body == null ? null : List<int>.unmodifiable(request.body!),
    );
  }

  Future<void> _send(
    _ValidatedRequest validated,
    _Abort abort, {
    required Future<void> Function(PluginNetworkHead head) onHead,
    required Future<void> Function(int index, List<int> chunk) onChunk,
  }) async {
    StreamIterator<List<int>>? iterator;
    Timer? timer;
    void armIdle() {
      timer?.cancel();
      timer = Timer(_idleTimeout, () => abort.stop(_timeoutError));
    }

    try {
      timer = Timer(_timeout, () => abort.stop(_timeoutError));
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

      final target = _loopback
          ? Uri(
              scheme: _dialOrigin.scheme,
              host: _dialOrigin.host,
              port: _dialOrigin.port,
              path: validated.uri.path,
              query: validated.uri.query,
            )
          : validated.uri;
      final request = await client.openUrl(validated.method, target);
      if (abort.aborted) throw abort.failure;
      request.followRedirects = false;
      request.headers.removeAll(HttpHeaders.acceptEncodingHeader);
      for (final (name, value) in validated.headers) {
        request.headers.set(name, value);
      }
      final body = validated.body;
      if (body != null) {
        request.contentLength = body.length;
        request.add(body);
      }

      final response = await request.close();
      if (abort.aborted) throw abort.failure;
      if (!validated.catalog) {
        timer?.cancel();
        timer = null;
      }
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if (encoding != null && encoding.toLowerCase() != 'identity') {
        throw _failed;
      }
      if (validated.catalog &&
          response.contentLength > _maxCatalogResponseBytes) {
        throw _failed;
      }
      final contentType = response.headers.value(HttpHeaders.contentTypeHeader);
      if (contentType != null &&
          (utf8.encode(contentType).length > _maxResponseContentTypeBytes ||
              _controlCharacters.hasMatch(contentType))) {
        throw _failed;
      }
      await _wait(
        onHead(
          PluginNetworkHead(
            statusCode: response.statusCode,
            contentType: contentType,
          ),
        ),
        abort,
      );
      if (abort.aborted) throw abort.failure;

      iterator = StreamIterator<List<int>>(response);
      var index = 0;
      var total = 0;
      if (!validated.catalog) armIdle();
      while (await _wait(iterator.moveNext(), abort)) {
        if (!validated.catalog) {
          timer?.cancel();
          timer = null;
        }
        final data = iterator.current;
        for (var offset = 0; offset < data.length; offset += _maxChunkBytes) {
          final end = offset + _maxChunkBytes < data.length
              ? offset + _maxChunkBytes
              : data.length;
          final piece = data.sublist(offset, end);
          if (validated.catalog) {
            total += piece.length;
            if (total > _maxCatalogResponseBytes) throw _failed;
          }
          await _wait(onChunk(++index, piece), abort);
          if (abort.aborted) throw abort.failure;
        }
        if (!validated.catalog) armIdle();
      }
      timer?.cancel();
      timer = null;
      if (abort.aborted) throw abort.failure;
    } on Object {
      throw abort.aborted ? abort.failure : _failed;
    } finally {
      timer?.cancel();
      if (iterator != null) {
        try {
          await iterator.cancel();
        } on Object {
          // Already closed.
        }
      }
      abort.close();
    }
  }
}

final class _ValidatedRequest {
  const _ValidatedRequest({
    required this.catalog,
    required this.uri,
    required this.method,
    required this.headers,
    required this.body,
  });

  final bool catalog;
  final Uri uri;
  final String method;
  final List<(String, String)> headers;
  final List<int>? body;
}

String _newOperationId() => [
  for (var i = 0; i < 16; i++)
    _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

String _validUid(String uid) {
  if (uid.isEmpty || uid.length > 128 || _controlCharacters.hasMatch(uid)) {
    throw ArgumentError.value(uid, 'uid');
  }
  return uid;
}

Duration _positiveDuration(Duration value, String name) {
  if (value <= Duration.zero) throw ArgumentError.value(value, name);
  return value;
}

Uri _productionOrigin(ModelPluginSite site) =>
    Uri.parse(_productionOrigins[site]!);

Uri _loopbackOrigin(Uri origin) {
  if (origin.scheme != 'https' ||
      !origin.hasAuthority ||
      origin.userInfo.isNotEmpty ||
      origin.host != '127.0.0.1' ||
      !origin.hasPort ||
      origin.port <= 0 ||
      origin.port > 65535 ||
      origin.hasQuery ||
      origin.hasFragment ||
      origin.path.isNotEmpty) {
    throw ArgumentError('Loopback origin must be https://127.0.0.1:<port>.');
  }
  return Uri(scheme: 'https', host: '127.0.0.1', port: origin.port);
}

Future<T> _wait<T>(Future<T> future, _Abort abort) => Future.any<T>([
  future,
  abort._signal.future.then<T>((_) => throw abort.failure),
]);

class _Abort {
  final Completer<void> _signal = Completer<void>();
  HttpClient? _client;
  ModelPluginException? _cause;

  bool get aborted => _cause != null;

  ModelPluginException get failure => _cause ?? _failed;

  Future<void> get whenStopped =>
      _signal.future.then<void>((_) => throw failure);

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
