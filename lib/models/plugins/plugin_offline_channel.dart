import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'model_plugin_transport.dart';
import 'plugin_catalog.dart';

/// Offline-only JSONL channel protocol. A different version from the v1 host
/// protocol: v1 hosts reject version 2 and this channel accepts only version 2.
const pluginOfflineProtocol = 'baocode-model-plugin';
const pluginOfflineProtocolVersion = 2;

const pluginOfflineMinFrameBytes = 1024;
const pluginOfflineDefaultMaxFrameBytes = 64 * 1024;
const pluginOfflineAbsoluteMaxFrameBytes = 256 * 1024;

const pluginOfflineDefaultTimeout = Duration(seconds: 30);
const pluginOfflineDefaultPollInterval = Duration(milliseconds: 500);
const pluginOfflineMinPollIntervalMillis = 1;
const pluginOfflineMaxPollIntervalMillis = 60000;
const pluginOfflineDefaultMaxPolls = 5;
const pluginOfflineAbsoluteMaxPolls = 16;
const pluginOfflineMaxCatalogModels = 64;

const _maxEpochMillis = 8640000000000000;

final RegExp _uidPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
final RegExp _syntheticTokenPattern = RegExp(
  r'^synthetic-[A-Za-z0-9][A-Za-z0-9._-]{0,199}$',
);
final RegExp _modelIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');
final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

const Set<String> _readyKeys = {
  'type',
  'id',
  'protocol',
  'protocolVersion',
  'site',
  'package',
  'packageVersion',
  'packageDigest',
  'purpose',
  'generation',
};
const Set<String> _requestKeys = {'type', 'id', 'seq', 'op'};
const Set<String> _completeKeys = {'type', 'id', 'seq', 'result'};
const Set<String> _errorKeys = {'type', 'id', 'code'};
const Set<String> _authCompleteKeys = {
  'uid',
  'expiresAtMillis',
  'syntheticToken',
};
const Set<String> _authCompleteWithIdentityKeys = {
  'uid',
  'expiresAtMillis',
  'syntheticToken',
  'identity',
};
const Set<String> _identityKeys = {'uid', 'label'};
const Set<String> _catalogResultKeys = {'models'};
const Set<String> _modelKeys = {'id', 'name'};

const Set<String> _knownWireCodes = {
  'denied',
  'expired',
  'cancelled',
  'unavailable',
  'unsupported',
  'version_mismatch',
  'site_mismatch',
  'invalid_handshake',
  'invalid_message',
  'too_large',
  'catalog_unavailable',
};

const Map<String, PluginOfflineFailure> _operationErrorFailures = {
  'denied': PluginOfflineFailure.authDenied,
  'expired': PluginOfflineFailure.authExpired,
  'cancelled': PluginOfflineFailure.cancelled,
  'unavailable': PluginOfflineFailure.responderFailed,
  'unsupported': PluginOfflineFailure.protocolFailed,
  'invalid_message': PluginOfflineFailure.protocolFailed,
  'too_large': PluginOfflineFailure.frameTooLarge,
  'catalog_unavailable': PluginOfflineFailure.responderFailed,
};

/// The single operation a channel performs. Auth and catalog never share a
/// channel or process operation.
enum PluginOfflinePurpose {
  simulatedAuth('simulated-auth'),
  simulatedPat('simulated-pat'),
  simulatedCatalog('simulated-catalog');

  const PluginOfflinePurpose(this.wireName);

  final String wireName;
}

/// Approved package identity trusted from the parent side only.
class PluginOfflinePackage {
  const PluginOfflinePackage({
    required this.name,
    required this.version,
    required this.digest,
  });

  final String name;
  final String version;
  final String digest;
}

enum PluginOfflineFailure {
  invalidConfiguration,
  initializationFailed,
  handshakeFailed,
  protocolFailed,
  frameTooLarge,
  responderFailed,
  authDenied,
  authExpired,
  timeout,
  cancelled,
  processExited,
  closed,
}

class PluginOfflineException implements Exception {
  const PluginOfflineException(this.failure, this.message, {this.code});

  final PluginOfflineFailure failure;
  final String message;
  final String? code;

  @override
  String toString() => message;
}

String _messageFor(PluginOfflineFailure failure) => switch (failure) {
  PluginOfflineFailure.invalidConfiguration =>
    'The offline plugin channel configuration is invalid.',
  PluginOfflineFailure.initializationFailed =>
    'The offline plugin channel could not be initialized.',
  PluginOfflineFailure.handshakeFailed =>
    'The offline plugin host handshake failed.',
  PluginOfflineFailure.protocolFailed =>
    'The offline plugin host violated the offline channel protocol.',
  PluginOfflineFailure.frameTooLarge =>
    'The offline plugin frame exceeded the size limit.',
  PluginOfflineFailure.responderFailed =>
    'The simulated offline responder failed.',
  PluginOfflineFailure.authDenied => 'The simulated authorization was denied.',
  PluginOfflineFailure.authExpired => 'The simulated authorization expired.',
  PluginOfflineFailure.timeout => 'The offline plugin operation timed out.',
  PluginOfflineFailure.cancelled =>
    'The offline plugin operation was cancelled.',
  PluginOfflineFailure.processExited =>
    'The offline plugin host exited unexpectedly.',
  PluginOfflineFailure.closed => 'The offline plugin channel is closed.',
};

enum PluginOfflinePollStatus { pending, approved, denied, expired }

/// Synthetic session returned by the simulated exchange step. The reserved
/// `synthetic-` token prefix keeps real credentials out of this prototype.
class PluginOfflineSyntheticSession {
  const PluginOfflineSyntheticSession({
    required this.uid,
    required this.expiresAtMillis,
    required this.syntheticToken,
  });

  final String uid;
  final int expiresAtMillis;
  final String syntheticToken;
}

class PluginOfflineIdentity {
  const PluginOfflineIdentity({required this.uid, required this.label});

  final String uid;
  final String label;
}

class PluginOfflineCatalogModel {
  const PluginOfflineCatalogModel({required this.id, required this.name});

  final String id;
  final String name;
}

class PluginOfflineCatalog {
  const PluginOfflineCatalog({required this.models});

  final List<PluginOfflineCatalogModel> models;
}

/// Pure in-memory responder. No network, browser, filesystem or real plugins
/// are involved; only the parent side calls these methods.
abstract interface class PluginOfflineResponder {
  FutureOr<PluginOfflinePollStatus> poll({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
    required int pollIndex,
  });

  FutureOr<PluginOfflineSyntheticSession> exchange({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  });

  FutureOr<PluginOfflineIdentity> identity({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  });

  FutureOr<PluginOfflineCatalog> catalog({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  });
}

sealed class PluginOfflineResult {
  const PluginOfflineResult({required this.site});

  final ModelPluginSite site;
}

final class PluginOfflineAuthResult extends PluginOfflineResult {
  const PluginOfflineAuthResult({
    required super.site,
    required this.uid,
    required this.expiresAtMillis,
    required this.syntheticToken,
    required this.identity,
  });

  final String uid;
  final int expiresAtMillis;
  final String syntheticToken;
  final PluginOfflineIdentity? identity;
}

final class PluginOfflineCatalogResult extends PluginOfflineResult {
  PluginOfflineCatalogResult({
    required super.site,
    required List<PluginOfflineCatalogModel> models,
  }) : models = List.unmodifiable(models);

  final List<PluginOfflineCatalogModel> models;
}

enum _Stage {
  handshake,
  polling,
  pollApproved,
  awaitingPatExchange,
  exchanged,
  identityDone,
  awaitingCatalog,
  catalogDone,
  finished,
}

/// One bounded offline operation over an already-connected child process.
/// The caller owns process launch and isolation; this channel never starts a
/// process, opens a socket, or forwards stderr.
///
/// Ownership transfers immediately on construction: the channel reclaims
/// [process] exactly once before throwing invalid configuration, before [run]
/// when cancelled before start, and on every terminal path after start.
class PluginOfflineChannel {
  PluginOfflineChannel({
    required this.process,
    required this.site,
    required this.package,
    required this.purpose,
    required this.responder,
    this.maxFrameBytes = pluginOfflineDefaultMaxFrameBytes,
    this.timeout = pluginOfflineDefaultTimeout,
    this.pollInterval = pluginOfflineDefaultPollInterval,
    this.maxPolls = pluginOfflineDefaultMaxPolls,
  }) {
    try {
      _validate();
      operationId = _randomHex(16);
      generation = _randomHex(16);
    } on Object {
      _reclaim();
      rethrow;
    }
  }

  final ModelPluginProcess process;
  final ModelPluginSite site;
  final PluginOfflinePackage package;
  final PluginOfflinePurpose purpose;
  final PluginOfflineResponder responder;
  final int maxFrameBytes;
  final Duration timeout;
  final Duration pollInterval;
  final int maxPolls;

  late final String operationId;
  late final String generation;

  final Random _random = Random.secure();
  final Stopwatch _clock = Stopwatch();
  final List<int> _buffer = <int>[];
  final Completer<PluginOfflineResult> _done = Completer<PluginOfflineResult>();
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  Timer? _timer;
  _Stage _stage = _Stage.handshake;
  bool _started = false;
  bool _settled = false;
  bool _reclaimed = false;
  bool _cancelBeforeStart = false;
  bool _pendingResponse = false;
  int _lastSeq = 0;
  int _pollCount = 0;
  int? _lastPollAtUs;
  PluginOfflineSyntheticSession? _session;
  PluginOfflineIdentity? _identity;
  List<PluginOfflineCatalogModel>? _catalog;

  /// Starts the handshake and returns the single operation result. Calling
  /// [run] again returns the same future.
  Future<PluginOfflineResult> run() {
    if (_started) return _done.future;
    _started = true;
    if (_cancelBeforeStart) {
      _done.completeError(
        PluginOfflineException(
          PluginOfflineFailure.cancelled,
          _messageFor(PluginOfflineFailure.cancelled),
        ),
      );
      return _done.future;
    }
    try {
      _clock.start();
      _timer = Timer(timeout, () => _fail(PluginOfflineFailure.timeout));
      _stdoutSub = process.stdout.listen(
        _onStdout,
        onError: (Object _) => _fail(PluginOfflineFailure.processExited),
        onDone: () => _fail(PluginOfflineFailure.processExited),
      );
      _stderrSub = process.stderr.listen((_) {}, onError: (Object _) {});
      unawaited(
        process.exitCode.then<void>(
          (_) => _onProcessExit(),
          onError: (Object _) => _onProcessExit(),
        ),
      );
      unawaited(_send(_helloFrame()));
    } on Object {
      _fail(PluginOfflineFailure.initializationFailed);
    }
    return _done.future;
  }

  /// Cancels the operation and reclaims the child process exactly once. A
  /// late responder callback after cancellation is ignored and never writes.
  void cancel() {
    if (_started) {
      _fail(PluginOfflineFailure.cancelled);
      return;
    }
    if (_settled) return;
    _settled = true;
    _stage = _Stage.finished;
    _cancelBeforeStart = true;
    _releaseResources();
  }

  void _validate() {
    if (maxFrameBytes < pluginOfflineMinFrameBytes ||
        maxFrameBytes > pluginOfflineAbsoluteMaxFrameBytes) {
      throw _configError();
    }
    final pollMillis = pollInterval.inMilliseconds;
    if (timeout <= Duration.zero ||
        pollMillis < pluginOfflineMinPollIntervalMillis ||
        pollMillis > pluginOfflineMaxPollIntervalMillis ||
        pollInterval != Duration(milliseconds: pollMillis) ||
        maxPolls < 1 ||
        maxPolls > pluginOfflineAbsoluteMaxPolls) {
      throw _configError();
    }
    final release = PluginPackageCatalog.builtIn.release(package.version);
    if (package.name != modelPluginPackageName ||
        release == null ||
        package.digest != release.indexMjsSha256) {
      throw _configError();
    }
  }

  PluginOfflineException _configError() => PluginOfflineException(
    PluginOfflineFailure.invalidConfiguration,
    _messageFor(PluginOfflineFailure.invalidConfiguration),
  );

  String _randomHex(int bytes) {
    final buffer = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  Map<String, Object?> _helloFrame() => <String, Object?>{
    'type': 'hello',
    'id': operationId,
    'protocol': pluginOfflineProtocol,
    'protocolVersion': pluginOfflineProtocolVersion,
    'site': site.wireName,
    'package': package.name,
    'packageVersion': package.version,
    'packageDigest': package.digest,
    'purpose': purpose.wireName,
    'generation': generation,
    'maxFrameBytes': maxFrameBytes,
    if (purpose == PluginOfflinePurpose.simulatedAuth) ...<String, Object?>{
      'maxPolls': maxPolls,
      'pollIntervalMillis': pollInterval.inMilliseconds,
    },
  };

  void _onStdout(List<int> chunk) {
    if (_settled) return;
    var start = 0;
    for (var i = 0; i < chunk.length; i++) {
      if (chunk[i] != 0x0a) continue;
      final segmentLength = i - start;
      if (_buffer.length + segmentLength > maxFrameBytes) {
        _fail(PluginOfflineFailure.frameTooLarge);
        return;
      }
      final line = <int>[..._buffer, ...chunk.sublist(start, i)];
      _buffer.clear();
      start = i + 1;
      if (line.isNotEmpty && line.last == 0x0d) line.removeLast();
      if (line.isEmpty) {
        _fail(_frameFailure());
        return;
      }
      _handleLine(line);
      if (_settled) return;
    }
    if (start < chunk.length) {
      final tailLength = chunk.length - start;
      if (_buffer.length + tailLength > maxFrameBytes) {
        _fail(PluginOfflineFailure.frameTooLarge);
        return;
      }
      _buffer.addAll(chunk.sublist(start));
    }
  }

  PluginOfflineFailure _frameFailure() => _stage == _Stage.handshake
      ? PluginOfflineFailure.handshakeFailed
      : PluginOfflineFailure.protocolFailed;

  void _handleLine(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on Object {
      _fail(_frameFailure());
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      _fail(_frameFailure());
      return;
    }
    if (_stage == _Stage.handshake) {
      _onHandshakeFrame(decoded);
    } else {
      _onOperationFrame(decoded);
    }
  }

  bool _hasExactKeys(Map<String, dynamic> frame, Set<String> keys) {
    if (frame.length != keys.length) return false;
    for (final key in keys) {
      if (!frame.containsKey(key)) return false;
    }
    return true;
  }

  void _onHandshakeFrame(Map<String, dynamic> frame) {
    if (frame['type'] == 'error') {
      if (!_hasExactKeys(frame, _errorKeys)) {
        _fail(PluginOfflineFailure.handshakeFailed);
        return;
      }
      final id = frame['id'];
      final code = frame['code'];
      if (id != operationId || code is! String) {
        _fail(PluginOfflineFailure.handshakeFailed);
        return;
      }
      _fail(
        PluginOfflineFailure.handshakeFailed,
        code: _knownWireCodes.contains(code) ? code : null,
      );
      return;
    }
    if (!_hasExactKeys(frame, _readyKeys) || frame['type'] != 'ready') {
      _fail(PluginOfflineFailure.handshakeFailed);
      return;
    }
    final version = frame['protocolVersion'];
    final matches =
        frame['id'] == operationId &&
        frame['protocol'] == pluginOfflineProtocol &&
        version is int &&
        version == pluginOfflineProtocolVersion &&
        frame['site'] == site.wireName &&
        frame['package'] == package.name &&
        frame['packageVersion'] == package.version &&
        frame['packageDigest'] == package.digest &&
        frame['purpose'] == purpose.wireName &&
        frame['generation'] == generation;
    if (!matches) {
      _fail(PluginOfflineFailure.handshakeFailed);
      return;
    }
    _stage = switch (purpose) {
      PluginOfflinePurpose.simulatedAuth => _Stage.polling,
      PluginOfflinePurpose.simulatedPat => _Stage.awaitingPatExchange,
      PluginOfflinePurpose.simulatedCatalog => _Stage.awaitingCatalog,
    };
  }

  void _onOperationFrame(Map<String, dynamic> frame) {
    if (_settled) return;
    final type = frame['type'];
    if (type == 'error') {
      _onChildError(frame);
      return;
    }
    if (_pendingResponse) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    if (type == 'request') {
      unawaited(_handleRequest(frame));
      return;
    }
    if (type == 'complete') {
      _handleComplete(frame);
      return;
    }
    _fail(PluginOfflineFailure.protocolFailed);
  }

  void _onChildError(Map<String, dynamic> frame) {
    if (!_hasExactKeys(frame, _errorKeys)) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final id = frame['id'];
    final code = frame['code'];
    if (id != operationId || code is! String) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final failure =
        _operationErrorFailures[code] ?? PluginOfflineFailure.protocolFailed;
    _fail(failure, code: _knownWireCodes.contains(code) ? code : null);
  }

  Future<void> _handleRequest(Map<String, dynamic> frame) async {
    if (!_hasExactKeys(frame, _requestKeys)) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final id = frame['id'];
    final seq = frame['seq'];
    final op = frame['op'];
    if (id is! String || id != operationId || seq is! int || op is! String) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    if (seq != _lastSeq + 1) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    if (!_acceptRequest(op)) return;
    _pendingResponse = true;
    _lastSeq = seq;
    Map<String, Object?>? data;
    try {
      data = await _invoke(op);
    } on Object {
      if (!_settled) _fail(PluginOfflineFailure.responderFailed);
      return;
    }
    if (_settled) return;
    if (data == null) {
      _fail(PluginOfflineFailure.responderFailed);
      return;
    }
    final sent = await _send(<String, Object?>{
      'type': 'response',
      'id': operationId,
      'seq': seq,
      'data': data,
    });
    if (!sent || _settled) return;
    _pendingResponse = false;
  }

  bool _acceptRequest(String op) {
    switch (op) {
      case 'auth.poll':
        if (purpose != PluginOfflinePurpose.simulatedAuth ||
            _stage != _Stage.polling ||
            _pollCount >= maxPolls) {
          return _protocolFailure();
        }
        final nowUs = _clock.elapsedMicroseconds;
        final lastUs = _lastPollAtUs;
        if (lastUs != null && nowUs - lastUs < pollInterval.inMicroseconds) {
          return _protocolFailure();
        }
        _lastPollAtUs = nowUs;
        _pollCount++;
        return true;
      case 'auth.exchange':
        if (purpose == PluginOfflinePurpose.simulatedAuth &&
            _stage == _Stage.pollApproved) {
          return true;
        }
        if (purpose == PluginOfflinePurpose.simulatedPat &&
            _stage == _Stage.awaitingPatExchange) {
          return true;
        }
        return _protocolFailure();
      case 'auth.identity':
        if (purpose == PluginOfflinePurpose.simulatedCatalog ||
            _stage != _Stage.exchanged) {
          return _protocolFailure();
        }
        return true;
      case 'catalog':
        if (purpose != PluginOfflinePurpose.simulatedCatalog ||
            _stage != _Stage.awaitingCatalog) {
          return _protocolFailure();
        }
        return true;
      default:
        return _protocolFailure();
    }
  }

  bool _protocolFailure() {
    _fail(PluginOfflineFailure.protocolFailed);
    return false;
  }

  Future<Map<String, Object?>?> _invoke(String op) async {
    switch (op) {
      case 'auth.poll':
        final status = await Future<PluginOfflinePollStatus>.sync(
          () => responder.poll(
            site: site,
            operationId: operationId,
            generation: generation,
            pollIndex: _pollCount,
          ),
        );
        switch (status) {
          case PluginOfflinePollStatus.pending:
            return <String, Object?>{'status': 'pending'};
          case PluginOfflinePollStatus.approved:
            _stage = _Stage.pollApproved;
            return <String, Object?>{'status': 'approved'};
          case PluginOfflinePollStatus.denied:
            _fail(PluginOfflineFailure.authDenied);
            return null;
          case PluginOfflinePollStatus.expired:
            _fail(PluginOfflineFailure.authExpired);
            return null;
        }
      case 'auth.exchange':
        final session = await Future<PluginOfflineSyntheticSession>.sync(
          () => responder.exchange(
            site: site,
            operationId: operationId,
            generation: generation,
          ),
        );
        if (!_uidPattern.hasMatch(session.uid) ||
            !_syntheticTokenPattern.hasMatch(session.syntheticToken) ||
            !_validEpoch(session.expiresAtMillis)) {
          return _responderFailure();
        }
        _session = session;
        _stage = _Stage.exchanged;
        return <String, Object?>{
          'uid': session.uid,
          'expiresAtMillis': session.expiresAtMillis,
          'syntheticToken': session.syntheticToken,
        };
      case 'auth.identity':
        final identity = await Future<PluginOfflineIdentity>.sync(
          () => responder.identity(
            site: site,
            operationId: operationId,
            generation: generation,
          ),
        );
        final session = _session!;
        if (identity.uid != session.uid || !_validLabel(identity.label)) {
          return _responderFailure();
        }
        _identity = identity;
        _stage = _Stage.identityDone;
        return <String, Object?>{'uid': identity.uid, 'label': identity.label};
      case 'catalog':
        final catalog = await Future<PluginOfflineCatalog>.sync(
          () => responder.catalog(
            site: site,
            operationId: operationId,
            generation: generation,
          ),
        );
        final validated = _validateCatalog(catalog);
        if (validated == null) return _responderFailure();
        _catalog = validated;
        _stage = _Stage.catalogDone;
        return <String, Object?>{
          'models': <Object?>[
            for (final model in validated)
              <String, Object?>{'id': model.id, 'name': model.name},
          ],
        };
    }
    return _responderFailure();
  }

  Map<String, Object?>? _responderFailure() {
    _fail(PluginOfflineFailure.responderFailed);
    return null;
  }

  List<PluginOfflineCatalogModel>? _validateCatalog(
    PluginOfflineCatalog catalog,
  ) {
    if (catalog.models.length > pluginOfflineMaxCatalogModels) return null;
    final seen = <String>{};
    final validated = <PluginOfflineCatalogModel>[];
    for (final model in catalog.models) {
      if (!_modelIdPattern.hasMatch(model.id) || !_validLabel(model.name)) {
        return null;
      }
      if (!seen.add(model.id)) return null;
      validated.add(model);
    }
    return List.unmodifiable(validated);
  }

  void _handleComplete(Map<String, dynamic> frame) {
    if (!_hasExactKeys(frame, _completeKeys)) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final id = frame['id'];
    final seq = frame['seq'];
    final result = frame['result'];
    if (id is! String ||
        id != operationId ||
        seq is! int ||
        seq != _lastSeq + 1 ||
        result is! Map<String, dynamic>) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    _lastSeq = seq;
    if (purpose == PluginOfflinePurpose.simulatedCatalog) {
      _completeCatalog(result);
    } else {
      _completeAuth(result);
    }
  }

  void _completeAuth(Map<String, dynamic> result) {
    final hasIdentity = _stage == _Stage.identityDone;
    if (!hasIdentity &&
        (purpose == PluginOfflinePurpose.simulatedPat ||
            _stage != _Stage.exchanged)) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final keys = hasIdentity
        ? _authCompleteWithIdentityKeys
        : _authCompleteKeys;
    if (!_hasExactKeys(result, keys)) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final session = _session!;
    final expiresAt = result['expiresAtMillis'];
    if (result['uid'] != session.uid ||
        expiresAt is! int ||
        expiresAt != session.expiresAtMillis ||
        result['syntheticToken'] != session.syntheticToken) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    PluginOfflineIdentity? identity;
    if (hasIdentity) {
      final rawIdentity = result['identity'];
      if (rawIdentity is! Map<String, dynamic> ||
          !_hasExactKeys(rawIdentity, _identityKeys)) {
        _fail(PluginOfflineFailure.protocolFailed);
        return;
      }
      final expected = _identity!;
      if (rawIdentity['uid'] != expected.uid ||
          rawIdentity['label'] != expected.label) {
        _fail(PluginOfflineFailure.protocolFailed);
        return;
      }
      identity = expected;
    }
    _succeed(
      PluginOfflineAuthResult(
        site: site,
        uid: session.uid,
        expiresAtMillis: session.expiresAtMillis,
        syntheticToken: session.syntheticToken,
        identity: identity,
      ),
    );
  }

  void _completeCatalog(Map<String, dynamic> result) {
    if (_stage != _Stage.catalogDone) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final catalog = _catalog!;
    if (!_hasExactKeys(result, _catalogResultKeys)) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final rawModels = result['models'];
    if (rawModels is! List || rawModels.length != catalog.length) {
      _fail(PluginOfflineFailure.protocolFailed);
      return;
    }
    final models = <PluginOfflineCatalogModel>[];
    for (var i = 0; i < catalog.length; i++) {
      final raw = rawModels[i];
      final expected = catalog[i];
      if (raw is! Map<String, dynamic> ||
          !_hasExactKeys(raw, _modelKeys) ||
          raw['id'] != expected.id ||
          raw['name'] != expected.name) {
        _fail(PluginOfflineFailure.protocolFailed);
        return;
      }
      models.add(expected);
    }
    _succeed(PluginOfflineCatalogResult(site: site, models: models));
  }

  bool _validEpoch(Object? value) =>
      value is int && value > 0 && value <= _maxEpochMillis;

  bool _validLabel(Object? value) =>
      value is String &&
      value.trim().isNotEmpty &&
      value.length <= 128 &&
      !_controlChars.hasMatch(value) &&
      utf8.encode(value).length <= 512;

  Future<bool> _send(Map<String, Object?> frame) async {
    if (_settled) return false;
    final List<int> line;
    try {
      line = utf8.encode(jsonEncode(frame));
    } on Object {
      _fail(PluginOfflineFailure.responderFailed);
      return false;
    }
    if (line.length > maxFrameBytes) {
      _fail(PluginOfflineFailure.frameTooLarge);
      return false;
    }
    final bytes = <int>[...line, 0x0a];
    try {
      await process.write(bytes);
    } on Object {
      if (!_settled) _fail(PluginOfflineFailure.processExited);
      return false;
    }
    return !_settled;
  }

  void _onProcessExit() {
    if (_settled) return;
    _fail(PluginOfflineFailure.processExited);
  }

  void _succeed(PluginOfflineResult result) {
    if (_settled) return;
    _settled = true;
    _stage = _Stage.finished;
    _releaseResources();
    _done.complete(result);
  }

  void _fail(PluginOfflineFailure failure, {String? code}) {
    if (_settled) return;
    _settled = true;
    _stage = _Stage.finished;
    _releaseResources();
    _done.completeError(
      PluginOfflineException(failure, _messageFor(failure), code: code),
    );
  }

  void _releaseResources() {
    _timer?.cancel();
    _timer = null;
    final stdoutSub = _stdoutSub;
    _stdoutSub = null;
    _cancelSubscription(stdoutSub);
    final stderrSub = _stderrSub;
    _stderrSub = null;
    _cancelSubscription(stderrSub);
    _reclaim();
  }

  void _cancelSubscription(StreamSubscription<List<int>>? sub) {
    if (sub == null) return;
    try {
      unawaited(sub.cancel().then<void>((_) {}, onError: (Object _) {}));
    } on Object {
      // Already cancelled or closed.
    }
  }

  void _reclaim() {
    if (_reclaimed) return;
    _reclaimed = true;
    _buffer.clear();
    try {
      process.kill();
    } on Object {
      // Already gone.
    }
    try {
      unawaited(
        process.closeInput().then<void>((_) {}, onError: (Object _) {}),
      );
    } on Object {
      // Input is already closed.
    }
  }
}
