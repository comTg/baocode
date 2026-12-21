import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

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
const _maxAuthorizationUrlLength = 2048;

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

/// Explicit login mode for one [PluginDesktopLoginAdapter] instance. The mode
/// is fixed at construction and never falls back to another mode.
enum PluginDesktopLoginMethod { browser, pat }

/// Compile-time, per-site approved desktop login clients.
///
/// Intentionally empty: no verified authorization configuration for a desktop
/// login client exists yet. Entries may only be added here after the site's
/// client authorization is reviewed; they must never come from settings,
/// project files, the plugin catalog or remote input.
const Map<ModelPluginSite, PluginDesktopLoginClient>
pluginDesktopLoginApprovedClients =
    <ModelPluginSite, PluginDesktopLoginClient>{};

/// Compile-time, per-site approved PAT integration hooks.
///
/// Intentionally empty: PAT login stays disabled unless a site's trusted hook
/// is explicitly approved here. Entries must never come from settings, project
/// files, the plugin catalog or remote input.
const Set<ModelPluginSite> pluginPatLoginApprovedSites = <ModelPluginSite>{};

const Map<ModelPluginSite, String> _patIntegrationLinks =
    <ModelPluginSite, String>{
      ModelPluginSite.qoder: 'https://qoder.com/account/integrations',
      ModelPluginSite.qoderCn: 'https://qoder.cn/account/integrations',
    };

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

/// Trusted one-time handoff that exchanges a validated PAT for reviewed
/// credentials. Callers inject the only implementation; this file contains no
/// network exchange.
typedef QoderPatExchange = Future<PluginDesktopLoginResult> Function({
  required String pat,
  required String transactionId,
  required Future<void> cancelled,
});

/// Trusted local confirmation for the Qoder PAT handoff. [cancelled] completes
/// when the operation is cancelled or times out so the prompt can close.
typedef QoderPatConfirmUser = Future<bool> Function(
  ModelPluginSite site,
  Future<void> cancelled,
);

typedef _DesktopLoginOperationFactory =
    FutureOr<PluginDesktopLoginOperation> Function(
      ModelPluginSite site,
      PluginLoginCancellation cancellation,
      bool Function() isStopped,
    );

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
    method: PluginDesktopLoginMethod.browser,
    approvedClients: pluginDesktopLoginApprovedClients,
    approvedPatSites: const <ModelPluginSite>{},
    operationFactory: null,
    confirmUser: (site, _) => confirmUser(site),
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: _openSystemBrowser,
    now: now,
    timeout: timeout,
  );

  /// Production PAT adapter. No PAT hook sites are approved and no operation
  /// factory is configured, so every request fails closed.
  factory PluginDesktopLoginAdapter.pat({
    required Future<bool> Function(ModelPluginSite site) confirmPatUser,
    required Future<bool> Function() isSecureStorageAvailable,
    DateTime Function()? now,
    Duration timeout = pluginDesktopLoginDefaultTimeout,
  }) => PluginDesktopLoginAdapter._(
    method: PluginDesktopLoginMethod.pat,
    approvedClients: const <ModelPluginSite, PluginDesktopLoginClient>{},
    approvedPatSites: pluginPatLoginApprovedSites,
    operationFactory: null,
    confirmUser: (site, _) => confirmPatUser(site),
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: null,
    now: now,
    timeout: timeout,
  );

  /// Production Qoder international PAT adapter. Fails closed unless
  /// [pluginPatLoginApprovedSites] approves [ModelPluginSite.qoder]; the
  /// domestic site is never enabled and callbacks alone cannot enable login.
  factory PluginDesktopLoginAdapter.qoderPat({
    required QoderPatConfirmUser confirmPatUser,
    required Future<bool> Function() isSecureStorageAvailable,
    required Future<String?> Function(Future<void> cancelled) prompt,
    required QoderPatExchange exchange,
    DateTime Function()? now,
    Duration timeout = pluginDesktopLoginDefaultTimeout,
  }) => PluginDesktopLoginAdapter._(
    method: PluginDesktopLoginMethod.pat,
    approvedClients: const <ModelPluginSite, PluginDesktopLoginClient>{},
    approvedPatSites:
        pluginPatLoginApprovedSites.contains(ModelPluginSite.qoder)
        ? const <ModelPluginSite>{ModelPluginSite.qoder}
        : const <ModelPluginSite>{},
    operationFactory: (site, cancellation, isStopped) => _newQoderPatOperation(
      site,
      prompt: prompt,
      exchange: exchange,
      cancellation: cancellation,
      isStopped: isStopped,
    ),
    confirmUser: confirmPatUser,
    isQoderPat: true,
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: null,
    now: now,
    timeout: timeout,
  );

  /// Testing variant of [PluginDesktopLoginAdapter.qoderPat] that simulates
  /// approval for [ModelPluginSite.qoder] only.
  @visibleForTesting
  factory PluginDesktopLoginAdapter.qoderPatForTesting({
    required QoderPatConfirmUser confirmPatUser,
    required Future<bool> Function() isSecureStorageAvailable,
    required Future<String?> Function(Future<void> cancelled) prompt,
    required QoderPatExchange exchange,
    DateTime Function()? now,
    Duration timeout = pluginDesktopLoginDefaultTimeout,
  }) => PluginDesktopLoginAdapter._(
    method: PluginDesktopLoginMethod.pat,
    approvedClients: const <ModelPluginSite, PluginDesktopLoginClient>{},
    approvedPatSites: const <ModelPluginSite>{ModelPluginSite.qoder},
    operationFactory: (site, cancellation, isStopped) => _newQoderPatOperation(
      site,
      prompt: prompt,
      exchange: exchange,
      cancellation: cancellation,
      isStopped: isStopped,
    ),
    confirmUser: confirmPatUser,
    isQoderPat: true,
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: null,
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
    method: PluginDesktopLoginMethod.browser,
    approvedClients: approvedClients,
    approvedPatSites: const <ModelPluginSite>{},
    operationFactory: (site, _, _) => operationFactory(site),
    confirmUser: (site, _) => confirmUser(site),
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: openInBrowser,
    now: now,
    timeout: timeout,
  );

  @visibleForTesting
  factory PluginDesktopLoginAdapter.forPatTesting({
    required Set<ModelPluginSite> approvedSites,
    required PluginDesktopLoginOperationFactory operationFactory,
    required Future<bool> Function(ModelPluginSite site) confirmPatUser,
    required Future<bool> Function() isSecureStorageAvailable,
    Future<bool> Function(String url)? openInBrowserProbe,
    DateTime Function()? now,
    Duration timeout = pluginDesktopLoginDefaultTimeout,
  }) => PluginDesktopLoginAdapter._(
    method: PluginDesktopLoginMethod.pat,
    approvedClients: const <ModelPluginSite, PluginDesktopLoginClient>{},
    approvedPatSites: approvedSites,
    operationFactory: (site, _, _) => operationFactory(site),
    confirmUser: (site, _) => confirmPatUser(site),
    isSecureStorageAvailable: isSecureStorageAvailable,
    openInBrowser: openInBrowserProbe,
    now: now,
    timeout: timeout,
  );

  PluginDesktopLoginAdapter._({
    required this.method,
    required Map<ModelPluginSite, PluginDesktopLoginClient> approvedClients,
    required Set<ModelPluginSite> approvedPatSites,
    required this._operationFactory,
    required this._confirmUser,
    required this._isSecureStorageAvailable,
    required this._openInBrowser,
    required DateTime Function()? now,
    required Duration timeout,
    this._isQoderPat = false,
  }) : _approvedClients = Map.unmodifiable(approvedClients),
       _approvedPatSites = Set.unmodifiable(approvedPatSites),
       _now = now ?? DateTime.now,
       _timeout = timeout {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
  }

  final PluginDesktopLoginMethod method;
  final Map<ModelPluginSite, PluginDesktopLoginClient> _approvedClients;
  final Set<ModelPluginSite> _approvedPatSites;
  final _DesktopLoginOperationFactory? _operationFactory;
  final QoderPatConfirmUser _confirmUser;
  final bool _isQoderPat;
  final Future<bool> Function() _isSecureStorageAvailable;
  final Future<bool> Function(String url)? _openInBrowser;
  final DateTime Function() _now;
  final Duration _timeout;

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) async {
    final isPat = method == PluginDesktopLoginMethod.pat;
    final isQoderPat = _isQoderPat;
    final String? browserClientId;
    if (isPat) {
      if (!_approvedPatSites.contains(site) ||
          (isQoderPat && site != ModelPluginSite.qoder)) {
        throw const PluginDesktopLoginException(
          PluginDesktopLoginFailure.notApproved,
        );
      }
      browserClientId = null;
    } else {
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
      browserClientId = client.clientId;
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
    final confirmCancelled = isQoderPat ? Completer<void>() : null;
    void signalConfirmCancelled() {
      final completer = confirmCancelled;
      if (completer != null && !completer.isCompleted) {
        completer.complete();
      }
    }

    if (isQoderPat) {
      unawaited(stop.future.then<void>((_) => signalConfirmCancelled()));
      unawaited(
        cancellation.whenCancelled.then<void>((_) => signalConfirmCancelled()),
      );
      if (stop.failure != null || cancellation.isCancelled) {
        signalConfirmCancelled();
      }
    }
    PluginDesktopLoginOperation? operation;
    try {
      final confirmed = await _race<bool>(
        stop,
        Future<bool>.sync(
          () => isQoderPat
              ? _confirmUser(site, confirmCancelled!.future)
              : _confirmUser(site, cancellation.whenCancelled),
        ),
      );
      if (isQoderPat) {
        _throwIfStoppedOrCancelled(stop, cancellation);
      }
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
        () => factory(
          site,
          cancellation,
          () => stop.failure != null || cancellation.isCancelled,
        ),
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
      if (current is _QoderPatOperation) {
        unawaited(stop.future.then<void>((_) => current.cancel()));
        if (stop.failure != null || cancellation.isCancelled) {
          current.cancel();
        }
      }
      _throwIfStopped(stop);

      final String transactionId;
      final String? expectedMachineId;
      if (isPat) {
        final verified = _readPatOperation(current, site: site);
        transactionId = verified.transactionId;
        expectedMachineId = null;
      } else {
        final verified = _readOperation(
          current,
          site: site,
          clientId: browserClientId!,
        );
        _throwIfStopped(stop);
        final opened = await _race<bool>(
          stop,
          Future<bool>.sync(() => _openInBrowser!(verified.authorizationUrl)),
        );
        _requireOutcomeBool(
          opened,
          error: PluginDesktopLoginFailure.browserFailed,
        );
        transactionId = verified.transactionId;
        expectedMachineId = verified.machineId;
      }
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
        transactionId: transactionId,
        machineId: isPat ? result.machineId : expectedMachineId!,
        result: result,
        nowMillis: _now().millisecondsSinceEpoch,
        method: method,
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

final Random _qoderPatRandom = Random.secure();

PluginDesktopLoginOperation _newQoderPatOperation(
  ModelPluginSite site, {
  required Future<String?> Function(Future<void> cancelled) prompt,
  required QoderPatExchange exchange,
  required PluginLoginCancellation cancellation,
  required bool Function() isStopped,
}) {
  if (site != ModelPluginSite.qoder) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.notApproved,
    );
  }
  final bytes = List<int>.generate(16, (_) => _qoderPatRandom.nextInt(256));
  final transactionId = bytes
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  return _QoderPatOperation._(
    transactionId: transactionId,
    prompt: prompt,
    exchange: exchange,
    cancellation: cancellation,
    isStopped: isStopped,
  );
}

class _QoderPatOperation implements PluginDesktopLoginOperation {
  _QoderPatOperation._({
    required this.transactionId,
    required this._prompt,
    required this._exchange,
    required this._cancellation,
    required this._isStopped,
  }) {
    unawaited(_cancellation.whenCancelled.then<void>((_) => cancel()));
    if (_stopped) cancel();
  }

  @override
  final String transactionId;

  @override
  String get authorizationUrl => _patIntegrationLinks[ModelPluginSite.qoder]!;

  final Future<String?> Function(Future<void> cancelled) _prompt;
  final QoderPatExchange _exchange;
  final PluginLoginCancellation _cancellation;
  final bool Function() _isStopped;
  final Completer<void> _cancelled = Completer<void>();

  @override
  late final Future<PluginDesktopLoginResult> completion = _run();

  Future<void> get cancelled => _cancelled.future;

  bool get _stopped => _cancellation.isCancelled || _isStopped();

  void _throwIfStopped() {
    if (_stopped) throw const _QoderPatCancelled();
  }

  Future<PluginDesktopLoginResult> _run() async {
    _throwIfStopped();
    final String? rawPat;
    try {
      rawPat = await _prompt(cancelled);
    } on Object {
      _throwIfStopped();
      throw const _QoderPatFailure(PluginDesktopLoginFailure.operationFailed);
    }
    _throwIfStopped();
    if (rawPat == null) {
      cancel();
      throw const _QoderPatCancelled();
    }
    if (!_validPatInput(rawPat)) {
      throw const _QoderPatFailure(PluginDesktopLoginFailure.invalidCredential);
    }
    _throwIfStopped();
    final PluginDesktopLoginResult result;
    try {
      result = await _exchange(
        pat: rawPat,
        transactionId: transactionId,
        cancelled: cancelled,
      );
    } on Object {
      _throwIfStopped();
      throw const _QoderPatFailure(PluginDesktopLoginFailure.operationFailed);
    }
    _throwIfStopped();
    if (_credentialContainsPat(result.credential, rawPat)) {
      throw const _QoderPatFailure(PluginDesktopLoginFailure.invalidCredential);
    }
    return result;
  }

  @override
  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }
}

class _QoderPatFailure extends PluginDesktopLoginException {
  const _QoderPatFailure(super.failure);
}

class _QoderPatCancelled extends _QoderPatFailure
    implements PluginAccountLoginCancelled {
  const _QoderPatCancelled() : super(PluginDesktopLoginFailure.cancelled);
}

void _throwIfStoppedOrCancelled(
  _StopRace stop,
  PluginLoginCancellation cancellation,
) {
  final failure = stop.failure;
  if (failure != null) {
    throw PluginDesktopLoginException(failure);
  }
  if (cancellation.isCancelled) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.cancelled,
    );
  }
}

const _maxPatLength = 4096;

bool _validPatInput(String value) {
  if (value.length > _maxPatLength || !value.startsWith('pt-')) {
    return false;
  }
  if (value.length == 3) {
    return false;
  }
  for (final unit in value.codeUnits) {
    if (unit < 0x21 || unit > 0x7e) {
      return false;
    }
  }
  return true;
}

bool _credentialContainsPat(PluginLoginCredential credential, String rawPat) {
  for (final value in <String?>[
    credential.uid,
    credential.machineId,
    credential.deviceToken,
    credential.deviceRefresh,
    credential.chatToken,
    credential.chatRefresh,
  ]) {
    if (value != null && value.contains(rawPat)) return true;
  }
  return false;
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
  if (!outcome.isValue) {
    final internalError = outcome.error;
    if (internalError != null) throw internalError;
    throw PluginDesktopLoginException(error);
  }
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
    onError: (Object error, StackTrace _) {
      final failure = stop.failure;
      if (failure != null) {
        finish(_Outcome<T>.stopped(failure));
      } else if (error is _QoderPatFailure) {
        finish(_Outcome<T>.failed(error));
      } else {
        finish(_Outcome<T>.failed());
      }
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
  _Outcome.value(this.value) : failure = null, error = null, isValue = true;
  _Outcome.failed([this.error]) : value = null, failure = null, isValue = false;
  _Outcome.stopped(this.failure) : value = null, error = null, isValue = false;

  final T? value;
  final PluginDesktopLoginFailure? failure;
  final PluginDesktopLoginException? error;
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

({String authorizationUrl, String transactionId}) _readOperationFields(
  PluginDesktopLoginOperation operation,
) {
  try {
    return (
      authorizationUrl: operation.authorizationUrl,
      transactionId: operation.transactionId,
    );
  } on Object {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
}

_VerifiedOperation _readOperation(
  PluginDesktopLoginOperation operation, {
  required ModelPluginSite site,
  required String clientId,
}) {
  final fields = _readOperationFields(operation);
  if (!_transactionPattern.hasMatch(fields.transactionId)) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  final verified = _parseAuthorizationUrl(fields.authorizationUrl);
  if (verified == null ||
      verified.site != site ||
      verified.clientId != clientId) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  return _VerifiedOperation(
    authorizationUrl: fields.authorizationUrl,
    transactionId: fields.transactionId,
    machineId: verified.machineId,
  );
}

({String authorizationUrl, String transactionId}) _readPatOperation(
  PluginDesktopLoginOperation operation, {
  required ModelPluginSite site,
}) {
  final fields = _readOperationFields(operation);
  if (!_transactionPattern.hasMatch(fields.transactionId) ||
      fields.authorizationUrl != _patIntegrationLinks[site]) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidOperation,
    );
  }
  return fields;
}

_VerifiedAuthorizationUrl? _parseAuthorizationUrl(String url) {
  if (url.isEmpty ||
      url.length > _maxAuthorizationUrlLength ||
      url.contains('\\') ||
      url.contains('#') ||
      _controlChars.hasMatch(url)) {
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
  required PluginDesktopLoginMethod method,
}) {
  final credential = result.credential;
  if (result.site != site ||
      result.transactionId != transactionId ||
      result.machineId != machineId ||
      credential.site != site ||
      credential.machineId != machineId) {
    throw const PluginDesktopLoginException(PluginDesktopLoginFailure.mismatch);
  }
  if (credential.patAuth != (method == PluginDesktopLoginMethod.pat)) {
    throw const PluginDesktopLoginException(
      PluginDesktopLoginFailure.invalidCredential,
    );
  }
  final failure = validatePluginLoginCredential(site, credential, nowMillis);
  if (failure != null) {
    throw PluginDesktopLoginException(
      failure == PluginAccountFailure.sessionExpired
          ? PluginDesktopLoginFailure.expired
          : PluginDesktopLoginFailure.invalidCredential,
    );
  }
  return credential;
}
