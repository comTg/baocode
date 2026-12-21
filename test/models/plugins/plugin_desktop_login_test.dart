import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/platform/event_log.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _qoder = ModelPluginSite.qoder;
const _cn = ModelPluginSite.qoderCn;
const String _clientId = 'synthetic-client-qoder';
const String _cnClientId = 'synthetic-client-qoder-cn';
final String _challenge = 'A' * 43;
const String _nonce = 'nonce-0123456789abcdef';
const String _machineId = 'machine-synthetic-1';
const String _transactionId = 'txn-0123456789abcdef';
final DateTime _fixedNow = DateTime.utc(2026, 12, 20, 12);

class _RecordingSecretStore implements SecretStore {
  final Map<String, String> values = <String, String>{};
  final List<String> writes = <String>[];
  final List<String> deletes = <String>[];

  @override
  Future<String?> read(String id) async => values[id];

  @override
  Future<void> write(String id, String value) async {
    writes.add(id);
    values[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    deletes.add(id);
    values.remove(id);
  }
}

class _FakeOperation implements PluginDesktopLoginOperation {
  _FakeOperation({String? authorizationUrl, String? transactionId})
    : authorizationUrl = authorizationUrl ?? _authorizationUrl(),
      transactionId = transactionId ?? _transactionId;

  @override
  final String authorizationUrl;
  @override
  final String transactionId;

  final Completer<PluginDesktopLoginResult> _completion =
      Completer<PluginDesktopLoginResult>();
  int completionReads = 0;
  int cancelCalls = 0;
  bool cancelThrows = false;

  void complete(PluginDesktopLoginResult result) {
    if (!_completion.isCompleted) _completion.complete(result);
  }

  void fail(Object error) {
    if (!_completion.isCompleted) _completion.completeError(error);
  }

  @override
  Future<PluginDesktopLoginResult> get completion {
    completionReads++;
    return _completion.future;
  }

  @override
  void cancel() {
    cancelCalls++;
    if (cancelThrows) {
      throw StateError('secret-cancel-detail');
    }
  }
}

class _ThrowingOperation implements PluginDesktopLoginOperation {
  int cancelCalls = 0;
  int completionReads = 0;

  @override
  String get authorizationUrl => throw StateError('secret-url-detail');

  @override
  String get transactionId => _transactionId;

  @override
  Future<PluginDesktopLoginResult> get completion {
    completionReads++;
    return Completer<PluginDesktopLoginResult>().future;
  }

  @override
  void cancel() {
    cancelCalls++;
  }
}

class _CapturingAdapter implements PluginAccountLoginAdapter {
  _CapturingAdapter(this.inner);

  final PluginAccountLoginAdapter inner;
  final List<Object> errors = <Object>[];

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) async {
    try {
      return await inner.authorize(site: site, cancellation: cancellation);
    } on Object catch (error) {
      errors.add(error);
      rethrow;
    }
  }
}

class _Harness {
  _Harness({
    Map<ModelPluginSite, PluginDesktopLoginClient>? approvedClients,
    FutureOr<PluginDesktopLoginOperation> Function(ModelPluginSite)? operation,
    Future<bool> Function(ModelPluginSite)? confirmUser,
    Future<bool> Function()? storageAvailable,
    Future<bool> Function(String url)? openInBrowser,
    DateTime Function()? now,
    Duration timeout = const Duration(seconds: 5),
    Duration loginTimeout = const Duration(seconds: 5),
  }) {
    final clock = now ?? () => _fixedNow;
    final adapter = PluginDesktopLoginAdapter.forTesting(
      approvedClients:
          approvedClients ??
          const <ModelPluginSite, PluginDesktopLoginClient>{
            _qoder: PluginDesktopLoginClient(clientId: _clientId),
            _cn: PluginDesktopLoginClient(clientId: _cnClientId),
          },
      operationFactory:
          operation ??
          (site) =>
              _FakeOperation(authorizationUrl: _authorizationUrl(site: site)),
      confirmUser: confirmUser ?? (_) async => true,
      isSecureStorageAvailable: storageAvailable ?? () async => true,
      openInBrowser: openInBrowser ?? (_) async => true,
      now: clock,
      timeout: timeout,
    );
    captured = _CapturingAdapter(adapter);
    manager = PluginAccountManager.uncoordinated(
      secretStore: store,
      loginAdapter: captured,
      now: clock,
      loginTimeout: loginTimeout,
    );
  }

  final _RecordingSecretStore store = _RecordingSecretStore();
  late final _CapturingAdapter captured;
  late final PluginAccountManager manager;

  PluginDesktopLoginException? get lastError {
    final errors = captured.errors;
    if (errors.isEmpty) return null;
    final error = errors.last;
    return error is PluginDesktopLoginException ? error : null;
  }

  PluginDesktopLoginFailure? get lastFailure => lastError?.failure;

  Future<PluginAccountSnapshot> login(ModelPluginSite site) =>
      manager.login(site).timeout(const Duration(seconds: 4));

  Future<void> close() => manager.close();
}

class _PatHarness {
  _PatHarness({
    Set<ModelPluginSite>? approvedSites,
    FutureOr<PluginDesktopLoginOperation> Function(ModelPluginSite)? operation,
    Future<bool> Function(ModelPluginSite)? confirmPatUser,
    Future<bool> Function()? storageAvailable,
    Future<bool> Function(String url)? openInBrowserProbe,
    DateTime Function()? now,
    Duration timeout = const Duration(seconds: 5),
    Duration loginTimeout = const Duration(seconds: 5),
  }) {
    final clock = now ?? () => _fixedNow;
    final adapter = PluginDesktopLoginAdapter.forPatTesting(
      approvedSites: approvedSites ?? <ModelPluginSite>{_qoder, _cn},
      operationFactory:
          operation ??
          (site) => _FakeOperation(authorizationUrl: _patLink(site)),
      confirmPatUser: confirmPatUser ?? (_) async => true,
      isSecureStorageAvailable: storageAvailable ?? () async => true,
      openInBrowserProbe: openInBrowserProbe,
      now: clock,
      timeout: timeout,
    );
    captured = _CapturingAdapter(adapter);
    manager = PluginAccountManager.uncoordinated(
      secretStore: store,
      loginAdapter: captured,
      now: clock,
      loginTimeout: loginTimeout,
    );
  }

  final _RecordingSecretStore store = _RecordingSecretStore();
  late final _CapturingAdapter captured;
  late final PluginAccountManager manager;

  PluginDesktopLoginException? get lastError {
    final errors = captured.errors;
    if (errors.isEmpty) return null;
    final error = errors.last;
    return error is PluginDesktopLoginException ? error : null;
  }

  PluginDesktopLoginFailure? get lastFailure => lastError?.failure;

  Future<PluginAccountSnapshot> login(ModelPluginSite site) =>
      manager.login(site).timeout(const Duration(seconds: 4));

  Future<void> close() => manager.close();
}

PluginLoginCredential _credential(
  DateTime now, {
  ModelPluginSite site = ModelPluginSite.qoder,
  Duration validFor = const Duration(hours: 1),
  String uid = 'uid-1',
  String machineId = _machineId,
  String deviceToken = 'device-secret-token-1',
  String? deviceRefresh = 'device-refresh-1',
  String chatToken = 'chat-secret-token-1',
  String? chatRefresh = 'chat-refresh-1',
  bool deviceChat = false,
  bool patAuth = false,
}) => PluginLoginCredential(
  site: site,
  uid: uid,
  machineId: machineId,
  expiresAtMillis: now.add(validFor).millisecondsSinceEpoch,
  deviceToken: deviceToken,
  deviceRefresh: deviceRefresh,
  chatToken: chatToken,
  chatRefresh: chatRefresh,
  deviceChat: deviceChat,
  patAuth: patAuth,
);

PluginLoginCredential _patCredential(
  DateTime now, {
  ModelPluginSite site = ModelPluginSite.qoder,
  Duration validFor = const Duration(hours: 1),
  String uid = 'uid-pat-1',
  String machineId = _machineId,
  String deviceToken = '',
  String? deviceRefresh,
  String chatToken = 'synthetic-chat-token-1',
  String? chatRefresh,
  bool deviceChat = false,
  bool patAuth = true,
}) => _credential(
  now,
  site: site,
  validFor: validFor,
  uid: uid,
  machineId: machineId,
  deviceToken: deviceToken,
  deviceRefresh: deviceRefresh,
  chatToken: chatToken,
  chatRefresh: chatRefresh,
  deviceChat: deviceChat,
  patAuth: patAuth,
);

PluginDesktopLoginResult _result({
  ModelPluginSite site = ModelPluginSite.qoder,
  String transactionId = _transactionId,
  String machineId = _machineId,
  PluginLoginCredential? credential,
}) => PluginDesktopLoginResult(
  site: site,
  transactionId: transactionId,
  machineId: machineId,
  credential:
      credential ?? _credential(_fixedNow, site: site, machineId: machineId),
);

PluginDesktopLoginResult _patResult({
  ModelPluginSite site = ModelPluginSite.qoder,
  String transactionId = _transactionId,
  String machineId = _machineId,
  PluginLoginCredential? credential,
}) => _result(
  site: site,
  transactionId: transactionId,
  machineId: machineId,
  credential:
      credential ?? _patCredential(_fixedNow, site: site, machineId: machineId),
);

String _patLink(ModelPluginSite site) => switch (site) {
  ModelPluginSite.qoder => 'https://qoder.com/account/integrations',
  ModelPluginSite.qoderCn => 'https://qoder.cn/account/integrations',
};

Future<void> _pump() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition was not met');
}

String _authorizationUrl({
  ModelPluginSite site = ModelPluginSite.qoder,
  String? challenge,
  String? nonce,
  String machineId = _machineId,
  String? clientId,
}) {
  final host = site == ModelPluginSite.qoder ? 'qoder.com' : 'qoder.cn';
  final defaultClientId = site == ModelPluginSite.qoder
      ? _clientId
      : _cnClientId;
  return Uri(
    scheme: 'https',
    host: host,
    path: '/device/selectAccounts',
    queryParameters: <String, String>{
      'challenge': challenge ?? _challenge,
      'challenge_method': 'S256',
      'client_id': clientId ?? defaultClientId,
      'machine_id': machineId,
      'nonce': nonce ?? _nonce,
    },
  ).toString();
}

String _orderedAuthorizationUrl({
  ModelPluginSite site = ModelPluginSite.qoder,
  String machineId = _machineId,
}) {
  final host = site == ModelPluginSite.qoder ? 'qoder.com' : 'qoder.cn';
  final clientId = site == ModelPluginSite.qoder ? _clientId : _cnClientId;
  return 'https://$host/device/selectAccounts'
      '?nonce=$_nonce'
      '&machine_id=$machineId'
      '&client_id=$clientId'
      '&challenge_method=S256'
      '&challenge=$_challenge';
}

List<String> _malformedAuthorizationUrls() {
  final valid = _authorizationUrl();
  return <String>[
    valid.replaceFirst('https://', 'http://'),
    valid.replaceFirst('https://', 'HTTPS://'),
    valid.replaceFirst('qoder.com', 'QODER.COM'),
    valid.replaceFirst('qoder.com', 'evil.example'),
    valid.replaceFirst('qoder.com', 'qoder.com.evil.example'),
    valid.replaceFirst('qoder.com', 'user@qoder.com'),
    valid.replaceFirst('qoder.com', 'qoder.com:443'),
    valid.replaceFirst('qoder.com', 'qoder.com:8443'),
    valid.replaceFirst('/device/selectAccounts', '/device/selector'),
    valid.replaceFirst('/device/selectAccounts', '/device/./selectAccounts'),
    valid.replaceFirst('/device/selectAccounts', '/device/%73electAccounts'),
    valid.replaceFirst('/device/selectAccounts', r'\device\selectAccounts'),
    '$valid#',
    '$valid#fragment',
    '$valid&',
    '$valid&&nonce=$_nonce',
    '$valid&redirect_uri=https%3A%2F%2Fevil.example',
    '$valid&extra=1',
    valid.replaceFirst('challenge=', '%63hallenge='),
    valid.replaceFirst('challenge_method=', 'challenge%5Fmethod='),
    valid.replaceFirst('nonce=', '%6Eonce='),
    valid.replaceFirst('challenge_method=S256', 'challenge_method=plain'),
    valid.replaceFirst('nonce=$_nonce', 'nonce='),
    valid.replaceFirst('nonce=$_nonce', 'nonce=$_nonce&nonce=$_nonce'),
    valid.replaceFirst('&nonce=$_nonce', ''),
    valid.replaceFirst(_challenge, 'A' * 42),
    valid.replaceFirst('challenge=$_challenge', 'challenge=${'A' * 42}%2B'),
    valid.replaceFirst('nonce=$_nonce', 'nonce=nonce%200123456789abcdef'),
    valid.replaceFirst('nonce=$_nonce', 'nonce=nonce-0123456789abcde%0A'),
    valid.replaceFirst('machine_id=$_machineId', 'machine_id=-machine-1'),
    valid.replaceFirst('machine_id=$_machineId', 'machine_id=machine%201'),
    valid.replaceFirst('machine_id=$_machineId', 'machine_id=${'m' * 129}'),
  ];
}

class _EventLogProbe {
  _EventLogProbe()
    : _dir = Directory.systemTemp.createTempSync(
        'plugin_desktop_login_events',
      ) {
    EventLog.current = EventLog(_dir.path);
  }

  final Directory _dir;

  List<String> lines() {
    final log = EventLog.current;
    if (log == null) return const <String>[];
    log.flush();
    final file = File(log.path);
    return file.existsSync() ? file.readAsLinesSync() : const <String>[];
  }

  void dispose() {
    EventLog.current?.close();
    EventLog.current = null;
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('default policy and prechecks', () {
    test(
      'compile-time policy is empty and production adapter fails closed',
      () async {
        expect(pluginDesktopLoginApprovedClients, isEmpty);
        var confirmCalls = 0;
        var storageCalls = 0;
        final adapter = PluginDesktopLoginAdapter(
          confirmUser: (site) async {
            confirmCalls++;
            return true;
          },
          isSecureStorageAvailable: () async {
            storageCalls++;
            return true;
          },
        );
        final capture = _CapturingAdapter(adapter);
        final store = _RecordingSecretStore();
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: capture,
          now: () => _fixedNow,
        );
        for (final site in ModelPluginSite.values) {
          final snapshot = await manager
              .login(site)
              .timeout(const Duration(seconds: 2));
          expect(snapshot.status, PluginAccountStatus.disconnected);
          expect(snapshot.failure, PluginAccountFailure.authFailed);
          final error = capture.errors.last;
          expect(error, isA<PluginDesktopLoginException>());
          expect(
            (error as PluginDesktopLoginException).failure,
            PluginDesktopLoginFailure.notApproved,
          );
        }
        expect(confirmCalls, 0);
        expect(storageCalls, 0);
        expect(store.writes, isEmpty);
        await manager.close();
      },
    );

    test(
      'unapproved site refuses before prechecks, operation and browser',
      () async {
        var storageCalls = 0;
        var confirmCalls = 0;
        var factoryCalls = 0;
        final opened = <String>[];
        final h = _Harness(
          approvedClients: const <ModelPluginSite, PluginDesktopLoginClient>{
            _qoder: PluginDesktopLoginClient(clientId: _clientId),
          },
          storageAvailable: () async {
            storageCalls++;
            return true;
          },
          confirmUser: (site) async {
            confirmCalls++;
            return true;
          },
          operation: (_) {
            factoryCalls++;
            return _FakeOperation();
          },
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
        );
        final snapshot = await h.login(_cn);
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.authFailed);
        expect(h.lastFailure, PluginDesktopLoginFailure.notApproved);
        expect(storageCalls, 0);
        expect(confirmCalls, 0);
        expect(factoryCalls, 0);
        expect(opened, isEmpty);
        expect(h.store.writes, isEmpty);
        await h.close();
      },
    );

    test('storage precheck failure blocks operation and browser', () async {
      for (final mode in ['false', 'throw']) {
        var confirmCalls = 0;
        var factoryCalls = 0;
        final opened = <String>[];
        final h = _Harness(
          storageAvailable: () async {
            if (mode == 'throw') {
              throw StateError('secret-storage-detail');
            }
            return false;
          },
          confirmUser: (site) async {
            expect(site, _qoder);
            confirmCalls++;
            return true;
          },
          operation: (_) {
            factoryCalls++;
            return _FakeOperation();
          },
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
        );
        final snapshot = await h.login(_qoder);
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.authFailed);
        expect(
          h.lastFailure,
          PluginDesktopLoginFailure.storageUnavailable,
          reason: mode,
        );
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('secret-storage-detail')),
        );
        expect(confirmCalls, 1, reason: mode);
        expect(factoryCalls, 0, reason: mode);
        expect(opened, isEmpty, reason: mode);
        expect(h.store.writes, isEmpty, reason: mode);
        await h.close();
      }
    });

    test(
      'declined or failed confirmation blocks operation and browser',
      () async {
        for (final mode in ['false', 'throw']) {
          var storageCalls = 0;
          var factoryCalls = 0;
          final opened = <String>[];
          final h = _Harness(
            storageAvailable: () async {
              storageCalls++;
              return true;
            },
            confirmUser: (site) async {
              expect(site, _qoder);
              if (mode == 'throw') {
                throw StateError('secret-confirm-detail');
              }
              return false;
            },
            operation: (_) {
              factoryCalls++;
              return _FakeOperation();
            },
            openInBrowser: (url) async {
              opened.add(url);
              return true;
            },
          );
          final snapshot = await h.login(_qoder);
          expect(snapshot.status, PluginAccountStatus.disconnected);
          expect(snapshot.failure, PluginAccountFailure.authFailed);
          expect(
            h.lastFailure,
            mode == 'false'
                ? PluginDesktopLoginFailure.confirmationDeclined
                : PluginDesktopLoginFailure.confirmationFailed,
            reason: mode,
          );
          expect(
            '$snapshot ${h.lastError}',
            isNot(contains('secret-confirm-detail')),
          );
          expect(storageCalls, 0, reason: mode);
          expect(factoryCalls, 0, reason: mode);
          expect(opened, isEmpty, reason: mode);
          expect(h.store.writes, isEmpty, reason: mode);
          await h.close();
        }
      },
    );

    test(
      'parallel sites confirm their own site and a decline skips storage',
      () async {
        final confirmations = <ModelPluginSite>[];
        var storageCalls = 0;
        final opened = <String>[];
        final operations = <ModelPluginSite, _FakeOperation>{};
        final h = _Harness(
          storageAvailable: () async {
            storageCalls++;
            return true;
          },
          confirmUser: (site) async {
            confirmations.add(site);
            return site == _qoder;
          },
          operation: (site) {
            final operation = _FakeOperation(
              authorizationUrl: _authorizationUrl(site: site),
            );
            operations[site] = operation;
            return operation;
          },
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
        );
        final qoderLogin = h.manager.login(_qoder);
        final cnLogin = h.manager.login(_cn);
        await _until(
          () =>
              confirmations.length == 2 &&
              operations.containsKey(_qoder) &&
              opened.isNotEmpty,
        );
        expect(confirmations.toSet(), {_qoder, _cn});
        expect(storageCalls, 1);
        expect(operations.containsKey(_cn), isFalse);
        expect(opened, hasLength(1));
        final uri = Uri.parse(opened.single);
        expect(uri.host, 'qoder.com');
        expect(uri.queryParameters['client_id'], _clientId);
        final operation = operations[_qoder]!;
        operation.complete(_result(site: _qoder));
        final qoderSnapshot = await qoderLogin.timeout(
          const Duration(seconds: 2),
        );
        final cnSnapshot = await cnLogin.timeout(const Duration(seconds: 2));
        expect(qoderSnapshot.status, PluginAccountStatus.connected);
        expect(cnSnapshot.status, PluginAccountStatus.disconnected);
        expect(cnSnapshot.failure, PluginAccountFailure.authFailed);
        expect(h.lastFailure, PluginDesktopLoginFailure.confirmationDeclined);
        expect(h.store.writes, ['qoder']);
        await h.close();
      },
    );

    test(
      'invalid approved client configuration is refused before prechecks',
      () async {
        final badIds = <String>[
          '',
          'bad id',
          'client/evil',
          'client\n',
          'a' * 129,
        ];
        for (final badId in badIds) {
          var storageCalls = 0;
          var confirmCalls = 0;
          var factoryCalls = 0;
          final opened = <String>[];
          final h = _Harness(
            approvedClients: <ModelPluginSite, PluginDesktopLoginClient>{
              _qoder: PluginDesktopLoginClient(clientId: badId),
            },
            storageAvailable: () async {
              storageCalls++;
              return true;
            },
            confirmUser: (site) async {
              expect(site, _qoder);
              confirmCalls++;
              return true;
            },
            operation: (_) {
              factoryCalls++;
              return _FakeOperation();
            },
            openInBrowser: (url) async {
              opened.add(url);
              return true;
            },
          );
          final snapshot = await h.login(_qoder);
          expect(snapshot.status, PluginAccountStatus.disconnected);
          expect(snapshot.failure, PluginAccountFailure.authFailed);
          expect(h.lastFailure, PluginDesktopLoginFailure.invalidConfiguration);
          expect(storageCalls, 0);
          expect(confirmCalls, 0);
          expect(factoryCalls, 0);
          expect(opened, isEmpty);
          expect(h.store.writes, isEmpty);
          await h.close();
        }
      },
    );

    test(
      'cancel during confirmation stops before operation creation',
      () async {
        final confirmStarted = Completer<void>();
        final confirmGate = Completer<bool>();
        var storageCalls = 0;
        var factoryCalls = 0;
        final opened = <String>[];
        final h = _Harness(
          storageAvailable: () async {
            storageCalls++;
            return true;
          },
          confirmUser: (site) {
            expect(site, _qoder);
            confirmStarted.complete();
            return confirmGate.future;
          },
          operation: (_) {
            factoryCalls++;
            return _FakeOperation();
          },
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
        );
        final loginFuture = h.manager.login(_qoder);
        await confirmStarted.future.timeout(const Duration(seconds: 2));
        final cancelSnapshot = await h.manager
            .cancel(_qoder)
            .timeout(const Duration(seconds: 2));
        expect(cancelSnapshot.status, PluginAccountStatus.disconnected);
        expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
        await _until(() => h.captured.errors.isNotEmpty);
        expect(h.lastFailure, PluginDesktopLoginFailure.cancelled);
        confirmGate.complete(true);
        await _pump();
        expect(storageCalls, 0);
        expect(factoryCalls, 0);
        expect(opened, isEmpty);
        expect(h.store.writes, isEmpty);
        await h.close();
      },
    );
  });

  group('browser handoff and URL', () {
    test('passes the plugin authorization URL unchanged and waits only after browser opens', () async {
      final expectedSites =
          <ModelPluginSite, ({String host, String clientId, bool deviceChat})>{
            _qoder: (host: 'qoder.com', clientId: _clientId, deviceChat: false),
            _cn: (host: 'qoder.cn', clientId: _cnClientId, deviceChat: true),
          };
      for (final entry in expectedSites.entries) {
        final site = entry.key;
        final expected = entry.value;
        final events = <String>[];
        final opened = <String>[];
        final openGate = Completer<bool>();
        final authorizationUrl = _authorizationUrl(site: site);
        final operation = _FakeOperation(authorizationUrl: authorizationUrl);
        final credential = expected.deviceChat
            ? _credential(
                _fixedNow,
                site: site,
                deviceToken: 'shared-token',
                deviceRefresh: 'shared-refresh',
                chatToken: 'shared-token',
                chatRefresh: 'shared-refresh',
                deviceChat: true,
              )
            : _credential(_fixedNow, site: site);
        var factoryCalls = 0;
        final h = _Harness(
          storageAvailable: () async {
            events.add('storage');
            return true;
          },
          confirmUser: (requested) async {
            expect(requested, site);
            events.add('confirm');
            return true;
          },
          operation: (requested) {
            expect(requested, site);
            factoryCalls++;
            events.add('operation');
            return operation;
          },
          openInBrowser: (url) {
            opened.add(url);
            events.add('open');
            return openGate.future;
          },
        );
        final loginFuture = h.manager.login(site);
        await _until(() => opened.isNotEmpty);
        expect(events, ['confirm', 'storage', 'operation', 'open']);
        expect(factoryCalls, 1);
        expect(operation.completionReads, 0);

        final uri = Uri.parse(opened.single);
        expect(opened.single, authorizationUrl);
        expect(uri.toString(), authorizationUrl);
        expect(opened.single, operation.authorizationUrl);
        expect(uri.scheme, 'https');
        expect(uri.host, expected.host);
        expect(uri.authority, expected.host);
        expect(uri.userInfo, isEmpty);
        expect(uri.port, 443);
        expect(uri.path, '/device/selectAccounts');
        expect(uri.fragment, isEmpty);
        expect(uri.queryParameters, <String, String>{
          'challenge': _challenge,
          'challenge_method': 'S256',
          'client_id': expected.clientId,
          'machine_id': _machineId,
          'nonce': _nonce,
        });
        expect(uri.queryParametersAll.length, 5);
        expect(uri.queryParameters.containsKey('redirect_uri'), isFalse);

        openGate.complete(true);
        await _until(() => operation.completionReads == 1);
        operation.complete(_result(site: site, credential: credential));
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.connected);
        expect(snapshot.failure, isNull);
        expect(snapshot.expiresAtMillis, credential.expiresAtMillis);
        expect(operation.cancelCalls, 1);
        expect(h.store.writes, [site.wireName]);
        final record =
            jsonDecode(h.store.values[site.wireName]!) as Map<String, dynamic>;
        expect(record['uid'], credential.uid);
        expect(record['machineId'], _machineId);
        expect(record['deviceToken'], credential.deviceToken);
        expect(record['deviceRefresh'], credential.deviceRefresh);
        expect(record['chatToken'], credential.chatToken);
        expect(record['chatRefresh'], credential.chatRefresh);
        expect(record['deviceChat'], expected.deviceChat);
        expect(snapshot.toString(), isNot(contains('secret-token')));
        expect(snapshot.toString(), isNot(contains(_challenge)));
        await h.close();
      }
    });

    test(
      'keeps plugin query order unchanged and binds machine_id from the URL',
      () async {
        const urlMachineId = 'machine-from-plugin-url-2';
        const transactionId = 'txn-ordered-browser-1';
        final authorizationUrl = _orderedAuthorizationUrl(
          machineId: urlMachineId,
        );
        final operation = _FakeOperation(
          authorizationUrl: authorizationUrl,
          transactionId: transactionId,
        );
        final opened = <String>[];
        final h = _Harness(
          operation: (_) => operation,
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
        );
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        expect(opened, [authorizationUrl]);
        expect(
          opened.single,
          'https://qoder.com/device/selectAccounts'
          '?nonce=$_nonce'
          '&machine_id=$urlMachineId'
          '&client_id=$_clientId'
          '&challenge_method=S256'
          '&challenge=$_challenge',
        );
        operation.complete(
          _result(
            transactionId: transactionId,
            machineId: urlMachineId,
            credential: _credential(
              _fixedNow,
              uid: 'uid-ordered',
              machineId: urlMachineId,
            ),
          ),
        );
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.connected);
        expect(snapshot.failure, isNull);
        expect(operation.cancelCalls, 1);
        expect(h.store.writes, ['qoder']);
        final record =
            jsonDecode(h.store.values['qoder']!) as Map<String, dynamic>;
        expect(record['uid'], 'uid-ordered');
        expect(record['machineId'], urlMachineId);
        await h.close();
      },
    );
  });

  group('sensitive browser opener', () {
    const windowChannel = MethodChannel('baocode/window');

    test('Windows calls the existing open channel only for verified URLs and logs no failures', () async {
      final log = _EventLogProbe();
      addTearDown(log.dispose);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      final url = _authorizationUrl();
      messenger.setMockMethodCallHandler(windowChannel, (call) async {
        calls.add(call);
        return true;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(windowChannel, null),
      );
      expect(
        await openPluginDesktopLoginUrlForTesting(
          url,
          platform: TargetPlatform.windows,
        ),
        isTrue,
      );
      expect(calls, hasLength(1));
      expect(calls.single.method, 'open');
      expect(calls.single.arguments, <String, Object?>{'target': url});
      expect(log.lines(), isEmpty);

      for (final mode in ['false', 'null', 'exception', 'missing-plugin']) {
        calls.clear();
        messenger.setMockMethodCallHandler(windowChannel, null);
        if (mode != 'missing-plugin') {
          messenger.setMockMethodCallHandler(windowChannel, (call) async {
            calls.add(call);
            if (mode == 'exception') {
              throw PlatformException(
                code: 'open-failed-secret-code',
                message: 'open failed secret $url $_challenge',
              );
            }
            return mode == 'false' ? false : null;
          });
        }
        expect(
          await openPluginDesktopLoginUrlForTesting(
            url,
            platform: TargetPlatform.windows,
          ),
          isFalse,
          reason: mode,
        );
        if (mode == 'missing-plugin') {
          expect(calls, isEmpty, reason: mode);
        } else {
          expect(calls, hasLength(1), reason: mode);
        }
        final lines = log.lines().join('\n');
        expect(lines, isEmpty, reason: mode);
        expect(lines, isNot(contains(_challenge)), reason: mode);
        expect(lines, isNot(contains('secret')), reason: mode);
      }
    });

    test(
      'rejects unverified URLs and unsupported platforms without calls',
      () async {
        final log = _EventLogProbe();
        addTearDown(log.dispose);
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        var channelCalls = 0;
        messenger.setMockMethodCallHandler(windowChannel, (call) async {
          channelCalls++;
          return true;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(windowChannel, null),
        );
        var linuxCalls = 0;
        Future<ProcessResult> runner(
          String executable,
          List<String> arguments, {
          required bool runInShell,
        }) async {
          linuxCalls++;
          return ProcessResult(0, 0, '', '');
        }

        final valid = _authorizationUrl();
        final invalid = _malformedAuthorizationUrls();
        for (final candidate in invalid) {
          expect(
            await openPluginDesktopLoginUrlForTesting(
              candidate,
              platform: TargetPlatform.windows,
            ),
            isFalse,
            reason: candidate,
          );
          expect(
            await openPluginDesktopLoginUrlForTesting(
              candidate,
              platform: TargetPlatform.linux,
              runProcess: runner,
            ),
            isFalse,
            reason: candidate,
          );
        }
        for (final platform in <TargetPlatform>[
          TargetPlatform.macOS,
          TargetPlatform.android,
          TargetPlatform.iOS,
          TargetPlatform.fuchsia,
        ]) {
          expect(
            await openPluginDesktopLoginUrlForTesting(
              valid,
              platform: platform,
              runProcess: runner,
            ),
            isFalse,
            reason: platform.name,
          );
        }
        expect(channelCalls, 0);
        expect(linuxCalls, 0);
        expect(log.lines(), isEmpty);
      },
    );

    test(
      'Linux uses fixed xdg-open without a shell and logs no failures',
      () async {
        final log = _EventLogProbe();
        addTearDown(log.dispose);
        final url = _authorizationUrl(site: _cn);
        final calls =
            <({String executable, List<String> arguments, bool runInShell})>[];
        Future<ProcessResult> runner(
          String executable,
          List<String> arguments, {
          required bool runInShell,
        }) async {
          calls.add((
            executable: executable,
            arguments: arguments,
            runInShell: runInShell,
          ));
          return ProcessResult(0, 0, 'secret-stdout $url', 'secret-stderr');
        }

        expect(
          await openPluginDesktopLoginUrlForTesting(
            url,
            platform: TargetPlatform.linux,
            runProcess: runner,
          ),
          isTrue,
        );
        expect(calls.single.executable, '/usr/bin/xdg-open');
        expect(calls.single.arguments, <String>[url]);
        expect(calls.single.runInShell, isFalse);

        Future<ProcessResult> failing(
          String executable,
          List<String> arguments, {
          required bool runInShell,
        }) async {
          calls.add((
            executable: executable,
            arguments: arguments,
            runInShell: runInShell,
          ));
          return ProcessResult(0, 1, '', '');
        }

        expect(
          await openPluginDesktopLoginUrlForTesting(
            url,
            platform: TargetPlatform.linux,
            runProcess: failing,
          ),
          isFalse,
        );

        Future<ProcessResult> throwing(
          String executable,
          List<String> arguments, {
          required bool runInShell,
        }) async {
          calls.add((
            executable: executable,
            arguments: arguments,
            runInShell: runInShell,
          ));
          throw ProcessException(
            executable,
            arguments,
            'secret-runner-detail $url',
          );
        }

        expect(
          await openPluginDesktopLoginUrlForTesting(
            url,
            platform: TargetPlatform.linux,
            runProcess: throwing,
          ),
          isFalse,
        );
        expect(calls, hasLength(3));
        for (final call in calls) {
          expect(call.executable, '/usr/bin/xdg-open');
          expect(call.arguments, <String>[url]);
          expect(call.runInShell, isFalse);
        }
        expect(log.lines(), isEmpty);
      },
    );
  });

  group('invalid operations, browser failure and denial', () {
    test(
      'invalid operation URLs and fields fail before browser and callbacks',
      () async {
        final invalidUrls = _malformedAuthorizationUrls();
        final cases = <String, PluginDesktopLoginOperation Function()>{
          for (var i = 0; i < invalidUrls.length; i++)
            'malformed URL $i': () =>
                _FakeOperation(authorizationUrl: invalidUrls[i]),
          'other site URL': () =>
              _FakeOperation(authorizationUrl: _authorizationUrl(site: _cn)),
          'other site approved client': () => _FakeOperation(
            authorizationUrl: _authorizationUrl(clientId: _cnClientId),
          ),
          'unapproved client': () => _FakeOperation(
            authorizationUrl: _authorizationUrl(clientId: 'other-client'),
          ),
          'short transaction': () => _FakeOperation(transactionId: 'txn-1'),
          'transaction space': () =>
              _FakeOperation(transactionId: 'txn 0123456789abcdef'),
          'throwing getter': () => _ThrowingOperation(),
        };
        for (final entry in cases.entries) {
          final operations = <PluginDesktopLoginOperation>[];
          final opened = <String>[];
          final h = _Harness(
            operation: (_) {
              final operation = entry.value();
              operations.add(operation);
              return operation;
            },
            openInBrowser: (url) async {
              opened.add(url);
              return true;
            },
          );
          final snapshot = await h.login(_qoder);
          expect(
            snapshot.status,
            PluginAccountStatus.disconnected,
            reason: entry.key,
          );
          expect(
            snapshot.failure,
            PluginAccountFailure.authFailed,
            reason: entry.key,
          );
          expect(
            h.lastFailure,
            PluginDesktopLoginFailure.invalidOperation,
            reason: entry.key,
          );
          expect(opened, isEmpty, reason: entry.key);
          expect(h.store.writes, isEmpty, reason: entry.key);
          expect(
            '${h.lastError}',
            isNot(contains('secret-url-detail')),
            reason: entry.key,
          );
          final operation = operations.single;
          if (operation is _FakeOperation) {
            expect(operation.cancelCalls, 1, reason: entry.key);
            expect(operation.completionReads, 0, reason: entry.key);
          } else if (operation is _ThrowingOperation) {
            expect(operation.cancelCalls, 1, reason: entry.key);
            expect(operation.completionReads, 0, reason: entry.key);
          }
          await h.close();
        }
      },
    );

    test(
      'browser failure or exception cancels operation without completion',
      () async {
        for (final mode in ['false', 'throw']) {
          final operation = _FakeOperation();
          final opened = <String>[];
          final h = _Harness(
            operation: (_) => operation,
            openInBrowser: (url) {
              opened.add(url);
              if (mode == 'throw') {
                throw StateError('secret-browser-detail $url');
              }
              return Future<bool>.value(false);
            },
          );
          final snapshot = await h.login(_qoder);
          expect(snapshot.status, PluginAccountStatus.disconnected);
          expect(snapshot.failure, PluginAccountFailure.authFailed);
          expect(
            h.lastFailure,
            PluginDesktopLoginFailure.browserFailed,
            reason: mode,
          );
          expect(opened, hasLength(1));
          expect(operation.completionReads, 0, reason: mode);
          expect(operation.cancelCalls, 1, reason: mode);
          expect(h.store.writes, isEmpty, reason: mode);
          expect(
            '$snapshot ${h.lastError}',
            isNot(contains('secret-browser-detail')),
          );
          expect('${h.lastError}', isNot(contains(_challenge)));
          await h.close();
        }
      },
    );

    test(
      'operation completion error and cancel failure stay sanitized',
      () async {
        final operation = _FakeOperation()..cancelThrows = true;
        final h = _Harness(operation: (_) => operation);
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        operation.fail(StateError('secret-denial-detail-token'));
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.authFailed);
        expect(h.lastFailure, PluginDesktopLoginFailure.operationFailed);
        expect(operation.cancelCalls, 1);
        expect(h.store.writes, isEmpty);
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('secret-denial-detail-token')),
        );
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('secret-cancel-detail')),
        );
        await h.close();
      },
    );

    test('rejects mismatched result bindings', () async {
      final cases = <String, PluginDesktopLoginResult Function()>{
        'other site': () => _result(site: _cn),
        'other transaction': () =>
            _result(transactionId: 'txn-other-0123456789'),
        'other result machine': () => _result(machineId: 'machine-other-1'),
        'other credential site': () =>
            _result(credential: _credential(_fixedNow, site: _cn)),
        'other credential machine': () => _result(
          credential: _credential(_fixedNow, machineId: 'machine-other-1'),
        ),
      };
      for (final entry in cases.entries) {
        final operation = _FakeOperation();
        final h = _Harness(operation: (_) => operation);
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        operation.complete(entry.value());
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(
          snapshot.status,
          PluginAccountStatus.disconnected,
          reason: entry.key,
        );
        expect(
          snapshot.failure,
          PluginAccountFailure.authFailed,
          reason: entry.key,
        );
        expect(
          h.lastFailure,
          PluginDesktopLoginFailure.mismatch,
          reason: entry.key,
        );
        expect(operation.cancelCalls, 1, reason: entry.key);
        expect(h.store.writes, isEmpty, reason: entry.key);
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('secret-token')),
          reason: entry.key,
        );
        await h.close();
      }
    });

    test('rejects invalid or expired credentials', () async {
      final tooLargeExpiry = PluginLoginCredential(
        site: _qoder,
        uid: 'uid-1',
        machineId: _machineId,
        expiresAtMillis: 8640000000000001,
        deviceToken: 'device-secret-token-1',
        deviceRefresh: 'device-refresh-1',
        chatToken: 'chat-secret-token-1',
        chatRefresh: 'chat-refresh-1',
        deviceChat: false,
      );
      final cases =
          <
            ({
              String name,
              ModelPluginSite site,
              PluginLoginCredential credential,
              PluginDesktopLoginFailure expected,
            })
          >[
            (
              name: 'empty uid',
              site: _qoder,
              credential: _credential(_fixedNow, uid: ''),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'control uid',
              site: _qoder,
              credential: _credential(_fixedNow, uid: 'uid\n1'),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'blank device token',
              site: _qoder,
              credential: _credential(_fixedNow, deviceToken: '   '),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'blank chat token',
              site: _qoder,
              credential: _credential(_fixedNow, chatToken: ''),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'blank device refresh',
              site: _qoder,
              credential: _credential(_fixedNow, deviceRefresh: '   '),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'blank chat refresh',
              site: _qoder,
              credential: _credential(_fixedNow, chatRefresh: '   '),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'deviceChat on qoder',
              site: _qoder,
              credential: _credential(
                _fixedNow,
                deviceChat: true,
                deviceToken: 'device-secret-token-1',
                chatToken: 'device-secret-token-1',
                chatRefresh: 'device-refresh-1',
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'deviceChat cn different token',
              site: _cn,
              credential: _credential(
                _fixedNow,
                site: _cn,
                deviceChat: true,
                deviceToken: 'shared-token',
                deviceRefresh: 'shared-refresh',
                chatToken: 'other-token',
                chatRefresh: 'shared-refresh',
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'expiry too large',
              site: _qoder,
              credential: tooLargeExpiry,
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            (
              name: 'expired now',
              site: _qoder,
              credential: _credential(_fixedNow, validFor: Duration.zero),
              expected: PluginDesktopLoginFailure.expired,
            ),
            (
              name: 'expired before',
              site: _qoder,
              credential: _credential(
                _fixedNow,
                validFor: const Duration(seconds: -1),
              ),
              expected: PluginDesktopLoginFailure.expired,
            ),
          ];
      for (final entry in cases) {
        final operation = _FakeOperation(
          authorizationUrl: _authorizationUrl(site: entry.site),
        );
        final h = _Harness(operation: (_) => operation);
        final loginFuture = h.manager.login(entry.site);
        await _until(() => operation.completionReads == 1);
        operation.complete(
          _result(site: entry.site, credential: entry.credential),
        );
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(
          snapshot.status,
          PluginAccountStatus.disconnected,
          reason: entry.name,
        );
        expect(
          snapshot.failure,
          PluginAccountFailure.authFailed,
          reason: entry.name,
        );
        expect(h.lastFailure, entry.expected, reason: entry.name);
        expect(operation.cancelCalls, 1, reason: entry.name);
        expect(h.store.writes, isEmpty, reason: entry.name);
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('secret-token')),
          reason: entry.name,
        );
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('uid-1')),
          reason: entry.name,
        );
        await h.close();
      }
    });
  });

  group('cancellation and timeout', () {
    test(
      'manager cancel cancels operation, drops late result and writes nothing',
      () async {
        final operation = _FakeOperation();
        final h = _Harness(operation: (_) => operation);
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        final cancelSnapshot = await h.manager
            .cancel(_qoder)
            .timeout(const Duration(seconds: 2));
        expect(cancelSnapshot.status, PluginAccountStatus.disconnected);
        expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
        await _until(() => operation.cancelCalls == 1);
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
        await _until(() => h.captured.errors.isNotEmpty);
        expect(h.lastFailure, PluginDesktopLoginFailure.cancelled);
        operation.complete(_result());
        await _pump();
        expect(h.store.writes, isEmpty);
        expect(h.store.values, isEmpty);
        expect(
          h.manager.snapshot(_qoder).status,
          PluginAccountStatus.disconnected,
        );
        expect(
          '$loginSnapshot ${h.lastError}',
          isNot(contains('secret-token')),
        );
        await h.close();
      },
    );

    test(
      'cancel while factory pending cancels late operation without opening',
      () async {
        final factoryGate = Completer<PluginDesktopLoginOperation>();
        var factoryCalls = 0;
        final opened = <String>[];
        final h = _Harness(
          operation: (_) {
            factoryCalls++;
            return factoryGate.future;
          },
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
        );
        final loginFuture = h.manager.login(_qoder);
        await _until(() => factoryCalls == 1);
        final cancelSnapshot = await h.manager
            .cancel(_qoder)
            .timeout(const Duration(seconds: 2));
        expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
        await _until(() => h.captured.errors.isNotEmpty);
        expect(h.lastFailure, PluginDesktopLoginFailure.cancelled);
        final lateOperation = _FakeOperation();
        factoryGate.complete(lateOperation);
        await _until(() => lateOperation.cancelCalls == 1);
        await _pump();
        expect(lateOperation.completionReads, 0);
        expect(opened, isEmpty);
        expect(h.store.writes, isEmpty);
        await h.close();
      },
    );

    test(
      'adapter timeout cancels operation, drops late result, reports timeout',
      () async {
        final operation = _FakeOperation();
        final h = _Harness(
          operation: (_) => operation,
          timeout: const Duration(milliseconds: 80),
          loginTimeout: const Duration(seconds: 3),
        );
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.authFailed);
        await _until(() => h.captured.errors.isNotEmpty);
        expect(h.lastFailure, PluginDesktopLoginFailure.timeout);
        expect(operation.cancelCalls, 1);
        expect(h.store.writes, isEmpty);
        operation.complete(_result());
        await _pump();
        expect(h.store.writes, isEmpty);
        expect(h.store.values, isEmpty);
        expect('$snapshot ${h.lastError}', isNot(contains('secret-token')));
        await h.close();
      },
    );

    test(
      'adapter timeout while factory pending cancels late operation',
      () async {
        final factoryGate = Completer<PluginDesktopLoginOperation>();
        var factoryCalls = 0;
        final opened = <String>[];
        final h = _Harness(
          operation: (_) {
            factoryCalls++;
            return factoryGate.future;
          },
          openInBrowser: (url) async {
            opened.add(url);
            return true;
          },
          timeout: const Duration(milliseconds: 80),
          loginTimeout: const Duration(seconds: 3),
        );
        final loginFuture = h.manager.login(_qoder);
        await _until(() => factoryCalls == 1);
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.failure, PluginAccountFailure.authFailed);
        await _until(() => h.captured.errors.isNotEmpty);
        expect(h.lastFailure, PluginDesktopLoginFailure.timeout);
        final lateOperation = _FakeOperation();
        factoryGate.complete(lateOperation);
        await _until(() => lateOperation.cancelCalls == 1);
        await _pump();
        expect(lateOperation.completionReads, 0);
        expect(opened, isEmpty);
        expect(h.store.writes, isEmpty);
        await h.close();
      },
    );

    test(
      'manager timeout cancels adapter operation and drops late result',
      () async {
        final operation = _FakeOperation();
        final h = _Harness(
          operation: (_) => operation,
          timeout: const Duration(seconds: 3),
          loginTimeout: const Duration(milliseconds: 100),
        );
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.timeout);
        await _until(() => h.captured.errors.isNotEmpty);
        expect(h.lastFailure, PluginDesktopLoginFailure.cancelled);
        expect(operation.cancelCalls, 1);
        operation.complete(_result());
        await _pump();
        expect(h.store.writes, isEmpty);
        expect(h.store.values, isEmpty);
        await h.close();
      },
    );
  });

  group('success', () {
    test(
      'returns reviewed credential to the real manager and persists it',
      () async {
        final operation = _FakeOperation();
        final credential = _credential(
          _fixedNow,
          uid: 'uid-success',
          machineId: _machineId,
        );
        final h = _Harness(operation: (_) => operation);
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        operation.complete(_result(credential: credential));
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.connected);
        expect(snapshot.failure, isNull);
        expect(snapshot.modelsSynced, isFalse);
        expect(snapshot.expiresAtMillis, credential.expiresAtMillis);
        expect(h.captured.errors, isEmpty);
        expect(h.store.writes, ['qoder']);
        final record =
            jsonDecode(h.store.values['qoder']!) as Map<String, dynamic>;
        expect(record['uid'], 'uid-success');
        expect(record['site'], 'qoder');
        expect(record['machineId'], _machineId);
        expect(operation.cancelCalls, 1);
        expect('$snapshot', isNot(contains('secret-token')));
        await h.close();
      },
    );
  });

  group('pat hook handoff', () {
    test(
      'PAT policy is separate and production PAT adapter fails closed',
      () async {
        expect(pluginPatLoginApprovedSites, isEmpty);
        var confirmCalls = 0;
        var storageCalls = 0;
        final adapter = PluginDesktopLoginAdapter.pat(
          confirmPatUser: (site) async {
            confirmCalls++;
            return true;
          },
          isSecureStorageAvailable: () async {
            storageCalls++;
            return true;
          },
        );
        expect(adapter.method, PluginDesktopLoginMethod.pat);
        final capture = _CapturingAdapter(adapter);
        final store = _RecordingSecretStore();
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: capture,
          now: () => _fixedNow,
        );
        for (final site in ModelPluginSite.values) {
          final snapshot = await manager
              .login(site)
              .timeout(const Duration(seconds: 2));
          expect(snapshot.status, PluginAccountStatus.disconnected);
          expect(snapshot.failure, PluginAccountFailure.authFailed);
          final error = capture.errors.last;
          expect(error, isA<PluginDesktopLoginException>());
          expect(
            (error as PluginDesktopLoginException).failure,
            PluginDesktopLoginFailure.notApproved,
          );
        }
        expect(confirmCalls, 0);
        expect(storageCalls, 0);
        expect(store.writes, isEmpty);
        await manager.close();
      },
    );

    test(
      'unapproved PAT site refuses before prechecks and creates no operation',
      () async {
        var confirmCalls = 0;
        var storageCalls = 0;
        var factoryCalls = 0;
        final opened = <String>[];
        final h = _PatHarness(
          approvedSites: const <ModelPluginSite>{_qoder},
          confirmPatUser: (site) async {
            confirmCalls++;
            return true;
          },
          storageAvailable: () async {
            storageCalls++;
            return true;
          },
          operation: (site) {
            factoryCalls++;
            return _FakeOperation(authorizationUrl: _patLink(site));
          },
          openInBrowserProbe: (url) async {
            opened.add(url);
            return true;
          },
        );
        final snapshot = await h.login(_cn);
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.authFailed);
        expect(h.lastFailure, PluginDesktopLoginFailure.notApproved);
        expect(confirmCalls, 0);
        expect(storageCalls, 0);
        expect(factoryCalls, 0);
        expect(opened, isEmpty);
        expect(h.store.writes, isEmpty);
        await h.close();
      },
    );

    test('PAT dual-site callback hands credentials to the manager and persists them', () async {
      final confirmations = <ModelPluginSite>[];
      final operations = <ModelPluginSite, _FakeOperation>{};
      final opened = <String>[];
      var storageCalls = 0;
      final h = _PatHarness(
        storageAvailable: () async {
          storageCalls++;
          return true;
        },
        confirmPatUser: (site) async {
          confirmations.add(site);
          return true;
        },
        operation: (site) {
          final operation = _FakeOperation(authorizationUrl: _patLink(site));
          operations[site] = operation;
          return operation;
        },
        openInBrowserProbe: (url) async {
          opened.add(url);
          return false;
        },
      );
      final qoderLogin = h.manager.login(_qoder);
      final cnLogin = h.manager.login(_cn);
      await _until(
        () =>
            confirmations.length == 2 &&
            operations.length == 2 &&
            operations.values.every(
              (operation) => operation.completionReads == 1,
            ),
      );
      expect(confirmations.toSet(), {_qoder, _cn});
      final qoderCredential = _patCredential(
        _fixedNow,
        site: _qoder,
        uid: 'uid-pat-qoder',
        chatToken: 'synthetic-chat-qoder',
      );
      final cnCredential = _patCredential(
        _fixedNow,
        site: _cn,
        uid: 'uid-pat-cn',
        chatToken: 'synthetic-chat-cn',
        chatRefresh: 'synthetic-refresh-cn',
      );
      operations[_qoder]!.complete(
        _patResult(site: _qoder, credential: qoderCredential),
      );
      operations[_cn]!.complete(
        _patResult(site: _cn, credential: cnCredential),
      );
      final qoderSnapshot = await qoderLogin.timeout(
        const Duration(seconds: 2),
      );
      final cnSnapshot = await cnLogin.timeout(const Duration(seconds: 2));
      expect(qoderSnapshot.status, PluginAccountStatus.connected);
      expect(cnSnapshot.status, PluginAccountStatus.connected);
      expect(qoderSnapshot.expiresAtMillis, qoderCredential.expiresAtMillis);
      expect(cnSnapshot.expiresAtMillis, cnCredential.expiresAtMillis);
      expect(h.captured.errors, isEmpty);
      expect(storageCalls, 2);
      expect(opened, isEmpty);
      expect(
        h.store.writes.toSet(),
        ModelPluginSite.values.map((site) => site.wireName).toSet(),
      );
      expect(h.store.writes, hasLength(2));
      for (final entry in <ModelPluginSite, PluginLoginCredential>{
        _qoder: qoderCredential,
        _cn: cnCredential,
      }.entries) {
        final record = jsonDecode(
          h.store.values[entry.key.wireName]!,
        ) as Map<String, dynamic>;
        expect(record['version'], pluginAccountPatRecordVersion);
        expect(record['patAuth'], isTrue);
        expect(record['site'], entry.key.wireName);
        expect(record['uid'], entry.value.uid);
        expect(record['machineId'], _machineId);
        expect(record['deviceToken'], '');
        expect(record['deviceRefresh'], isNull);
        expect(record['chatToken'], entry.value.chatToken);
        expect(record['chatRefresh'], entry.value.chatRefresh);
        expect(record['deviceChat'], isFalse);
        expect(operations[entry.key]!.cancelCalls, 1);
      }
      expect(
        '$qoderSnapshot $cnSnapshot ${h.captured.errors}',
        isNot(contains('synthetic-chat')),
      );
      await h.close();
    });

    test('browser mode explicitly rejects patAuth credentials', () async {
      final operation = _FakeOperation();
      final opened = <String>[];
      final h = _Harness(
        operation: (_) => operation,
        openInBrowser: (url) async {
          opened.add(url);
          return true;
        },
      );
      final loginFuture = h.manager.login(_qoder);
      await _until(() => operation.completionReads == 1);
      operation.complete(
        _result(
          credential: _credential(
            _fixedNow,
            uid: 'uid-browser-pat',
            patAuth: true,
          ),
        ),
      );
      final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
      expect(snapshot.status, PluginAccountStatus.disconnected);
      expect(snapshot.failure, PluginAccountFailure.authFailed);
      expect(h.lastFailure, PluginDesktopLoginFailure.invalidCredential);
      expect(opened, hasLength(1));
      expect(operation.cancelCalls, 1);
      expect(h.store.writes, isEmpty);
      expect('$snapshot ${h.lastError}', isNot(contains('secret-token')));
      await h.close();
    });

    test('PAT mode rejects invalid links and transactions without browser or completion', () async {
      final cases = <String, PluginDesktopLoginOperation Function()>{
        'other site link': () =>
            _FakeOperation(authorizationUrl: _patLink(_cn)),
        'http link': () => _FakeOperation(
          authorizationUrl: 'http://qoder.com/account/integrations',
        ),
        'trailing slash link': () => _FakeOperation(
          authorizationUrl: 'https://qoder.com/account/integrations/',
        ),
        'query link': () => _FakeOperation(
          authorizationUrl: 'https://qoder.com/account/integrations?x=1',
        ),
        'fragment link': () => _FakeOperation(
          authorizationUrl: 'https://qoder.com/account/integrations#section',
        ),
        'short transaction': () => _FakeOperation(
          authorizationUrl: _patLink(_qoder),
          transactionId: 'txn-1',
        ),
        'throwing getter': () => _ThrowingOperation(),
      };
      for (final entry in cases.entries) {
        final operations = <PluginDesktopLoginOperation>[];
        final opened = <String>[];
        final h = _PatHarness(
          operation: (site) {
            expect(site, _qoder);
            final operation = entry.value();
            operations.add(operation);
            return operation;
          },
          openInBrowserProbe: (url) async {
            opened.add(url);
            return true;
          },
        );
        final snapshot = await h.login(_qoder);
        expect(
          snapshot.status,
          PluginAccountStatus.disconnected,
          reason: entry.key,
        );
        expect(
          snapshot.failure,
          PluginAccountFailure.authFailed,
          reason: entry.key,
        );
        expect(
          h.lastFailure,
          PluginDesktopLoginFailure.invalidOperation,
          reason: entry.key,
        );
        expect(opened, isEmpty, reason: entry.key);
        expect(h.store.writes, isEmpty, reason: entry.key);
        expect(
          '${h.lastError}',
          isNot(contains('secret-url-detail')),
          reason: entry.key,
        );
        final operation = operations.single;
        if (operation is _FakeOperation) {
          expect(operation.completionReads, 0, reason: entry.key);
          expect(operation.cancelCalls, 1, reason: entry.key);
        } else if (operation is _ThrowingOperation) {
          expect(operation.completionReads, 0, reason: entry.key);
          expect(operation.cancelCalls, 1, reason: entry.key);
        }
        await h.close();
      }
    });

    test('PAT mode rejects cross-mode, binding, device, raw PAT and expiry violations', () async {
      final cases =
          <
            String,
            ({
              PluginDesktopLoginResult result,
              PluginDesktopLoginFailure expected,
            })
          >{
            'browser credential in PAT mode': (
              result: _patResult(credential: _credential(_fixedNow)),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'non-empty device token': (
              result: _patResult(
                credential: _patCredential(
                  _fixedNow,
                  deviceToken: 'device-secret-token-1',
                ),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'non-null device refresh': (
              result: _patResult(
                credential: _patCredential(
                  _fixedNow,
                  deviceRefresh: 'device-refresh-1',
                ),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'device chat enabled': (
              result: _patResult(
                credential: _patCredential(_fixedNow, deviceChat: true),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'blank chat token': (
              result: _patResult(
                credential: _patCredential(_fixedNow, chatToken: '   '),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'raw PAT chat token': (
              result: _patResult(
                credential: _patCredential(
                  _fixedNow,
                  chatToken: 'pt-secret-chat-token',
                ),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'raw PAT chat refresh': (
              result: _patResult(
                credential: _patCredential(
                  _fixedNow,
                  chatRefresh: ' pt-secret-refresh ',
                ),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'invalid machine identifier': (
              result: _patResult(
                machineId: '',
                credential: _patCredential(_fixedNow, machineId: ''),
              ),
              expected: PluginDesktopLoginFailure.invalidCredential,
            ),
            'expired PAT credential': (
              result: _patResult(
                credential: _patCredential(_fixedNow, validFor: Duration.zero),
              ),
              expected: PluginDesktopLoginFailure.expired,
            ),
            'other result site': (
              result: _patResult(
                site: _cn,
                credential: _patCredential(_fixedNow, site: _cn),
              ),
              expected: PluginDesktopLoginFailure.mismatch,
            ),
            'other result transaction': (
              result: _patResult(transactionId: 'txn-other-0123456789'),
              expected: PluginDesktopLoginFailure.mismatch,
            ),
            'other credential site': (
              result: _patResult(
                credential: _patCredential(_fixedNow, site: _cn),
              ),
              expected: PluginDesktopLoginFailure.mismatch,
            ),
            'other credential machine': (
              result: _patResult(
                credential: _patCredential(
                  _fixedNow,
                  machineId: 'machine-other-1',
                ),
              ),
              expected: PluginDesktopLoginFailure.mismatch,
            ),
          };
      for (final entry in cases.entries) {
        final operation = _FakeOperation(authorizationUrl: _patLink(_qoder));
        final opened = <String>[];
        final h = _PatHarness(
          operation: (_) => operation,
          openInBrowserProbe: (url) async {
            opened.add(url);
            return true;
          },
        );
        final loginFuture = h.manager.login(_qoder);
        await _until(() => operation.completionReads == 1);
        operation.complete(entry.value.result);
        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(
          snapshot.status,
          PluginAccountStatus.disconnected,
          reason: entry.key,
        );
        expect(
          snapshot.failure,
          PluginAccountFailure.authFailed,
          reason: entry.key,
        );
        expect(h.lastFailure, entry.value.expected, reason: entry.key);
        expect(opened, isEmpty, reason: entry.key);
        expect(operation.cancelCalls, 1, reason: entry.key);
        expect(h.store.writes, isEmpty, reason: entry.key);
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('pt-secret')),
          reason: entry.key,
        );
        expect(
          '$snapshot ${h.lastError}',
          isNot(contains('device-secret')),
          reason: entry.key,
        );
        await h.close();
      }
    });

    test(
      'PAT reuses confirmation, storage, cancel and timeout gates',
      () async {
        final gateFailures = <String, PluginDesktopLoginFailure>{
          'confirm-false': PluginDesktopLoginFailure.confirmationDeclined,
          'confirm-throw': PluginDesktopLoginFailure.confirmationFailed,
          'storage-false': PluginDesktopLoginFailure.storageUnavailable,
          'storage-throw': PluginDesktopLoginFailure.storageUnavailable,
        };
        for (final entry in gateFailures.entries) {
          final mode = entry.key;
          var factoryCalls = 0;
          final opened = <String>[];
          final h = _PatHarness(
            confirmPatUser: (site) async {
              expect(site, _qoder);
              if (mode == 'confirm-throw') {
                throw StateError('secret-pat-confirm-detail');
              }
              return mode != 'confirm-false';
            },
            storageAvailable: () async {
              if (mode == 'storage-throw') {
                throw StateError('secret-pat-storage-detail');
              }
              return mode != 'storage-false';
            },
            operation: (site) {
              factoryCalls++;
              return _FakeOperation(authorizationUrl: _patLink(site));
            },
            openInBrowserProbe: (url) async {
              opened.add(url);
              return true;
            },
          );
          final snapshot = await h.login(_qoder);
          expect(
            snapshot.status,
            PluginAccountStatus.disconnected,
            reason: mode,
          );
          expect(
            snapshot.failure,
            PluginAccountFailure.authFailed,
            reason: mode,
          );
          expect(h.lastFailure, entry.value, reason: mode);
          expect(factoryCalls, 0, reason: mode);
          expect(opened, isEmpty, reason: mode);
          expect(h.store.writes, isEmpty, reason: mode);
          expect(
            '$snapshot ${h.lastError}',
            isNot(contains('secret-pat-')),
            reason: mode,
          );
          await h.close();
        }

        final cancelOperation = _FakeOperation(
          authorizationUrl: _patLink(_qoder),
        );
        final cancelOpened = <String>[];
        final cancelHarness = _PatHarness(
          operation: (_) => cancelOperation,
          openInBrowserProbe: (url) async {
            cancelOpened.add(url);
            return true;
          },
        );
        final cancelLogin = cancelHarness.manager.login(_qoder);
        await _until(() => cancelOperation.completionReads == 1);
        final cancelSnapshot = await cancelHarness.manager
            .cancel(_qoder)
            .timeout(const Duration(seconds: 2));
        expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
        final cancelledLogin = await cancelLogin.timeout(
          const Duration(seconds: 2),
        );
        expect(cancelledLogin.failure, PluginAccountFailure.cancelled);
        await _until(() => cancelOperation.cancelCalls == 1);
        await _until(() => cancelHarness.captured.errors.isNotEmpty);
        expect(cancelHarness.lastFailure, PluginDesktopLoginFailure.cancelled);
        cancelOperation.complete(_patResult());
        await _pump();
        expect(cancelOpened, isEmpty);
        expect(cancelHarness.store.writes, isEmpty);
        await cancelHarness.close();

        final timeoutOperation = _FakeOperation(
          authorizationUrl: _patLink(_qoder),
        );
        final timeoutOpened = <String>[];
        final timeoutHarness = _PatHarness(
          operation: (_) => timeoutOperation,
          openInBrowserProbe: (url) async {
            timeoutOpened.add(url);
            return true;
          },
          timeout: const Duration(milliseconds: 80),
          loginTimeout: const Duration(seconds: 3),
        );
        final timeoutLogin = timeoutHarness.manager.login(_qoder);
        await _until(() => timeoutOperation.completionReads == 1);
        final timeoutSnapshot = await timeoutLogin.timeout(
          const Duration(seconds: 2),
        );
        expect(timeoutSnapshot.status, PluginAccountStatus.disconnected);
        expect(timeoutSnapshot.failure, PluginAccountFailure.authFailed);
        await _until(() => timeoutHarness.captured.errors.isNotEmpty);
        expect(timeoutHarness.lastFailure, PluginDesktopLoginFailure.timeout);
        expect(timeoutOperation.cancelCalls, 1);
        expect(timeoutOpened, isEmpty);
        expect(timeoutHarness.store.writes, isEmpty);
        timeoutOperation.complete(_patResult());
        await _pump();
        expect(timeoutHarness.store.writes, isEmpty);
        await timeoutHarness.close();
      },
    );
  });
}
