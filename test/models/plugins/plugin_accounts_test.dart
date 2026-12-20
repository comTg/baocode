import 'dart:async';
import 'dart:convert';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSecretStore implements SecretStore {
  final Map<String, String> values = <String, String>{};
  final List<String> reads = <String>[];
  final List<String> writes = <String>[];
  final List<String> deletes = <String>[];
  final List<String> events = <String>[];

  bool failRead = false;
  bool failWrite = false;
  bool failDelete = false;
  String errorDetail = 'store error';

  Completer<void>? readStarted;
  Completer<void>? readGate;
  Completer<void>? writeStarted;
  Completer<void>? writeGate;
  Completer<void>? deleteStarted;
  Completer<void>? deleteGate;

  @override
  Future<String?> read(String id) async {
    reads.add(id);
    events.add('read-start:$id');
    if (readStarted != null && !readStarted!.isCompleted) {
      readStarted!.complete();
    }
    if (readGate != null) {
      await readGate!.future;
    }
    if (failRead) {
      throw SecretStoreException(errorDetail);
    }
    events.add('read-end:$id');
    return values[id];
  }

  @override
  Future<void> write(String id, String value) async {
    writes.add(id);
    events.add('write-start:$id');
    if (writeStarted != null && !writeStarted!.isCompleted) {
      writeStarted!.complete();
    }
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (failWrite) {
      throw SecretStoreException(errorDetail);
    }
    values[id] = value;
    events.add('write-end:$id');
  }

  @override
  Future<void> delete(String id) async {
    deletes.add(id);
    events.add('delete-start:$id');
    if (deleteStarted != null && !deleteStarted!.isCompleted) {
      deleteStarted!.complete();
    }
    if (deleteGate != null) {
      await deleteGate!.future;
    }
    if (failDelete) {
      throw SecretStoreException(errorDetail);
    }
    values.remove(id);
    events.add('delete-end:$id');
  }
}

class _FakeAdapter implements PluginAccountLoginAdapter {
  final List<ModelPluginSite> sites = <ModelPluginSite>[];
  final List<PluginLoginCancellation> cancellations =
      <PluginLoginCancellation>[];
  Future<PluginLoginCredential> Function(
    ModelPluginSite site,
    PluginLoginCancellation cancellation,
  )?
  handler;

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) {
    sites.add(site);
    cancellations.add(cancellation);
    final current = handler;
    if (current == null) {
      throw StateError('missing adapter handler');
    }
    return current(site, cancellation);
  }
}

final DateTime _fixedNow = DateTime.utc(2026, 12, 20, 12);

PluginLoginCredential _credential(
  DateTime now, {
  ModelPluginSite site = ModelPluginSite.qoder,
  Duration validFor = const Duration(hours: 1),
  String uid = 'uid-1',
  String machineId = 'machine-1',
  String deviceToken = 'device-secret-token-1',
  String? deviceRefresh = 'device-refresh-1',
  String chatToken = 'chat-secret-token-1',
  String? chatRefresh = 'chat-refresh-1',
  bool deviceChat = false,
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
);

Map<String, Object?> _recordMap({
  Object? version = 1,
  Object? localId = '0123456789abcdef0123456789abcdef',
  Object? uid = 'uid-stored',
  Object? site = 'qoder',
  Object? machineId = 'machine-stored',
  Object? expiresAt = 1893456000000,
  Object? deviceToken = 'stored-device-token',
  Object? deviceRefresh = 'stored-device-refresh',
  Object? chatToken = 'stored-chat-token',
  Object? chatRefresh = 'stored-chat-refresh',
  Object? deviceChat = false,
}) => <String, Object?>{
  'version': version,
  'localId': localId,
  'uid': uid,
  'site': site,
  'machineId': machineId,
  'expiresAt': expiresAt,
  'deviceToken': deviceToken,
  'deviceRefresh': deviceRefresh,
  'chatToken': chatToken,
  'chatRefresh': chatRefresh,
  'deviceChat': deviceChat,
};

Future<void> _pump() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) {
      return;
    }
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition was not met');
}

void main() {
  group('login and persistence', () {
    test('writes the versioned record before reporting connected', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      final credential = _credential(now);
      adapter.handler = (site, cancellation) async => credential;
      store.writeStarted = Completer<void>();
      store.writeGate = Completer<void>();

      final loginFuture = manager.login(ModelPluginSite.qoder);
      await store.writeStarted!.future.timeout(const Duration(seconds: 2));
      expect(
        manager.snapshot(ModelPluginSite.qoder).status,
        PluginAccountStatus.authorizing,
      );
      expect(store.values, isEmpty);

      store.writeGate!.complete();
      final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
      expect(snapshot.status, PluginAccountStatus.connected);
      expect(snapshot.failure, isNull);
      expect(snapshot.modelsSynced, isFalse);
      expect(snapshot.expiresAtMillis, credential.expiresAtMillis);

      expect(store.writes, ['qoder']);
      final raw = store.values['qoder']!;
      expect(utf8.encode(raw).length, lessThanOrEqualTo(64 * 1024));
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded['version'], 1);
      expect(decoded['site'], 'qoder');
      expect(decoded['uid'], 'uid-1');
      expect(decoded['machineId'], 'machine-1');
      expect(decoded['expiresAt'], credential.expiresAtMillis);
      expect(decoded['deviceToken'], 'device-secret-token-1');
      expect(decoded['deviceRefresh'], 'device-refresh-1');
      expect(decoded['chatToken'], 'chat-secret-token-1');
      expect(decoded['chatRefresh'], 'chat-refresh-1');
      expect(decoded['deviceChat'], isFalse);
      expect(decoded['localId'], matches(RegExp(r'^[0-9a-f]{32}$')));

      final publicText = '${snapshot.toString()} ${credential.toString()}';
      expect(publicText, isNot(contains('secret-token')));
      expect(publicText, isNot(contains('refresh-1')));
      expect(publicText, isNot(contains('uid-1')));
      expect(publicText, isNot(contains('machine-1')));
      expect(publicText, isNot(contains(decoded['localId'] as String)));
      await manager.close();
    });

    test(
      'restores explicitly from the site key and keeps sites separate',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        store.values['qoder'] = jsonEncode(_recordMap());
        store.values['qoder-cn'] = jsonEncode(
          _recordMap(
            localId: 'fedcba9876543210fedcba9876543210',
            uid: 'uid-cn-stored',
            site: 'qoder-cn',
            machineId: 'machine-cn',
            deviceToken: 'cn-device-token',
            deviceRefresh: 'cn-refresh',
            chatToken: 'cn-device-token',
            chatRefresh: 'cn-refresh',
            deviceChat: true,
          ),
        );
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );

        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.disconnected,
        );
        final snapshot = await manager.restore(ModelPluginSite.qoder);
        expect(snapshot.status, PluginAccountStatus.connected);
        expect(snapshot.failure, isNull);
        expect(snapshot.modelsSynced, isFalse);
        expect(snapshot.expiresAtMillis, 1893456000000);
        expect(snapshot.toString(), isNot(contains('stored-device-token')));
        expect(snapshot.toString(), isNot(contains('uid-stored')));
        expect(snapshot.toString(), isNot(contains('machine-stored')));
        expect(snapshot.toString(), isNot(contains('0123456789abcdef')));
        expect(store.reads, ['qoder']);
        expect(store.writes, isEmpty);

        final all = await manager.restoreAll();
        expect(
          all[ModelPluginSite.qoder]!.status,
          PluginAccountStatus.connected,
        );
        expect(
          all[ModelPluginSite.qoderCn]!.status,
          PluginAccountStatus.connected,
        );
        expect(store.reads, ['qoder', 'qoder', 'qoder-cn']);
        await manager.close();
      },
    );

    test('rejects a second login while one is already authorizing', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      final gate = Completer<PluginLoginCredential>();
      adapter.handler = (site, cancellation) => gate.future;

      final first = manager.login(ModelPluginSite.qoder);
      await _until(() => adapter.sites.length == 1);
      final second = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(second.status, PluginAccountStatus.authorizing);
      expect(second.failure, PluginAccountFailure.alreadyAuthorizing);
      expect(adapter.sites.length, 1);
      expect(store.writes, isEmpty);

      gate.complete(_credential(now));
      final firstSnapshot = await first.timeout(const Duration(seconds: 2));
      expect(firstSnapshot.status, PluginAccountStatus.connected);
      expect(firstSnapshot.failure, isNull);
      expect(store.writes, ['qoder']);
      await manager.close();
    });
  });

  group('cancellation and timeout', () {
    test('cancel does not wait for an uncooperative adapter and drops late '
        'results', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      final pending = Completer<PluginLoginCredential>();
      adapter.handler = (site, cancellation) => pending.future;
      final loginFuture = manager.login(ModelPluginSite.qoder);
      await _until(() => adapter.sites.length == 1);

      final cancelSnapshot = await manager
          .cancel(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(cancelSnapshot.status, PluginAccountStatus.disconnected);
      expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
      expect(adapter.cancellations.single.isCancelled, isTrue);
      await adapter.cancellations.single.whenCancelled.timeout(
        const Duration(seconds: 2),
      );

      final loginSnapshot = await loginFuture.timeout(
        const Duration(seconds: 2),
      );
      expect(loginSnapshot.status, PluginAccountStatus.disconnected);
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
      expect(store.writes, isEmpty);

      pending.complete(_credential(now));
      await _pump();
      expect(store.writes, isEmpty);
      expect(store.values, isEmpty);
      expect(
        manager.snapshot(ModelPluginSite.qoder).status,
        PluginAccountStatus.disconnected,
      );
      await manager.close();
    });

    test(
      'times out, invalidates the attempt and ignores the late credential',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
          loginTimeout: const Duration(milliseconds: 40),
        );
        final pending = Completer<PluginLoginCredential>();
        adapter.handler = (site, cancellation) => pending.future;
        final loginFuture = manager.login(ModelPluginSite.qoder);
        await _until(() => adapter.sites.length == 1);

        final snapshot = await loginFuture.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.timeout);
        expect(adapter.cancellations.single.isCancelled, isTrue);
        expect(store.writes, isEmpty);

        pending.complete(_credential(now));
        await _pump();
        expect(store.writes, isEmpty);
        expect(store.values, isEmpty);

        adapter.handler = (site, cancellation) async => _credential(now);
        final retry = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(retry.status, PluginAccountStatus.connected);
        expect(store.writes, ['qoder']);
        await manager.close();
      },
    );

    test(
      'cancel during started persistence waits for the commit result',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(now);
        store.writeStarted = Completer<void>();
        store.writeGate = Completer<void>();

        final loginFuture = manager.login(ModelPluginSite.qoder);
        await store.writeStarted!.future.timeout(const Duration(seconds: 2));
        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.authorizing,
        );

        var cancelCompleted = false;
        final cancelFuture = manager.cancel(ModelPluginSite.qoder).then((
          value,
        ) {
          cancelCompleted = true;
          return value;
        });
        await _pump();
        expect(cancelCompleted, isFalse);
        expect(store.deletes, isEmpty);

        store.writeGate!.complete();
        final cancelSnapshot = await cancelFuture.timeout(
          const Duration(seconds: 2),
        );
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(cancelSnapshot.status, PluginAccountStatus.connected);
        expect(cancelSnapshot.failure, isNull);
        expect(loginSnapshot.status, PluginAccountStatus.connected);
        expect(loginSnapshot.failure, isNull);
        expect(store.values, contains('qoder'));
        expect(store.deletes, isEmpty);
        await manager.close();
      },
    );

    test('disconnect during started write reports cleanupFailed and can be retried', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(now);
      store.writeStarted = Completer<void>();
      store.writeGate = Completer<void>();
      store.failDelete = true;
      store.errorDetail = 'secret-delete-detail';

      final loginFuture = manager.login(ModelPluginSite.qoder);
      await store.writeStarted!.future.timeout(const Duration(seconds: 2));
      final disconnectFuture = manager.disconnect(ModelPluginSite.qoder);
      store.writeGate!.complete();

      final disconnected = await disconnectFuture.timeout(
        const Duration(seconds: 2),
      );
      final loginSnapshot = await loginFuture.timeout(
        const Duration(seconds: 2),
      );
      expect(disconnected.status, PluginAccountStatus.cleanupFailed);
      expect(disconnected.failure, PluginAccountFailure.deleteFailed);
      expect(disconnected.toString(), isNot(contains('secret-delete-detail')));
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
      expect(store.values, contains('qoder'));
      expect(store.deletes, ['qoder']);

      store.failDelete = false;
      final retried = await manager
          .disconnect(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(retried.status, PluginAccountStatus.disconnected);
      expect(retried.failure, isNull);
      expect(store.values, isEmpty);
      await manager.close();
    });
  });

  group('identity, re-login and expiry', () {
    test(
      're-login keeps the local account id and rejects another uid',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a1',
          chatToken: 'chat-a1',
        );
        final first = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(first.status, PluginAccountStatus.connected);
        final firstRecord =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        final firstLocalId = firstRecord['localId'] as String;
        expect(firstRecord['uid'], 'uid-a');

        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-b',
          deviceToken: 'token-b1',
          chatToken: 'chat-b1',
        );
        final mismatch = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(mismatch.status, PluginAccountStatus.connected);
        expect(mismatch.failure, PluginAccountFailure.identityMismatch);
        expect(store.writes, ['qoder']);
        final keptRecord =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        expect(keptRecord['uid'], 'uid-a');
        expect(keptRecord['deviceToken'], 'token-a1');
        expect(keptRecord['localId'], firstLocalId);

        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a2',
          chatToken: 'chat-a2',
        );
        final same = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(same.status, PluginAccountStatus.connected);
        expect(same.failure, isNull);
        expect(store.writes, ['qoder', 'qoder']);
        final updated =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        expect(updated['uid'], 'uid-a');
        expect(updated['deviceToken'], 'token-a2');
        expect(updated['chatToken'], 'chat-a2');
        expect(updated['localId'], firstLocalId);
        await manager.close();
      },
    );

    test('cancelling a re-login preserves the connected account', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(
        now,
        uid: 'uid-a',
        deviceToken: 'token-a1',
        chatToken: 'chat-a1',
      );
      await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      final before = store.values['qoder']!;

      final pending = Completer<PluginLoginCredential>();
      adapter.handler = (site, cancellation) => pending.future;
      final loginFuture = manager.login(ModelPluginSite.qoder);
      await _until(() => adapter.sites.length == 2);
      expect(
        manager.snapshot(ModelPluginSite.qoder).status,
        PluginAccountStatus.authorizing,
      );
      final cancelSnapshot = await manager
          .cancel(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      final loginSnapshot = await loginFuture.timeout(
        const Duration(seconds: 2),
      );
      expect(cancelSnapshot.status, PluginAccountStatus.connected);
      expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
      expect(loginSnapshot.status, PluginAccountStatus.connected);
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
      expect(store.values['qoder'], before);
      expect(store.writes, ['qoder']);

      pending.complete(
        _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a2',
          chatToken: 'chat-a2',
        ),
      );
      await _pump();
      expect(store.values['qoder'], before);
      expect(store.writes, ['qoder']);
      await manager.close();
    });

    test(
      'prompts re-login on expiry and allows the same identity to renew',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        var now = _fixedNow;

        final first = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          validFor: const Duration(seconds: 10),
          deviceToken: 'expired-device-token',
          chatToken: 'expired-chat-token',
        );
        final connected = await first
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(connected.status, PluginAccountStatus.connected);
        await first.close();

        now = now.add(const Duration(seconds: 11));
        final second = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        final restored = await second.restore(ModelPluginSite.qoder);
        expect(restored.status, PluginAccountStatus.needsRelogin);
        expect(restored.failure, PluginAccountFailure.sessionExpired);
        expect(restored.toString(), isNot(contains('expired-device-token')));
        expect(restored.toString(), isNot(contains('uid-a')));

        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          validFor: Duration.zero,
          deviceToken: 'zero-lifetime',
          chatToken: 'zero-lifetime',
        );
        final stillExpired = await second
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(stillExpired.status, PluginAccountStatus.needsRelogin);
        expect(stillExpired.failure, PluginAccountFailure.sessionExpired);
        expect(store.writes, ['qoder']);

        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          validFor: const Duration(hours: 1),
          deviceToken: 'renewed-device-token',
          chatToken: 'renewed-chat-token',
        );
        final renewed = await second
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(renewed.status, PluginAccountStatus.connected);
        expect(renewed.failure, isNull);
        expect(store.writes, ['qoder', 'qoder']);
        final record =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        expect(record['uid'], 'uid-a');
        expect(record['deviceToken'], 'renewed-device-token');
        expect(
          record['expiresAt'],
          now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        );
        await second.close();
      },
    );

    test(
      'accepts the deviceChat flag for both shared and separate tokens',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          site: ModelPluginSite.qoderCn,
          uid: 'uid-device',
          deviceToken: 'shared-token',
          deviceRefresh: 'shared-refresh',
          chatToken: 'shared-token',
          chatRefresh: 'shared-refresh',
          deviceChat: true,
        );
        final shared = await manager
            .login(ModelPluginSite.qoderCn)
            .timeout(const Duration(seconds: 2));
        expect(shared.status, PluginAccountStatus.connected);
        var record =
            jsonDecode(store.values['qoder-cn']!) as Map<String, dynamic>;
        expect(record['site'], 'qoder-cn');
        expect(record['deviceChat'], isTrue);
        expect(record['deviceToken'], 'shared-token');
        expect(record['deviceRefresh'], 'shared-refresh');
        expect(record['chatToken'], 'shared-token');
        expect(record['chatRefresh'], 'shared-refresh');

        adapter.handler = (site, cancellation) async => _credential(
          now,
          site: ModelPluginSite.qoderCn,
          uid: 'uid-device',
          deviceToken: 'device-only',
          chatToken: 'chat-only',
          deviceChat: false,
        );
        final separate = await manager
            .login(ModelPluginSite.qoderCn)
            .timeout(const Duration(seconds: 2));
        expect(separate.status, PluginAccountStatus.connected);
        record = jsonDecode(store.values['qoder-cn']!) as Map<String, dynamic>;
        expect(record['deviceChat'], isFalse);
        expect(record['deviceToken'], 'device-only');
        expect(record['chatToken'], 'chat-only');

        final restoredManager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        final restored = await restoredManager.restore(ModelPluginSite.qoderCn);
        expect(restored.status, PluginAccountStatus.connected);
        expect(restored.modelsSynced, isFalse);
        await manager.close();
        await restoredManager.close();
      },
    );
  });

  group('failures and redaction', () {
    test(
      'adapter errors and store errors never expose their details',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) {
          throw StateError('secret-adapter-error-token');
        };
        final authFailure = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(authFailure.status, PluginAccountStatus.disconnected);
        expect(authFailure.failure, PluginAccountFailure.authFailed);
        expect(
          authFailure.toString(),
          isNot(contains('secret-adapter-error-token')),
        );
        expect(store.writes, isEmpty);

        store.failWrite = true;
        store.errorDetail = 'secret-write-error-token';
        adapter.handler = (site, cancellation) async => _credential(now);
        final writeFailure = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(writeFailure.status, PluginAccountStatus.disconnected);
        expect(writeFailure.failure, PluginAccountFailure.writeFailed);
        expect(
          writeFailure.toString(),
          isNot(contains('secret-write-error-token')),
        );
        expect(store.values, isEmpty);

        store.failWrite = false;
        final connected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(connected.status, PluginAccountStatus.connected);

        store.failRead = true;
        store.errorDetail = 'secret-read-error-token';
        final readFailure = await manager.restore(ModelPluginSite.qoder);
        expect(readFailure.status, PluginAccountStatus.connected);
        expect(readFailure.failure, PluginAccountFailure.readFailed);
        expect(
          readFailure.toString(),
          isNot(contains('secret-read-error-token')),
        );

        store.failRead = false;
        final recovered = await manager.restore(ModelPluginSite.qoder);
        expect(recovered.status, PluginAccountStatus.connected);
        expect(recovered.failure, isNull);
        await manager.close();
      },
    );

    test('a failed write during re-login keeps the previous account', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(
        now,
        uid: 'uid-a',
        deviceToken: 'old-token',
        chatToken: 'old-chat',
      );
      await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      final before = store.values['qoder']!;

      store.failWrite = true;
      store.errorDetail = 'secret-write-detail';
      adapter.handler = (site, cancellation) async => _credential(
        now,
        uid: 'uid-a',
        deviceToken: 'new-token',
        chatToken: 'new-chat',
      );
      final failed = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(failed.status, PluginAccountStatus.connected);
      expect(failed.failure, PluginAccountFailure.writeFailed);
      expect(failed.toString(), isNot(contains('secret-write-detail')));
      expect(store.values['qoder'], before);

      store.failWrite = false;
      final retried = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(retried.status, PluginAccountStatus.connected);
      expect(retried.failure, isNull);
      final record = jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
      expect(record['deviceToken'], 'new-token');
      await manager.close();
    });

    test('rejects invalid credentials without writing', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      final invalidCredential =
          <String, (PluginLoginCredential, PluginAccountFailure)>{
            'empty uid': (
              _credential(now, uid: ''),
              PluginAccountFailure.invalidCredential,
            ),
            'blank uid': (
              _credential(now, uid: '   '),
              PluginAccountFailure.invalidCredential,
            ),
            'control uid': (
              _credential(now, uid: 'uid\n'),
              PluginAccountFailure.invalidCredential,
            ),
            'empty machine': (
              _credential(now, machineId: ''),
              PluginAccountFailure.invalidCredential,
            ),
            'blank machine': (
              _credential(now, machineId: '\t '),
              PluginAccountFailure.invalidCredential,
            ),
            'empty device token': (
              _credential(now, deviceToken: ''),
              PluginAccountFailure.invalidCredential,
            ),
            'blank device token': (
              _credential(now, deviceToken: '   '),
              PluginAccountFailure.invalidCredential,
            ),
            'empty chat token': (
              _credential(now, chatToken: ''),
              PluginAccountFailure.invalidCredential,
            ),
            'blank chat token': (
              _credential(now, chatToken: '   '),
              PluginAccountFailure.invalidCredential,
            ),
            'control chat token': (
              _credential(now, chatToken: 'token\n'),
              PluginAccountFailure.invalidCredential,
            ),
            'blank device refresh': (
              _credential(now, deviceRefresh: '   '),
              PluginAccountFailure.invalidCredential,
            ),
            'blank chat refresh': (
              _credential(now, chatRefresh: '   '),
              PluginAccountFailure.invalidCredential,
            ),
            'site mismatch': (
              _credential(now, site: ModelPluginSite.qoderCn),
              PluginAccountFailure.siteMismatch,
            ),
            'deviceChat on qoder': (
              _credential(
                now,
                deviceChat: true,
                chatToken: 'device-secret-token-1',
                chatRefresh: 'device-refresh-1',
              ),
              PluginAccountFailure.invalidCredential,
            ),
            'deviceChat different tokens': (
              _credential(
                now,
                site: ModelPluginSite.qoderCn,
                deviceChat: true,
                chatToken: 'chat-secret-token-1',
              ),
              PluginAccountFailure.invalidCredential,
            ),
            'deviceChat different refresh': (
              _credential(
                now,
                site: ModelPluginSite.qoderCn,
                deviceChat: true,
                chatToken: 'device-secret-token-1',
              ),
              PluginAccountFailure.invalidCredential,
            ),
            'expired': (
              _credential(now, validFor: const Duration(seconds: -1)),
              PluginAccountFailure.sessionExpired,
            ),
            'too large': (
              _credential(
                now,
                deviceToken: 'a' * 32768,
                chatToken: 'b' * 32768,
              ),
              PluginAccountFailure.invalidCredential,
            ),
          };
      for (final entry in invalidCredential.entries) {
        final loginSite =
            entry.value.$1.site == ModelPluginSite.qoderCn &&
                entry.value.$2 == PluginAccountFailure.invalidCredential
            ? ModelPluginSite.qoderCn
            : ModelPluginSite.qoder;
        adapter.handler = (site, cancellation) async => entry.value.$1;
        final snapshot = await manager
            .login(loginSite)
            .timeout(const Duration(seconds: 2));
        expect(
          snapshot.status,
          PluginAccountStatus.disconnected,
          reason: entry.key,
        );
        expect(snapshot.failure, entry.value.$2, reason: entry.key);
        expect(store.writes, isEmpty, reason: entry.key);
      }
      await manager.close();
    });

    test('disconnect reports cleanup failure, refuses automatic recovery and '
        'allows retry', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(now);
      await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(store.values, contains('qoder'));

      store.failDelete = true;
      store.errorDetail = 'secret-delete-error-token';
      final failed = await manager
          .disconnect(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(failed.status, PluginAccountStatus.cleanupFailed);
      expect(failed.failure, PluginAccountFailure.deleteFailed);
      expect(failed.toString(), isNot(contains('secret-delete-error-token')));
      expect(failed.toString(), isNot(contains('secret-token')));
      expect(store.values, contains('qoder'));

      final restoreAttempt = await manager.restore(ModelPluginSite.qoder);
      expect(restoreAttempt.status, PluginAccountStatus.cleanupFailed);
      expect(restoreAttempt.failure, PluginAccountFailure.deleteFailed);
      final loginAttempt = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(loginAttempt.status, PluginAccountStatus.cleanupFailed);
      expect(loginAttempt.failure, PluginAccountFailure.deleteFailed);
      expect(adapter.sites.length, 1);

      store.failDelete = false;
      final retried = await manager
          .disconnect(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(retried.status, PluginAccountStatus.disconnected);
      expect(retried.failure, isNull);
      expect(store.values, isEmpty);
      await manager.close();
    });
  });

  group('corrupt records and cross-site data', () {
    test(
      'rejects corrupted, oversized, unknown or cross-site records',
      () async {
        final cases = <String, String>{
          'not json': '{broken',
          'not object': jsonEncode(['value']),
          'extra field': jsonEncode(_recordMap()..['extra'] = true),
          'missing field': jsonEncode(_recordMap()..remove('chatToken')),
          'missing refresh field': jsonEncode(
            _recordMap()..remove('deviceRefresh'),
          ),
          'empty chat refresh': jsonEncode(_recordMap(chatRefresh: '')),
          'non-string device refresh': jsonEncode(_recordMap(deviceRefresh: 7)),
          'blank uid': jsonEncode(_recordMap(uid: '   ')),
          'blank machine': jsonEncode(_recordMap(machineId: ' \t ')),
          'wrong version': jsonEncode(_recordMap(version: 2)),
          'string version': jsonEncode(_recordMap(version: '1')),
          'cross-site record': jsonEncode(_recordMap(site: 'qoder-cn')),
          'unknown site': jsonEncode(_recordMap(site: 'unknown')),
          'bad local id': jsonEncode(_recordMap(localId: 'not-32-hex')),
          'empty uid': jsonEncode(_recordMap(uid: '')),
          'control uid': jsonEncode(_recordMap(uid: 'uid\n1')),
          'empty machine': jsonEncode(_recordMap(machineId: '')),
          'string expiresAt': jsonEncode(
            _recordMap(expiresAt: '1893456000000'),
          ),
          'fractional expiresAt': jsonEncode(_recordMap(expiresAt: 1.5)),
          'zero expiresAt': jsonEncode(_recordMap(expiresAt: 0)),
          'negative expiresAt': jsonEncode(_recordMap(expiresAt: -1)),
          'empty device token': jsonEncode(_recordMap(deviceToken: '')),
          'blank chat token': jsonEncode(_recordMap(chatToken: '   ')),
          'non-string chat token': jsonEncode(_recordMap(chatToken: 7)),
          'control token': jsonEncode(_recordMap(deviceToken: 'token\n')),
          'string deviceChat': jsonEncode(_recordMap(deviceChat: 'false')),
          'deviceChat on qoder': jsonEncode(
            _recordMap(
              deviceChat: true,
              chatToken: 'stored-device-token',
              chatRefresh: 'stored-device-refresh',
            ),
          ),
          'oversized record': '{"value":"${'x' * 70000}"}',
        };
        for (final entry in cases.entries) {
          final store = _FakeSecretStore();
          store.values['qoder'] = entry.value;
          final adapter = _FakeAdapter();
          final manager = PluginAccountManager.uncoordinated(
            secretStore: store,
            loginAdapter: adapter,
            now: () => _fixedNow,
          );
          final snapshot = await manager.restore(ModelPluginSite.qoder);
          expect(
            snapshot.status,
            PluginAccountStatus.needsRelogin,
            reason: entry.key,
          );
          expect(
            snapshot.failure,
            PluginAccountFailure.invalidStoredRecord,
            reason: entry.key,
          );
          expect(
            '$snapshot',
            isNot(contains('stored-device-token')),
            reason: entry.key,
          );
          expect('$snapshot', isNot(contains('uid-stored')), reason: entry.key);
          expect(store.writes, isEmpty, reason: entry.key);
          expect(store.deletes, isEmpty, reason: entry.key);
          await manager.close();
        }
      },
    );

    test('records an explicit no-refresh capability as null', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async =>
          _credential(now, deviceRefresh: null, chatRefresh: null);
      final connected = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(connected.status, PluginAccountStatus.connected);
      final stored = jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
      expect(stored.containsKey('deviceRefresh'), isTrue);
      expect(stored.containsKey('chatRefresh'), isTrue);
      expect(stored['deviceRefresh'], isNull);
      expect(stored['chatRefresh'], isNull);

      final restored = await PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: _FakeAdapter(),
        now: () => now,
      ).restore(ModelPluginSite.qoder);
      expect(restored.status, PluginAccountStatus.connected);
      expect(restored.failure, isNull);
      await manager.close();
    });

    test(
      'rejects a corrupt stored record before writing on unrestored login',
      () async {
        final store = _FakeSecretStore();
        store.values['qoder'] = jsonEncode(
          _recordMap(deviceChat: true, chatToken: 'different-token'),
        );
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async =>
            _credential(now, uid: 'uid-stored');
        final snapshot = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.needsRelogin);
        expect(snapshot.failure, PluginAccountFailure.invalidStoredRecord);
        expect(store.writes, isEmpty);
        expect(store.values['qoder'], isNotEmpty);
        await manager.close();
      },
    );

    test(
      'rejects domestic deviceChat records whose token groups differ',
      () async {
        final cases = <String, Map<String, Object?>>{
          'chat token differs': _recordMap(
            site: 'qoder-cn',
            deviceChat: true,
            deviceToken: 'cn-device-token',
            deviceRefresh: 'cn-refresh',
            chatToken: 'cn-chat-token',
            chatRefresh: 'cn-refresh',
          ),
          'chat refresh differs': _recordMap(
            site: 'qoder-cn',
            deviceChat: true,
            deviceToken: 'cn-device-token',
            deviceRefresh: 'cn-refresh',
            chatToken: 'cn-device-token',
            chatRefresh: 'cn-other-refresh',
          ),
        };
        for (final entry in cases.entries) {
          final store = _FakeSecretStore();
          store.values['qoder-cn'] = jsonEncode(entry.value);
          final manager = PluginAccountManager.uncoordinated(
            secretStore: store,
            loginAdapter: _FakeAdapter(),
            now: () => _fixedNow,
          );
          final snapshot = await manager.restore(ModelPluginSite.qoderCn);
          expect(snapshot.status, PluginAccountStatus.needsRelogin);
          expect(snapshot.failure, PluginAccountFailure.invalidStoredRecord);
          expect('$snapshot', isNot(contains('cn-device-token')));
          await manager.close();
        }
      },
    );

    test(
      'a corrupt record requires an explicit disconnect before login',
      () async {
        final store = _FakeSecretStore();
        store.values['qoder'] = '{"version":1}';
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        final restored = await manager.restore(ModelPluginSite.qoder);
        expect(restored.status, PluginAccountStatus.needsRelogin);
        expect(restored.failure, PluginAccountFailure.invalidStoredRecord);

        adapter.handler = (site, cancellation) async => _credential(now);
        final rejected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(rejected.status, PluginAccountStatus.needsRelogin);
        expect(rejected.failure, PluginAccountFailure.invalidStoredRecord);
        expect(adapter.sites, isEmpty);
        expect(store.writes, isEmpty);

        final cleared = await manager
            .disconnect(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(cleared.status, PluginAccountStatus.disconnected);
        expect(store.values, isEmpty);

        final connected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(connected.status, PluginAccountStatus.connected);
        expect(store.writes, ['qoder']);
        await manager.close();
      },
    );

    test(
      'read failure on an empty store is reported without details',
      () async {
        final store = _FakeSecretStore();
        store.failRead = true;
        store.errorDetail = 'secret-read-detail';
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: _FakeAdapter(),
          now: () => _fixedNow,
        );
        final snapshot = await manager.restore(ModelPluginSite.qoderCn);
        expect(snapshot.status, PluginAccountStatus.disconnected);
        expect(snapshot.failure, PluginAccountFailure.readFailed);
        expect(snapshot.toString(), isNot(contains('secret-read-detail')));
        expect(store.reads, ['qoder-cn']);
        await manager.close();
      },
    );
  });

  group('disconnect, close and site isolation', () {
    test('disconnect invalidates a pending authorization without waiting for '
        'its adapter', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      final pending = Completer<PluginLoginCredential>();
      adapter.handler = (site, cancellation) => pending.future;
      final loginFuture = manager.login(ModelPluginSite.qoder);
      await _until(() => adapter.sites.length == 1);

      final disconnected = await manager
          .disconnect(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(disconnected.failure, isNull);
      expect(adapter.cancellations.single.isCancelled, isTrue);
      expect(store.deletes, ['qoder']);
      expect(store.writes, isEmpty);

      final loginSnapshot = await loginFuture.timeout(
        const Duration(seconds: 2),
      );
      expect(loginSnapshot.status, PluginAccountStatus.disconnected);
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);

      pending.complete(_credential(now));
      await _pump();
      expect(store.writes, isEmpty);
      expect(store.values, isEmpty);
      await manager.close();
    });

    test('disconnect waits for a started save before deleting', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(now);
      store.writeStarted = Completer<void>();
      store.writeGate = Completer<void>();

      final loginFuture = manager.login(ModelPluginSite.qoder);
      await store.writeStarted!.future.timeout(const Duration(seconds: 2));
      var disconnectCompleted = false;
      final disconnectFuture = manager.disconnect(ModelPluginSite.qoder).then((
        value,
      ) {
        disconnectCompleted = true;
        return value;
      });
      await _pump();
      expect(disconnectCompleted, isFalse);
      expect(store.deletes, isEmpty);

      store.writeGate!.complete();
      final disconnected = await disconnectFuture.timeout(
        const Duration(seconds: 2),
      );
      final loginSnapshot = await loginFuture.timeout(
        const Duration(seconds: 2),
      );
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(disconnected.failure, isNull);
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
      expect(store.values, isEmpty);
      expect(
        store.events.indexOf('delete-start:qoder'),
        greaterThan(store.events.indexOf('write-end:qoder')),
      );
      await manager.close();
    });

    test('sites authorize and disconnect independently', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      final qoderGate = Completer<PluginLoginCredential>();
      adapter.handler = (site, cancellation) {
        if (site == ModelPluginSite.qoder) {
          return qoderGate.future;
        }
        return Future<PluginLoginCredential>.value(
          _credential(
            now,
            site: ModelPluginSite.qoderCn,
            uid: 'uid-cn',
            deviceToken: 'cn-device',
            chatToken: 'cn-chat',
          ),
        );
      };
      final qoderLogin = manager.login(ModelPluginSite.qoder);
      await _until(() => adapter.sites.length == 1);
      expect(
        manager.snapshot(ModelPluginSite.qoder).status,
        PluginAccountStatus.authorizing,
      );

      final cn = await manager
          .login(ModelPluginSite.qoderCn)
          .timeout(const Duration(seconds: 2));
      expect(cn.status, PluginAccountStatus.connected);
      expect(store.values.keys, ['qoder-cn']);
      expect(store.writes, ['qoder-cn']);

      final cnDisconnected = await manager
          .disconnect(ModelPluginSite.qoderCn)
          .timeout(const Duration(seconds: 2));
      expect(cnDisconnected.status, PluginAccountStatus.disconnected);
      expect(
        manager.snapshot(ModelPluginSite.qoder).status,
        PluginAccountStatus.authorizing,
      );
      expect(store.values, isEmpty);

      qoderGate.complete(_credential(now, uid: 'uid-global'));
      final qoder = await qoderLogin.timeout(const Duration(seconds: 2));
      expect(qoder.status, PluginAccountStatus.connected);
      expect(store.values.keys, ['qoder']);
      expect(store.writes, ['qoder-cn', 'qoder']);
      expect(adapter.sites, [ModelPluginSite.qoder, ModelPluginSite.qoderCn]);
      await manager.close();
    });

    test(
      'close cancels pending authorization and rejects later operations',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        final pending = Completer<PluginLoginCredential>();
        adapter.handler = (site, cancellation) => pending.future;
        final loginFuture = manager.login(ModelPluginSite.qoder);
        await _until(() => adapter.sites.length == 1);

        await manager.close().timeout(const Duration(seconds: 2));
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(loginSnapshot.status, PluginAccountStatus.disconnected);
        expect(loginSnapshot.failure, PluginAccountFailure.closed);
        expect(adapter.cancellations.single.isCancelled, isTrue);

        expect(
          (await manager.restore(ModelPluginSite.qoder)).failure,
          PluginAccountFailure.closed,
        );
        expect(
          (await manager.login(ModelPluginSite.qoder)).failure,
          PluginAccountFailure.closed,
        );
        expect(adapter.sites.length, 1);
        expect(
          (await manager.cancel(ModelPluginSite.qoder)).failure,
          PluginAccountFailure.closed,
        );
        expect(
          (await manager.disconnect(ModelPluginSite.qoder)).failure,
          PluginAccountFailure.closed,
        );
        expect(store.writes, isEmpty);
        expect(store.deletes, isEmpty);

        pending.complete(_credential(now));
        await _pump();
        expect(store.writes, isEmpty);
        expect(store.values, isEmpty);
      },
    );

    test('close waits for a started save and keeps the saved record', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(now);
      store.writeStarted = Completer<void>();
      store.writeGate = Completer<void>();

      final loginFuture = manager.login(ModelPluginSite.qoder);
      await store.writeStarted!.future.timeout(const Duration(seconds: 2));
      var closed = false;
      final closeFuture = manager.close().then((_) {
        closed = true;
      });
      await _pump();
      expect(closed, isFalse);

      store.writeGate!.complete();
      await closeFuture.timeout(const Duration(seconds: 2));
      final loginSnapshot = await loginFuture.timeout(
        const Duration(seconds: 2),
      );
      expect(loginSnapshot.status, PluginAccountStatus.connected);
      expect(loginSnapshot.failure, isNull);
      expect(store.values, contains('qoder'));
      expect(store.deletes, isEmpty);
      expect(store.writes, ['qoder']);
    });
  });

  group('review regressions', () {
    test('same-tick cancel before scheduling does not hang', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) =>
          Completer<PluginLoginCredential>().future;
      final loginFuture = manager.login(ModelPluginSite.qoder);
      final cancelFuture = manager.cancel(ModelPluginSite.qoder);
      final cancelSnapshot = await cancelFuture.timeout(
        const Duration(milliseconds: 300),
      );
      expect(cancelSnapshot.failure, PluginAccountFailure.cancelled);
      final loginSnapshot = await loginFuture.timeout(
        const Duration(milliseconds: 300),
      );
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
      expect(adapter.sites, isEmpty);
      expect(store.writes, isEmpty);
      await manager.close();
    });

    test('same-tick disconnect before scheduling does not hang', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) =>
          Completer<PluginLoginCredential>().future;
      final loginFuture = manager.login(ModelPluginSite.qoder);
      final disconnectFuture = manager.disconnect(ModelPluginSite.qoder);
      final disconnected = await disconnectFuture.timeout(
        const Duration(milliseconds: 300),
      );
      expect(disconnected.status, PluginAccountStatus.disconnected);
      final loginSnapshot = await loginFuture.timeout(
        const Duration(milliseconds: 300),
      );
      expect(loginSnapshot.failure, PluginAccountFailure.cancelled);
      expect(adapter.sites, isEmpty);
      await manager.close();
    });

    test('unrestored login cannot overwrite a stored different uid', () async {
      final store = _FakeSecretStore();
      store.values['qoder'] = jsonEncode(_recordMap(uid: 'uid-stored'));
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async =>
          _credential(now, uid: 'uid-other');
      final snapshot = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(snapshot.failure, PluginAccountFailure.identityMismatch);
      expect(store.writes, isEmpty);
      final stored = jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
      expect(stored['uid'], 'uid-stored');
      await manager.close();
    });

    test(
      'login does not overwrite the store when reading identity fails',
      () async {
        final store = _FakeSecretStore();
        store.failRead = true;
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(now);
        final snapshot = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(snapshot.failure, PluginAccountFailure.readFailed);
        expect(store.writes, isEmpty);
        expect(store.values, isEmpty);
        await manager.close();
      },
    );

    test(
      'cancel during re-login write waits for the real commit result',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a1',
          chatToken: 'chat-a1',
        );
        await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        store.writeStarted = Completer<void>();
        store.writeGate = Completer<void>();
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a2',
          chatToken: 'chat-a2',
        );
        final loginFuture = manager.login(ModelPluginSite.qoder);
        await store.writeStarted!.future.timeout(const Duration(seconds: 2));
        final cancelFuture = manager.cancel(ModelPluginSite.qoder);
        await _pump();
        expect(store.deletes, isEmpty);
        store.writeGate!.complete();
        final cancelSnapshot = await cancelFuture.timeout(
          const Duration(seconds: 2),
        );
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(cancelSnapshot.status, PluginAccountStatus.connected);
        expect(cancelSnapshot.failure, isNull);
        expect(loginSnapshot.status, PluginAccountStatus.connected);
        expect(store.deletes, isEmpty);
        final stored =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        expect(stored['deviceToken'], 'token-a2');
        await manager.close();
      },
    );

    test(
      'failed write during canceled re-login preserves the old account',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a1',
          chatToken: 'chat-a1',
        );
        await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        final before = store.values['qoder'];
        store.writeStarted = Completer<void>();
        store.writeGate = Completer<void>();
        store.failWrite = true;
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a2',
          chatToken: 'chat-a2',
        );
        final loginFuture = manager.login(ModelPluginSite.qoder);
        await store.writeStarted!.future.timeout(const Duration(seconds: 2));
        final cancelFuture = manager.cancel(ModelPluginSite.qoder);
        await _pump();
        expect(store.deletes, isEmpty);
        store.writeGate!.complete();
        final cancelSnapshot = await cancelFuture.timeout(
          const Duration(seconds: 2),
        );
        final loginSnapshot = await loginFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(cancelSnapshot.status, PluginAccountStatus.connected);
        expect(cancelSnapshot.failure, PluginAccountFailure.writeFailed);
        expect(loginSnapshot.status, PluginAccountStatus.connected);
        expect(loginSnapshot.failure, PluginAccountFailure.writeFailed);
        expect(store.values['qoder'], before);
        expect(store.deletes, isEmpty);
        await manager.close();
      },
    );

    test('disconnect during a started write deletes once', () async {
      final store = _FakeSecretStore();
      final adapter = _FakeAdapter();
      final now = _fixedNow;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: adapter,
        now: () => now,
      );
      adapter.handler = (site, cancellation) async => _credential(now);
      store.writeStarted = Completer<void>();
      store.writeGate = Completer<void>();
      final loginFuture = manager.login(ModelPluginSite.qoder);
      await store.writeStarted!.future.timeout(const Duration(seconds: 2));
      final disconnectFuture = manager.disconnect(ModelPluginSite.qoder);
      store.writeGate!.complete();
      final disconnected = await disconnectFuture.timeout(
        const Duration(seconds: 2),
      );
      await loginFuture.timeout(const Duration(seconds: 2));
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(store.values, isEmpty);
      expect(store.deletes, ['qoder']);
      await manager.close();
    });

    test(
      'disconnect blocks a same-tick login and clears without hanging',
      () async {
        final store = _FakeSecretStore();
        store.values['qoder'] = jsonEncode(_recordMap());
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        store.deleteStarted = Completer<void>();
        store.deleteGate = Completer<void>();

        final firstDisconnect = manager.disconnect(ModelPluginSite.qoder);
        final secondDisconnect = manager.disconnect(ModelPluginSite.qoder);
        expect(identical(firstDisconnect, secondDisconnect), isTrue);
        final loginFuture = manager.login(ModelPluginSite.qoder);
        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.disconnecting,
        );
        final rejected = await loginFuture.timeout(
          const Duration(milliseconds: 300),
        );
        expect(rejected.status, PluginAccountStatus.disconnecting);
        expect(rejected.failure, PluginAccountFailure.busy);
        expect(adapter.sites, isEmpty);
        expect(store.writes, isEmpty);

        await store.deleteStarted!.future.timeout(const Duration(seconds: 2));
        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.disconnecting,
        );

        store.deleteGate!.complete();
        final disconnected = await firstDisconnect.timeout(
          const Duration(seconds: 2),
        );
        expect(disconnected.status, PluginAccountStatus.disconnected);
        expect(disconnected.failure, isNull);
        expect(store.deletes, ['qoder']);
        expect(adapter.sites, isEmpty);

        adapter.handler = (site, cancellation) async => _credential(now);
        final connected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(connected.status, PluginAccountStatus.connected);
        expect(adapter.sites, [ModelPluginSite.qoder]);
        await manager.close();
      },
    );

    test(
      'close waits for a successful re-login write without deleting',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a1',
          chatToken: 'chat-a1',
        );
        await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        store.writeStarted = Completer<void>();
        store.writeGate = Completer<void>();
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a2',
          chatToken: 'chat-a2',
        );

        final reloginFuture = manager.login(ModelPluginSite.qoder);
        await store.writeStarted!.future.timeout(const Duration(seconds: 2));
        var closed = false;
        final closeFuture = manager.close().then((_) {
          closed = true;
        });
        await _pump();
        expect(closed, isFalse);

        store.writeGate!.complete();
        await closeFuture.timeout(const Duration(seconds: 2));
        final relogin = await reloginFuture.timeout(const Duration(seconds: 2));
        expect(relogin.status, PluginAccountStatus.connected);
        expect(relogin.failure, isNull);
        expect(store.deletes, isEmpty);
        final stored =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        expect(stored['deviceToken'], 'token-a2');
        expect(stored['chatToken'], 'chat-a2');
      },
    );

    test(
      'close waits for a failed re-login write and keeps the old account',
      () async {
        final store = _FakeSecretStore();
        final adapter = _FakeAdapter();
        final now = _fixedNow;
        final manager = PluginAccountManager.uncoordinated(
          secretStore: store,
          loginAdapter: adapter,
          now: () => now,
        );
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a1',
          chatToken: 'chat-a1',
        );
        await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        final before = store.values['qoder'];
        store.writeStarted = Completer<void>();
        store.writeGate = Completer<void>();
        store.failWrite = true;
        adapter.handler = (site, cancellation) async => _credential(
          now,
          uid: 'uid-a',
          deviceToken: 'token-a2',
          chatToken: 'chat-a2',
        );

        final reloginFuture = manager.login(ModelPluginSite.qoder);
        await store.writeStarted!.future.timeout(const Duration(seconds: 2));
        var closed = false;
        final closeFuture = manager.close().then((_) {
          closed = true;
        });
        await _pump();
        expect(closed, isFalse);

        store.writeGate!.complete();
        await closeFuture.timeout(const Duration(seconds: 2));
        final relogin = await reloginFuture.timeout(const Duration(seconds: 2));
        expect(relogin.status, PluginAccountStatus.connected);
        expect(relogin.failure, PluginAccountFailure.writeFailed);
        expect(store.deletes, isEmpty);
        expect(store.values['qoder'], before);
        final stored =
            jsonDecode(store.values['qoder']!) as Map<String, dynamic>;
        expect(stored['deviceToken'], 'token-a1');
      },
    );
  });
}
