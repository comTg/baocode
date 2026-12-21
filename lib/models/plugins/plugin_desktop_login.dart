import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;

import 'model_plugin_transport.dart';
import 'plugin_accounts.dart';

/// Separate desktop deadline for waiting on one browser authorization.
const pluginDesktopLoginDefaultTimeout = Duration(minutes: 10);

const _authorizationPath = '/device/selectAccounts';
const _challengeMethod = 'S256';
const _windowChannel = MethodChannel('baocode/window');
const _linuxBrowserExecutable = '/usr/bin/xdg-open';
const _authorizationQueryKeys = <String>{
  'challenge',
  'challenge_method',
  'client_id',
  'machine_id',
  'nonce',
};
const _maxEpochMillis = 8640000000000000;

final RegExp _challengePattern = RegExp(r'^[A-Za-z0-9_-]{43}$');
final RegExp _noncePattern = RegExp(r'^[A-Za-z0-9_-]{16,128}$');
final RegExp _machineIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');
final RegExp _transactionPattern = RegExp(r'^[A-Za-z0-9_-]{16,128}$');
final RegExp _clientIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');
final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

/// Trusted desktop login client identity for one approved site.
class PluginDesktopLoginClient {
  const PluginDesktopLoginClient({required this.clientId});

  final String clientId;
}

/// Compile-time, per-site approved desktop login clients.
///
/// Intentionally empty: no verified authorization configuration for a desktop
/// login client exists yet. Entries may only be added here after the site's
/// client authorization is reviewed; they must never come from settings,
/// project files, the plugin catalog or remote input.
const Map<ModelPluginSite, PluginDesktopLoginClient>
pluginDesktopLoginApprovedClients =
    <ModelPluginSite, PluginDesktopLoginClient>{};

enum PluginDesktopLoginFailure {
  notApproved,
  invalidConfiguration,
  storageUnavailable,
  confirmationDeclined,
  confirmationFailed,
  cancelled,
  timeout,
  invalidOperation,
  browserFailed,
  operationFailed,
  mismatch,
  invalidCredential,
  expired,
}

/// Fixed, sanitized desktop login failure.
class PluginDesktopLoginException implements Exception {
  const PluginDesktopLoginException(this.failure);

  final PluginDesktopLoginFailure failure;

  String get message => switch (failure) {
    PluginDesktopLoginFailure.notApproved =>
      'Desktop login is not approved for this site',
    PluginDesktopLoginFailure.invalidConfiguration =>
      'Desktop login is not configured',
    PluginDesktopLoginFailure.storageUnavailable =>
      'Secure storage is unavailable',
    PluginDesktopLoginFailure.confirmationDeclined =>
      'Login confirmation was declined',
    PluginDesktopLoginFailure.confirmationFailed => 'Login confirmation failed',
    PluginDesktopLoginFailure.cancelled => 'Login was cancelled',
    PluginDesktopLoginFailure.timeout => 'Login timed out',
    PluginDesktopLoginFailure.invalidOperation => 'Login operation is invalid',
    PluginDesktopLoginFailure.browserFailed =>
      'System browser could not be opened',
    PluginDesktopLoginFailure.operationFailed => 'Login operation failed',
    PluginDesktopLoginFailure.mismatch =>
      'Login result did not match this attempt',
    PluginDesktopLoginFailure.invalidCredential =>
      'Login credential is invalid',
    PluginDesktopLoginFailure.expired => 'Login credential is expired',
  };

  @override
  String toString() => 'PluginDesktopLoginException(${failure.name}): $message';
}

typedef PluginDesktopLoginOperationFactory =
    FutureOr<PluginDesktopLoginOperation> Function(ModelPluginSite site);

/// One-time device login operation, created fresh for each browser attempt.
///
/// The plugin supplies the complete [authorizationUrl] unchanged; this
/// boundary validates it and never rebuilds or reorders its parameters.
abstract interface class PluginDesktopLoginOperation {
  String get authorizationUrl;
  String get transactionId;
  Future<PluginDesktopLoginResult> get completion;
  void cancel();
}

/// Completion result bound to the initiating site, transaction and machine.
class PluginDesktopLoginResult {
  const PluginDesktopLoginResult({
    required this.site,
    required this.transactionId,
    required this.machineId,
    required this.credential,
  });

  final ModelPluginSite site;
  final String transactionId;
  final String machineId;
  final PluginLoginCredential credential;

  @override
  String toString() => 'PluginDesktopLoginResult(redacted)';
}

/// Browser handoff boundary for [PluginAccountLoginAdapter].
///
/// Produces no network requests or tokens itself: an approved site's injected
/// operation supplies the authorization URL and completion result. The default
/// compile-time policy has no approved client configuration, so production
/// callers fail closed before any precheck, validation, browser call or
/// operation start.
class PluginDesktopLoginAdapter implements PluginAccountLoginAdapter {
  factory PluginDesktopLoginAdapter({
    required Future<bool> Function(ModelPluginSite site) confirmUser,
    required Future<bool> Function() isSecureStorageAvailable,
    DateTime Function()? now,
    Duration timeout = pluginDesktopLoginDefaultTimeout,
  }) => PluginDesktopLoginAdapter._(
    approvedClients: pluginDesktopLoginApprovedClients,
    operationFactory: null,
    confirmUser: confirmUser,
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: _openSystemBrowser,
    now: now,
    timeout: timeout,
  );

  @visibleForTesting
  factory PluginDesktopLoginAdapter.forTesting({
    required Map<ModelPluginSite, PluginDesktopLoginClient> approvedClients,
    required PluginDesktopLoginOperationFactory operationFactory,
    required Future<bool> Function(ModelPluginSite site) confirmUser,
    required Future<bool> Function() isSecureStorageAvailable,
    required Future<bool> Function(String url) openInBrowser,
    DateTime Function()? now,
    Duration timeout = pluginDesktopLoginDefaultTimeout,
  }) => PluginDesktopLoginAdapter._(
    approvedClients: Map.unmodifiable(approvedClients),
    operationFactory: operationFactory,
    confirmUser: confirmUser,
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: openInBrowser,
    now: now,
    timeout: timeout,
  );

  PluginDesktopLoginAdapter._({
    required this._approvedClients,
    required this._operationFactory,
    required this._confirmUser,
    required this._isSecureStorageAvailable,
    required this._openInBrowser,
    required DateTime Function()? now,
    required Duration timeout,
  }) : _now = now ?? DateTime.now,
       _timeout = timeout {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
  }

  final Map<ModelPluginSite, PluginDesktopLoginClient> _approvedClients;
  final PluginDesktopLoginOperationFactory? _operationFactory;
  final Future<bool> Function(ModelPluginSite site) _confirmUser;
  final Future<bool> Function() _isSecureStorageAvailable;
  final Future<bool> Function(String url) _openInBrowser;
  final DateTime Function() _now;
  final Duration _timeout;

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) async {
    final client = _approvedClients[site];
    if (client == null) {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.notApproved,
      );
    }
    if (!_clientIdPattern.hasMatch(client.clientId)) {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.invalidConfiguration,
      );
    }
    final factory = _operationFactory;
    if (factory == null) {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.invalidConfiguration,
      );
    }
    if (cancellation.isCancelled) {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.cancelled,
      );
    }
    final stop = _StopRace(cancellation, _timeout);
    PluginDesktopLoginOperation? operation;
    try {
      final confirmed = await _race<bool>(
        stop,
        Future<bool>.sync(() => _confirmUser(site)),
      );
      _requireOutcomeBool(
        confirmed,
        error: PluginDesktopLoginFailure.confirmationFailed,
        whenFalse: PluginDesktopLoginFailure.confirmationDeclined,
      );
      _throwIfStopped(stop);

      final storage = await _race<bool>(
        stop,
        Future<bool>.sync(_isSecureStorageAvailable),
      );
      _requireOutcomeBool(
        storage,
        error: PluginDesktopLoginFailure.storageUnavailable,
      );
      _throwIfStopped(stop);

      final factoryFuture = Future<PluginDesktopLoginOperation>.sync(
        () => factory(site),
      );
      final created = await _race<PluginDesktopLoginOperation>(
        stop,
        factoryFuture,
      );
      final createdFailure = created.failure;
      if (createdFailure != null) {
        unawaited(
          factoryFuture.then<void>(_cancelOperation, onError: (Object _) {}),
        );
        throw PluginDesktopLoginException(createdFailure);
      }
      final current = _requireOutcomeValue(
        created,
        error: PluginDesktopLoginFailure.operationFailed,
      );
      operation = current;
      _throwIfStopped(stop);

      final verified = _readOperation(
        current,
        site: site,
        clientId: client.clientId,
      );
      _throwIfStopped(stop);

      final opened = await _race<bool>(
        stop,
        Future<bool>.sync(() => _openInBrowser(verified.authorizationUrl)),
      );
      _requireOutcomeBool(
        opened,
        error: PluginDesktopLoginFailure.browserFailed,
      );
      _throwIfStopped(stop);

      final awaited = await _race<PluginDesktopLoginResult>(
        stop,
        Future<PluginDesktopLoginResult>.sync(() => current.completion),
      );
      final result = _requireOutcomeValue(
        awaited,
        error: PluginDesktopLoginFailure.operationFailed,
      );
      _throwIfStopped(stop);
      return _validatedCredential(
        site: site,
        transactionId: verified.transactionId,
        machineId: verified.machineId,
        result: result,
        nowMillis: _now().millisecondsSinceEpoch,
      );
    } on PluginDesktopLoginException {
      rethrow;
    } on Object {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.operationFailed,
      );
    } finally {
      stop.dispose();
      final current = operation;
      if (current != null) {
        _cancelOperation(current);
      }
    }
  }
}

Future<bool> _openSystemBrowser(String url) => _openSensitiveUrl(url);

/// Independent opener for the fixed authorization page, with an injectable
/// platform and process runner for tests. It never logs, never uses a shell,
/// and turns every failure into false.
@visibleForTesting
Future<bool> openPluginDesktopLoginUrlForTesting(
  String url, {
  TargetPlatform? platform,
  Future<ProcessResult> Function(
    String executable,
    List<String> arguments, {
    required bool runInShell,
  })?
  runProcess,
}) => _openSensitiveUrl(url, platform: platform, runProcess: runProcess);

Future<bool> _openSensitiveUrl(
  String url, {
  TargetPlatform? platform,
  Future<ProcessResult> Function(
    String executable,
    List<String> arguments, {
    required bool runInShell,
  })?
  runProcess,
}) async {
  try {
    if (kIsWeb) return false;
    if (_parseAuthorizationUrl(url) == null) return false;
    switch (platform ?? defaultTargetPlatform) {
      case TargetPlatform.windows:
        final opened = await _windowChannel.invokeMethod<bool>(
          'open',
          <String, Object?>{'target': url},
        );
        return opened == true;
      case TargetPlatform.linux:
        final result = await (runProcess ?? _runLinuxProcess)(
          _linuxBrowserExecutable,
          <String>[url],
          runInShell: false,
        );
        return result.exitCode == 0;
      default:
        return false;
    }
  } on Object {
    return false;
  }
}

Future<ProcessResult> _runLinuxProcess(
  String executable,
  List<String> arguments, {
  required bool runInShell,
}) => Process.run(executable, arguments, runInShell: runInShell);

void _cancelOperation(PluginDesktopLoginOperation operation) {
  try {
    operation.cancel();
  } on Object {
    // Cancellation is best effort and never exposes details.
  }
}

void _requireOutcomeBool(
  _Outcome<bool> outcome, {
  required PluginDesktopLoginFailure error,
  PluginDesktopLoginFailure? whenFalse,
}) {
  final stopped = outcome.failure;
  if (stopped != null) throw PluginDesktopLoginException(stopped);
  if (!outcome.isValue) throw PluginDesktopLoginException(error);
  if (outcome.value != true) {
    throw PluginDesktopLoginException(whenFalse ?? error);
  }
}

T _requireOutcomeValue<T>(
  _Outcome<T> outcome, {
  required PluginDesktopLoginFailure error,
}) {
  final stopped = outcome.failure;
  if (stopped != null) throw PluginDesktopLoginException(stopped);
  if (!outcome.isValue) throw PluginDesktopLoginException(error);
  final value = outcome.value;
  if (value == null) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  return value;
}

void _throwIfStopped(_StopRace stop) {
  final failure = stop.failure;
  if (failure != null) {
    throw PluginDesktopLoginException(failure);
  }
}

Future<_Outcome<T>> _race<T>(_StopRace stop, Future<T> work) {
  final done = Completer<_Outcome<T>>();
  void finish(_Outcome<T> outcome) {
    if (!done.isCompleted) done.complete(outcome);
  }

  work.then<void>(
    (value) {
      final failure = stop.failure;
      finish(
        failure != null
            ? _Outcome<T>.stopped(failure)
            : _Outcome<T>.value(value),
      );
    },
    onError: (Object _, StackTrace _) {
      final failure = stop.failure;
      finish(
        failure != null ? _Outcome<T>.stopped(failure) : _Outcome<T>.failed(),
      );
    },
  );
  stop.future.then<void>((failure) => finish(_Outcome<T>.stopped(failure)));
  final existing = stop.failure;
  if (existing != null) finish(_Outcome<T>.stopped(existing));
  return done.future;
}

class _StopRace {
  _StopRace(PluginLoginCancellation cancellation, Duration timeout) {
    _timer = Timer(timeout, () => _signal(PluginDesktopLoginFailure.timeout));
    cancellation.whenCancelled.then<void>((_) {
      _signal(PluginDesktopLoginFailure.cancelled);
    });
    if (cancellation.isCancelled) {
      _signal(PluginDesktopLoginFailure.cancelled);
    }
  }

  final Completer<PluginDesktopLoginFailure> _completer =
      Completer<PluginDesktopLoginFailure>();
  Timer? _timer;
  PluginDesktopLoginFailure? _failure;
  bool _disposed = false;

  PluginDesktopLoginFailure? get failure => _failure;

  Future<PluginDesktopLoginFailure> get future => _completer.future;

  void _signal(PluginDesktopLoginFailure failure) {
    if (_disposed || _failure != null) return;
    _failure = failure;
    if (!_completer.isCompleted) _completer.complete(failure);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}

class _Outcome<T> {
  _Outcome.value(this.value) : failure = null, isValue = true;
  _Outcome.failed() : value = null, failure = null, isValue = false;
  _Outcome.stopped(this.failure) : value = null, isValue = false;

  final T? value;
  final PluginDesktopLoginFailure? failure;
  final bool isValue;
}

class _VerifiedAuthorizationUrl {
  const _VerifiedAuthorizationUrl({
    required this.site,
    required this.clientId,
    required this.machineId,
  });

  final ModelPluginSite site;
  final String clientId;
  final String machineId;
}

class _VerifiedOperation {
  const _VerifiedOperation({
    required this.authorizationUrl,
    required this.transactionId,
    required this.machineId,
  });

  final String authorizationUrl;
  final String transactionId;
  final String machineId;
}

_VerifiedOperation _readOperation(
  PluginDesktopLoginOperation operation, {
  required ModelPluginSite site,
  required String clientId,
}) {
  final String authorizationUrl;
  final String transactionId;
  try {
    authorizationUrl = operation.authorizationUrl;
    transactionId = operation.transactionId;
  } on Object {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  if (!_transactionPattern.hasMatch(transactionId)) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  final verified = _parseAuthorizationUrl(authorizationUrl);
  if (verified == null ||
      verified.site != site ||
      verified.clientId != clientId) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  return _VerifiedOperation(
    authorizationUrl: authorizationUrl,
    transactionId: transactionId,
    machineId: verified.machineId,
  );
}

_VerifiedAuthorizationUrl? _parseAuthorizationUrl(String url) {
  if (url.contains('\\') || url.contains('#') || _controlChars.hasMatch(url)) {
    return null;
  }
  for (final site in ModelPluginSite.values) {
    final host = switch (site) {
      ModelPluginSite.qoder => 'qoder.com',
      ModelPluginSite.qoderCn => 'qoder.cn',
    };
    final prefix = 'https://$host$_authorizationPath?';
    if (!url.startsWith(prefix)) continue;
    final query = url.substring(prefix.length);
    final fields = <String, String>{};
    for (final part in query.split('&')) {
      if (part.isEmpty) return null;
      final separator = part.indexOf('=');
      if (separator <= 0 || separator >= part.length - 1) return null;
      final key = part.substring(0, separator);
      final value = part.substring(separator + 1);
      if (!_authorizationQueryKeys.contains(key) ||
          fields.containsKey(key) ||
          value.contains('=')) {
        return null;
      }
      fields[key] = value;
    }
    if (fields.length != _authorizationQueryKeys.length) return null;
    final challenge = fields['challenge'];
    final method = fields['challenge_method'];
    final urlClientId = fields['client_id'];
    final machineId = fields['machine_id'];
    final nonce = fields['nonce'];
    if (challenge == null ||
        !_challengePattern.hasMatch(challenge) ||
        method != _challengeMethod ||
        urlClientId == null ||
        !_clientIdPattern.hasMatch(urlClientId) ||
        machineId == null ||
        !_machineIdPattern.hasMatch(machineId) ||
        nonce == null ||
        !_noncePattern.hasMatch(nonce)) {
      return null;
    }
    return _VerifiedAuthorizationUrl(
      site: site,
      clientId: urlClientId,
      machineId: machineId,
    );
  }
  return null;
}

PluginLoginCredential _validatedCredential({
  required ModelPluginSite site,
  required String transactionId,
  required String machineId,
  required PluginDesktopLoginResult result,
  required int nowMillis,
}) {
  final credential = result.credential;
  if (result.site != site ||
      result.transactionId != transactionId ||
      result.machineId != machineId ||
      credential.site != site ||
      credential.machineId != machineId) {
    throw const PluginDesktopLoginException(PluginDesktopLoginFailure.mismatch);
  }
  final deviceRefresh = credential.deviceRefresh;
  final chatRefresh = credential.chatRefresh;
  if (!_validIdentifier(credential.uid) ||
      !_validToken(credential.deviceToken) ||
      !_validToken(credential.chatToken) ||
      (deviceRefresh != null && !_validToken(deviceRefresh)) ||
      (chatRefresh != null && !_validToken(chatRefresh)) ||
      (credential.deviceChat &&
          (site != ModelPluginSite.qoderCn ||
              credential.chatToken != credential.deviceToken ||
              chatRefresh != deviceRefresh)) ||
      credential.expiresAtMillis > _maxEpochMillis) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidCredential,
    );
  }
  if (credential.expiresAtMillis <= nowMillis) {
    throw const PluginDesktopLoginException(PluginDesktopLoginFailure.expired);
  }
  return PluginLoginCredential(
    site: site,
    uid: credential.uid,
    machineId: machineId,
    expiresAtMillis: credential.expiresAtMillis,
    deviceToken: credential.deviceToken,
    deviceRefresh: deviceRefresh,
    chatToken: credential.chatToken,
    chatRefresh: chatRefresh,
    deviceChat: credential.deviceChat,
  );
}

bool _validIdentifier(String value) {
  if (value.trim().isEmpty || value.length > 1024) return false;
  if (_controlChars.hasMatch(value)) return false;
  try {
    return utf8.encode(value).length <= 4096;
  } on Object {
    return false;
  }
}

bool _validToken(String value) {
  if (value.trim().isEmpty || value.length > 32 * 1024) return false;
  if (_controlChars.hasMatch(value)) return false;
  try {
    return utf8.encode(value).length <= 32 * 1024;
  } on Object {
    return false;
  }
}
