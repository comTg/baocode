import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final DateTime _fixedNow = DateTime.utc(2026, 12, 20, 12);
const int _farFutureMillis = 1893456000000;
const int _maxEpochMillis = 8640000000000000;

const Set<String> _v1Keys = <String>{
  'version',
  'localId',
  'uid',
  'site',
  'machineId',
  'expiresAt',
  'deviceToken',
  'deviceRefresh',
  'chatToken',
  'chatRefresh',
  'deviceChat',
};

const Set<String> _v2Keys = <String>{..._v1Keys, 'patAuth'};

class _KeyValueStore extends MemorySecretStore {
  _KeyValueStore();

  final List<String> reads = <String>[];
  final List<String> writes = <String>[];
  final List<String> deletes = <String>[];

  @override
  Future<String?> read(String id) {
    reads.add(id);
    return super.read(id);
  }

  @override
  Future<void> write(String id, String value) {
    writes.add(id);
    return super.write(id, value);
  }

  @override
  Future<void> delete(String id) {
    deletes.add(id);
    return super.delete(id);
  }
}

class _FakeLoginAdapter implements PluginAccountLoginAdapter {
  _FakeLoginAdapter(this.handler);

  Future<PluginLoginCredential> Function(
    ModelPluginSite site,
    PluginLoginCancellation cancellation,
  )
  handler;
  final List<ModelPluginSite> sites = <ModelPluginSite>[];
  final List<PluginLoginCancellation> cancellations =
      <PluginLoginCancellation>[];

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) {
    sites.add(site);
    cancellations.add(cancellation);
    return handler(site, cancellation);
  }
}

class _FakeRefreshAdapter implements PluginAccountRefreshAdapter {
  _FakeRefreshAdapter(this.handler);

  Future<PluginLoginCredential> Function(PluginAccountRefreshRequest request)
  handler;
  final List<PluginAccountRefreshRequest> requests =
      <PluginAccountRefreshRequest>[];

  @override
  Future<PluginLoginCredential> refresh(PluginAccountRefreshRequest request) {
    requests.add(request);
    return handler(request);
  }
}

PluginLoginCredential _patCredential({
  ModelPluginSite site = ModelPluginSite.qoder,
  Duration validFor = const Duration(hours: 1),
  int? expiresAtMillis,
  String uid = 'pat-uid',
  String machineId = 'pat-machine',
  String deviceToken = '',
  String? deviceRefresh,
  String chatToken = 'pat-chat-token-1',
  String? chatRefresh = 'pat-chat-refresh-1',
  bool deviceChat = false,
}) => PluginLoginCredential(
  site: site,
  uid: uid,
  machineId: machineId,
  expiresAtMillis:
      expiresAtMillis ?? _fixedNow.add(validFor).millisecondsSinceEpoch,
  deviceToken: deviceToken,
  deviceRefresh: deviceRefresh,
  chatToken: chatToken,
  chatRefresh: chatRefresh,
  deviceChat: deviceChat,
  patAuth: true,
);

PluginLoginCredential _browserCredential({
  ModelPluginSite site = ModelPluginSite.qoder,
  Duration validFor = const Duration(hours: 1),
  int? expiresAtMillis,
  String uid = 'browser-uid',
  String machineId = 'browser-machine',
  String deviceToken = 'browser-device-token',
  String? deviceRefresh = 'browser-device-refresh',
  String chatToken = 'browser-chat-token',
  String? chatRefresh = 'browser-chat-refresh',
  bool deviceChat = false,
}) => PluginLoginCredential(
  site: site,
  uid: uid,
  machineId: machineId,
  expiresAtMillis:
      expiresAtMillis ?? _fixedNow.add(validFor).millisecondsSinceEpoch,
  deviceToken: deviceToken,
  deviceRefresh: deviceRefresh,
  chatToken: chatToken,
  chatRefresh: chatRefresh,
  deviceChat: deviceChat,
);

Map<String, Object?> _browserRecordMap({
  Object? version = 1,
  Object? localId = '0123456789abcdef0123456789abcdef',
  Object? uid = 'uid-stored',
  Object? site = 'qoder',
  Object? machineId = 'machine-stored',
  Object? expiresAt = _farFutureMillis,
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

Map<String, Object?> _patRecordMap({
  Object? version = 2,
  Object? localId = '0123456789abcdef0123456789abcdef',
  Object? uid = 'pat-uid',
  Object? site = 'qoder',
  Object? machineId = 'pat-machine',
  Object? expiresAt = _farFutureMillis,
  Object? deviceToken = '',
  Object? deviceRefresh,
  Object? chatToken = 'stored-chat-token',
  Object? chatRefresh = 'stored-chat-refresh',
  Object? deviceChat = false,
  Object? patAuth = true,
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
  'patAuth': patAuth,
};

void _expectPatRecord(
  Map<String, dynamic> record, {
  required String uid,
  required String site,
  required String chatToken,
  String? chatRefresh,
}) {
  expect(record.keys.toSet(), _v2Keys);
  expect(record['version'], 2);
  expect(record['version'], pluginAccountPatRecordVersion);
  expect(record['patAuth'], isTrue);
  expect(record['site'], site);
  expect(record['uid'], uid);
  expect(record['deviceToken'], '');
  expect(record['deviceRefresh'], isNull);
  expect(record['deviceChat'], isFalse);
  expect(record['chatToken'], chatToken);
  expect(record['chatRefresh'], chatRefresh);
  expect(record['localId'], matches(RegExp(r'^[0-9a-f]{32}$')));
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('plugin-pat-record-');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Directory createRoot(String name) =>
      Directory(p.join(tempDir.path, name))..createSync();

  PluginAccountManager uncoordinated({
    required SecretStore store,
    required PluginAccountLoginAdapter login,
    PluginAccountRefreshAdapter? refresh,
    DateTime Function()? now,
  }) => PluginAccountManager.uncoordinated(
    secretStore: store,
    loginAdapter: login,
    refreshAdapter: refresh,
    now: now ?? () => _fixedNow,
  );

  PluginAccountManager coordinated({
    required SecretStore store,
    required PluginAccountLoginAdapter login,
    PluginAccountRefreshAdapter? refresh,
    required String root,
    Duration refreshTimeout = pluginAccountDefaultRefreshTimeout,
  }) => PluginAccountManager(
    secretStore: store,
    loginAdapter: login,
    refreshAdapter: refresh,
    coordination: PluginAccountCoordination(rootDirectory: root),
    now: () => _fixedNow,
    refreshTimeout: refreshTimeout,
  );

  group('pat login, persistence and restart', () {
    test('stores v2 records for both sites, restores after restart and disconnects independently', () async {
      final store = _KeyValueStore();
      final login = _FakeLoginAdapter(
        (site, _) async => site == ModelPluginSite.qoder
            ? _patCredential(
                site: site,
                uid: 'pat-uid-qoder',
                chatToken: 'pat-chat-qoder',
                chatRefresh: 'pat-refresh-qoder',
              )
            : _patCredential(
                site: site,
                uid: 'pat-uid-cn',
                chatToken: 'pat-chat-cn',
                chatRefresh: null,
              ),
      );
      final manager = uncoordinated(store: store, login: login);

      final qoder = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(qoder.status, PluginAccountStatus.connected);
      expect(qoder.failure, isNull);
      expect(qoder.modelsSynced, isFalse);
      expect(qoder.expiresAtMillis, _patCredential().expiresAtMillis);
      final cn = await manager
          .login(ModelPluginSite.qoderCn)
          .timeout(const Duration(seconds: 2));
      expect(cn.status, PluginAccountStatus.connected);
      expect(cn.failure, isNull);
      expect(store.writes, <String>['qoder', 'qoder-cn']);

      final qoderRaw = (await store.read('qoder'))!;
      final cnRaw = (await store.read('qoder-cn'))!;
      final qoderRecord = jsonDecode(qoderRaw) as Map<String, dynamic>;
      final cnRecord = jsonDecode(cnRaw) as Map<String, dynamic>;
      _expectPatRecord(
        qoderRecord,
        uid: 'pat-uid-qoder',
        site: 'qoder',
        chatToken: 'pat-chat-qoder',
        chatRefresh: 'pat-refresh-qoder',
      );
      _expectPatRecord(
        cnRecord,
        uid: 'pat-uid-cn',
        site: 'qoder-cn',
        chatToken: 'pat-chat-cn',
        chatRefresh: null,
      );
      expect(qoderRecord['localId'], isNot(cnRecord['localId']));
      expect('$qoder $cn ${_patCredential()}', isNot(contains('pat-chat')));
      expect('$qoder $cn', isNot(contains('pat-uid')));
      expect('$qoder $cn', isNot(contains('pat-machine')));
      expect('$qoder $cn', isNot(contains(qoderRecord['localId'] as String)));

      final restartLogin = _FakeLoginAdapter(
        (site, _) async => fail('restore must not trigger login'),
      );
      final restarted = uncoordinated(store: store, login: restartLogin);
      final all = await restarted.restoreAll().timeout(
        const Duration(seconds: 2),
      );
      expect(all[ModelPluginSite.qoder]!.status, PluginAccountStatus.connected);
      expect(all[ModelPluginSite.qoder]!.failure, isNull);
      expect(
        all[ModelPluginSite.qoder]!.expiresAtMillis,
        _patCredential().expiresAtMillis,
      );
      expect(
        all[ModelPluginSite.qoderCn]!.status,
        PluginAccountStatus.connected,
      );
      expect(all[ModelPluginSite.qoderCn]!.failure, isNull);
      expect(restartLogin.sites, isEmpty);
      expect(store.writes, <String>['qoder', 'qoder-cn']);

      final disconnected = await restarted
          .disconnect(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(disconnected.failure, isNull);
      expect(await store.read('qoder'), isNull);
      expect(await store.read('qoder-cn'), cnRaw);
      expect(
        restarted.snapshot(ModelPluginSite.qoderCn).status,
        PluginAccountStatus.connected,
      );
      final restoredAfterDisconnect = await restarted.restore(
        ModelPluginSite.qoder,
      );
      expect(restoredAfterDisconnect.status, PluginAccountStatus.disconnected);
      expect(restoredAfterDisconnect.failure, isNull);
      expect(store.deletes, <String>['qoder']);

      await manager.close();
      await restarted.close();
    });

    test('rejects invalid pat credentials without writing', () async {
      final cases =
          <
            String,
            ({
              PluginLoginCredential credential,
              PluginAccountFailure failure,
              ModelPluginSite site,
            })
          >{
            'pat non-empty device token': (
              credential: _patCredential(deviceToken: 'forged-device-token'),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat whitespace device token': (
              credential: _patCredential(deviceToken: ' '),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat device refresh': (
              credential: _patCredential(
                deviceRefresh: 'forged-device-refresh',
              ),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat deviceChat': (
              credential: _patCredential(deviceChat: true),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat empty chat token': (
              credential: _patCredential(chatToken: ''),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat blank chat token': (
              credential: _patCredential(chatToken: '   '),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat control chat token': (
              credential: _patCredential(chatToken: 'token\n'),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat blank chat refresh': (
              credential: _patCredential(chatRefresh: '   '),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat raw pat as chat token': (
              credential: _patCredential(chatToken: 'pt-raw-pat-value'),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat whitespace masked raw pat as chat token': (
              credential: _patCredential(chatToken: '  pt-raw-pat-value  '),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat raw pat as chat refresh': (
              credential: _patCredential(chatRefresh: 'pt-raw-pat-refresh'),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat whitespace masked raw pat as chat refresh': (
              credential: _patCredential(chatRefresh: '  pt-raw-pat-refresh '),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat empty uid': (
              credential: _patCredential(uid: ''),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat blank machine': (
              credential: _patCredential(machineId: ' \t '),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat site mismatch': (
              credential: _patCredential(site: ModelPluginSite.qoderCn),
              failure: PluginAccountFailure.siteMismatch,
              site: ModelPluginSite.qoder,
            ),
            'pat expired': (
              credential: _patCredential(validFor: const Duration(seconds: -1)),
              failure: PluginAccountFailure.sessionExpired,
              site: ModelPluginSite.qoder,
            ),
            'pat oversized chat token': (
              credential: _patCredential(chatToken: 'a' * (32 * 1024 + 1)),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'pat expires beyond max': (
              credential: _patCredential(expiresAtMillis: _maxEpochMillis + 1),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
            'browser empty device token': (
              credential: _browserCredential(deviceToken: ''),
              failure: PluginAccountFailure.invalidCredential,
              site: ModelPluginSite.qoder,
            ),
          };
      for (final entry in cases.entries) {
        final store = _KeyValueStore();
        final login = _FakeLoginAdapter(
          (site, _) async => entry.value.credential,
        );
        final manager = uncoordinated(store: store, login: login);
        final snapshot = await manager
            .login(entry.value.site)
            .timeout(const Duration(seconds: 2));
        expect(
          snapshot.status,
          PluginAccountStatus.disconnected,
          reason: entry.key,
        );
        expect(snapshot.failure, entry.value.failure, reason: entry.key);
        expect(store.writes, isEmpty, reason: entry.key);
        expect(store.deletes, isEmpty, reason: entry.key);
        await manager.close();
      }
    });

    test('stores no raw pat material and keeps the strict key set', () async {
      final store = _KeyValueStore();
      final credential = _patCredential(
        chatToken: 'pat-session-token',
        chatRefresh: 'pat-session-refresh',
      );
      final manager = uncoordinated(
        store: store,
        login: _FakeLoginAdapter((site, _) async => credential),
      );
      final connected = await manager
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(connected.status, PluginAccountStatus.connected);
      final raw = (await store.read('qoder'))!;
      final record = jsonDecode(raw) as Map<String, dynamic>;
      expect(record.keys.toSet(), _v2Keys);
      expect(record.keys.where((key) => key.toLowerCase().contains('pat')), [
        'patAuth',
      ]);
      expect(record['patAuth'], isA<bool>());
      expect(record['patAuth'], isTrue);
      expect(record['deviceToken'], '');
      expect(record['deviceRefresh'], isNull);
      expect(credential.toString(), 'PluginLoginCredential(redacted)');
      expect(credential.toString(), isNot(contains('pat-session-token')));
      await manager.close();
    });

    test('expires to needsRelogin, allows same identity renewal and rejects another uid', () async {
      final store = _KeyValueStore();
      var now = _fixedNow;
      final firstLogin = _FakeLoginAdapter(
        (site, _) async => _patCredential(
          uid: 'pat-uid',
          validFor: const Duration(seconds: 10),
          chatToken: 'pat-chat-1',
          chatRefresh: 'pat-refresh-1',
        ),
      );
      final first = uncoordinated(
        store: store,
        login: firstLogin,
        now: () => now,
      );
      final connected = await first
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(connected.status, PluginAccountStatus.connected);
      final firstRaw = (await store.read('qoder'))!;
      final firstRecord = jsonDecode(firstRaw) as Map<String, dynamic>;
      final localId = firstRecord['localId'] as String;
      final expiry = firstRecord['expiresAt'] as int;
      await first.close();

      now = now.add(const Duration(seconds: 11));
      final secondLogin = _FakeLoginAdapter(
        (site, _) async => _patCredential(
          uid: 'pat-uid',
          validFor: Duration.zero,
          chatToken: 'zero-chat',
          chatRefresh: 'zero-refresh',
        ),
      );
      final second = uncoordinated(
        store: store,
        login: secondLogin,
        now: () => now,
      );
      final expired = await second
          .restore(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(expired.status, PluginAccountStatus.needsRelogin);
      expect(expired.failure, PluginAccountFailure.sessionExpired);
      expect(expired.expiresAtMillis, expiry);
      expect('$expired', isNot(contains('pat-chat-1')));
      expect('$expired', isNot(contains('pat-uid')));

      final stillExpired = await second
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(stillExpired.status, PluginAccountStatus.needsRelogin);
      expect(stillExpired.failure, PluginAccountFailure.sessionExpired);
      expect(store.writes, <String>['qoder']);

      secondLogin.handler = (site, _) async => _patCredential(
        uid: 'pat-uid',
        chatToken: 'pat-chat-2',
        chatRefresh: 'pat-refresh-2',
      );
      final renewed = await second
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(renewed.status, PluginAccountStatus.connected);
      expect(renewed.failure, isNull);
      expect(store.writes, <String>['qoder', 'qoder']);
      final renewedRecord =
          jsonDecode((await store.read('qoder'))!) as Map<String, dynamic>;
      _expectPatRecord(
        renewedRecord,
        uid: 'pat-uid',
        site: 'qoder',
        chatToken: 'pat-chat-2',
        chatRefresh: 'pat-refresh-2',
      );
      expect(renewedRecord['localId'], localId);

      secondLogin.handler = (site, _) async => _patCredential(
        uid: 'pat-uid-other',
        chatToken: 'other-chat',
        chatRefresh: 'other-refresh',
      );
      final mismatch = await second
          .login(ModelPluginSite.qoder)
          .timeout(const Duration(seconds: 2));
      expect(mismatch.status, PluginAccountStatus.connected);
      expect(mismatch.failure, PluginAccountFailure.identityMismatch);
      expect(store.writes, <String>['qoder', 'qoder']);
      final keptRecord =
          jsonDecode((await store.read('qoder'))!) as Map<String, dynamic>;
      expect(keptRecord['uid'], 'pat-uid');
      expect(keptRecord['chatToken'], 'pat-chat-2');
      expect(keptRecord['localId'], localId);
      await second.close();
    });
  });

  group('pat refresh', () {
    test(
      'uses only chatRefresh and preserves the v2 mode and identity',
      () async {
        final root = createRoot('pat-refresh');
        final store = _KeyValueStore();
        final refresh = _FakeRefreshAdapter(
          (request) async => _patCredential(
            site: request.site,
            uid: request.uid,
            machineId: request.machineId,
            chatToken: 'pat-chat-2',
            chatRefresh: 'pat-refresh-2',
          ),
        );
        final login = _FakeLoginAdapter(
          (site, _) async => _patCredential(
            site: site,
            uid: 'pat-uid',
            chatToken: 'pat-chat-1',
            chatRefresh: 'pat-refresh-1',
          ),
        );
        final manager = coordinated(
          store: store,
          login: login,
          refresh: refresh,
          root: root.path,
        );
        final connected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(connected.status, PluginAccountStatus.connected);
        final localId = (jsonDecode(
          (await store.read('qoder'))!,
        ) as Map<String, dynamic>)['localId'];

        final refreshed = await manager
            .refresh(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(refreshed.status, PluginAccountStatus.connected);
        expect(refreshed.failure, isNull);
        final request = refresh.requests.single;
        expect(request.site, ModelPluginSite.qoder);
        expect(request.uid, 'pat-uid');
        expect(request.machineId, 'pat-machine');
        expect(request.expiresAtMillis, _patCredential().expiresAtMillis);
        expect(request.deviceToken, '');
        expect(request.deviceRefresh, isNull);
        expect(request.deviceChat, isFalse);
        expect(request.patAuth, isTrue);
        expect(request.chatToken, 'pat-chat-1');
        expect(request.chatRefresh, 'pat-refresh-1');
        expect(request.toString(), 'PluginAccountRefreshRequest(redacted)');
        expect(request.toString(), isNot(contains('pat-chat')));
        expect(request.toString(), isNot(contains('pat-uid')));

        final record =
            jsonDecode((await store.read('qoder'))!) as Map<String, dynamic>;
        _expectPatRecord(
          record,
          uid: 'pat-uid',
          site: 'qoder',
          chatToken: 'pat-chat-2',
          chatRefresh: 'pat-refresh-2',
        );
        expect(record['localId'], localId);
        expect(store.writes, <String>['qoder', 'qoder']);
        final meta = await PluginAccountCoordination(rootDirectory: root.path)
            .readMetadata(ModelPluginSite.qoder);
        expect(meta!.pendingRotation, isFalse);
        expect(meta.disconnected, isFalse);
        await manager.close();
      },
    );

    test(
      'refresh without chatRefresh is unavailable and never converts modes',
      () async {
        final root = createRoot('pat-no-material');
        final store = _KeyValueStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final refresh = _FakeRefreshAdapter(
          (request) async => fail('refresh adapter must not be invoked'),
        );
        final manager = coordinated(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async => _patCredential(
              site: site,
              chatToken: 'pat-chat-only',
              chatRefresh: null,
            ),
          ),
          refresh: refresh,
          root: root.path,
        );
        final connected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(connected.status, PluginAccountStatus.connected);
        final rawBefore = (await store.read('qoder'))!;
        final metaBefore = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );

        final unavailable = await manager
            .refresh(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(unavailable.status, PluginAccountStatus.connected);
        expect(unavailable.failure, PluginAccountFailure.refreshUnavailable);
        expect(unavailable.expiresAtMillis, connected.expiresAtMillis);
        expect(refresh.requests, isEmpty);
        expect(store.writes, <String>['qoder']);
        expect(await store.read('qoder'), rawBefore);
        final metaAfter = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(metaAfter!.revision, metaBefore!.revision);
        expect(metaAfter.pendingRotation, isFalse);
        expect(metaAfter.disconnected, isFalse);
        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.connected,
        );
        expect(manager.snapshot(ModelPluginSite.qoder).failure, isNull);
        await manager.close();

        final browserRoot = createRoot('browser-no-material');
        final browserStore = _KeyValueStore();
        final browserRefresh = _FakeRefreshAdapter(
          (request) async => fail('refresh adapter must not be invoked'),
        );
        final browserManager = coordinated(
          store: browserStore,
          login: _FakeLoginAdapter(
            (site, _) async => _browserCredential(
              site: site,
              deviceRefresh: null,
              chatRefresh: null,
            ),
          ),
          refresh: browserRefresh,
          root: browserRoot.path,
        );
        final browserConnected = await browserManager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(browserConnected.status, PluginAccountStatus.connected);
        final browserRaw = (await browserStore.read('qoder'))!;
        final browserUnavailable = await browserManager
            .refresh(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(browserUnavailable.status, PluginAccountStatus.connected);
        expect(
          browserUnavailable.failure,
          PluginAccountFailure.refreshUnavailable,
        );
        expect(browserRefresh.requests, isEmpty);
        expect(await browserStore.read('qoder'), browserRaw);
        final browserRecord = jsonDecode(browserRaw) as Map<String, dynamic>;
        expect(browserRecord['version'], 1);
        expect(browserRecord.containsKey('patAuth'), isFalse);
        expect(browserRecord.keys.toSet(), _v1Keys);
        await browserManager.close();
      },
    );

    test('refresh mode tampering fails closed with pending rotation across restart', () async {
      final scenarios =
          <
            String,
            ({
              bool storedPat,
              PluginLoginCredential Function(PluginAccountRefreshRequest) build,
              PluginAccountFailure failure,
            })
          >{
            'pat to browser': (
              storedPat: true,
              build: (request) => _browserCredential(
                site: request.site,
                uid: request.uid,
                chatToken: 'new-chat',
                chatRefresh: 'new-refresh',
              ),
              failure: PluginAccountFailure.invalidCredential,
            ),
            'browser to pat': (
              storedPat: false,
              build: (request) => _patCredential(
                site: request.site,
                uid: request.uid,
                chatToken: 'new-chat',
                chatRefresh: 'new-refresh',
              ),
              failure: PluginAccountFailure.invalidCredential,
            ),
            'pat forged device token': (
              storedPat: true,
              build: (request) => _patCredential(
                site: request.site,
                uid: request.uid,
                deviceToken: 'forged-device',
                chatToken: 'new-chat',
                chatRefresh: 'new-refresh',
              ),
              failure: PluginAccountFailure.invalidCredential,
            ),
            'pat forged device refresh': (
              storedPat: true,
              build: (request) => _patCredential(
                site: request.site,
                uid: request.uid,
                deviceRefresh: 'forged-device-refresh',
                chatToken: 'new-chat',
                chatRefresh: 'new-refresh',
              ),
              failure: PluginAccountFailure.invalidCredential,
            ),
            'pat different uid': (
              storedPat: true,
              build: (request) => _patCredential(
                site: request.site,
                uid: 'pat-uid-other',
                chatToken: 'new-chat',
                chatRefresh: 'new-refresh',
              ),
              failure: PluginAccountFailure.identityMismatch,
            ),
            'pat raw token as chat token': (
              storedPat: true,
              build: (request) => _patCredential(
                site: request.site,
                uid: request.uid,
                chatToken: '  pt-raw-pat-value  ',
                chatRefresh: 'new-refresh',
              ),
              failure: PluginAccountFailure.invalidCredential,
            ),
          };
      var index = 0;
      for (final entry in scenarios.entries) {
        index += 1;
        final root = createRoot('mode-tamper-$index');
        final store = _KeyValueStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final storedPat = entry.value.storedPat;
        final login = _FakeLoginAdapter(
          (site, _) async => storedPat
              ? _patCredential(
                  site: site,
                  uid: 'pat-uid',
                  chatToken: 'old-chat',
                  chatRefresh: 'old-refresh',
                )
              : _browserCredential(
                  site: site,
                  uid: 'pat-uid',
                  chatToken: 'old-chat',
                  chatRefresh: 'old-refresh',
                ),
        );
        final refresh = _FakeRefreshAdapter(
          (request) async => entry.value.build(request),
        );
        final manager = coordinated(
          store: store,
          login: login,
          refresh: refresh,
          root: root.path,
        );
        final connected = await manager
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(
          connected.status,
          PluginAccountStatus.connected,
          reason: entry.key,
        );
        final rawBefore = (await store.read('qoder'))!;
        final recordBefore = jsonDecode(rawBefore) as Map<String, dynamic>;
        final localId = recordBefore['localId'] as String;
        final metaBefore = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );

        final result = await manager
            .refresh(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(
          result.status,
          PluginAccountStatus.needsRelogin,
          reason: entry.key,
        );
        expect(result.failure, entry.value.failure, reason: entry.key);
        expect(result.expiresAtMillis, isNull, reason: entry.key);
        expect(store.writes, <String>['qoder'], reason: entry.key);
        expect(await store.read('qoder'), rawBefore, reason: entry.key);
        final metaAfter = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(metaAfter!.pendingRotation, isTrue, reason: entry.key);
        expect(metaAfter.disconnected, isFalse, reason: entry.key);
        expect(
          metaAfter.revision,
          isNot(metaBefore!.revision),
          reason: entry.key,
        );
        await manager.close();

        final restartRefresh = _FakeRefreshAdapter(
          (request) async => fail('pending rotation must block refresh'),
        );
        final restarted = coordinated(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async => storedPat
                ? _patCredential(
                    site: site,
                    uid: 'pat-uid',
                    chatToken: 'recovered-chat',
                    chatRefresh: 'recovered-refresh',
                  )
                : _browserCredential(
                    site: site,
                    uid: 'pat-uid',
                    chatToken: 'recovered-chat',
                    chatRefresh: 'recovered-refresh',
                  ),
          ),
          refresh: restartRefresh,
          root: root.path,
        );
        final restored = await restarted.restore(ModelPluginSite.qoder);
        expect(
          restored.status,
          PluginAccountStatus.needsRelogin,
          reason: entry.key,
        );
        expect(
          restored.failure,
          PluginAccountFailure.pendingRotation,
          reason: entry.key,
        );
        expect(restored.expiresAtMillis, isNull, reason: entry.key);
        final blocked = await restarted.refresh(ModelPluginSite.qoder);
        expect(
          blocked.failure,
          PluginAccountFailure.pendingRotation,
          reason: entry.key,
        );
        expect(restartRefresh.requests, isEmpty, reason: entry.key);
        expect(await store.read('qoder'), rawBefore, reason: entry.key);

        final recovered = await restarted
            .login(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(
          recovered.status,
          PluginAccountStatus.connected,
          reason: entry.key,
        );
        expect(recovered.failure, isNull, reason: entry.key);
        final recoveredRecord =
            jsonDecode((await store.read('qoder'))!) as Map<String, dynamic>;
        expect(recoveredRecord['localId'], localId, reason: entry.key);
        expect(recoveredRecord['uid'], 'pat-uid', reason: entry.key);
        expect(
          recoveredRecord['chatToken'],
          'recovered-chat',
          reason: entry.key,
        );
        if (storedPat) {
          _expectPatRecord(
            recoveredRecord,
            uid: 'pat-uid',
            site: 'qoder',
            chatToken: 'recovered-chat',
            chatRefresh: 'recovered-refresh',
          );
        } else {
          expect(recoveredRecord['version'], 1, reason: entry.key);
          expect(recoveredRecord['patAuth'], isNull, reason: entry.key);
          expect(recoveredRecord.keys.toSet(), _v1Keys, reason: entry.key);
        }
        final metaRecovered = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(metaRecovered!.pendingRotation, isFalse, reason: entry.key);
        expect(metaRecovered.disconnected, isFalse, reason: entry.key);
        await restarted.close();
      }
    });

    test('drops a late pat refresh when the stored mode changes', () async {
      final root = createRoot('pat-late-mode');
      final store = _KeyValueStore();
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final gate = Completer<PluginLoginCredential>();
      final started = Completer<void>();
      final refresh = _FakeRefreshAdapter((request) {
        if (!started.isCompleted) {
          started.complete();
        }
        return gate.future;
      });
      final manager = coordinated(
        store: store,
        login: _FakeLoginAdapter(
          (site, _) async => _patCredential(
            site: site,
            uid: 'pat-uid',
            chatToken: 'pat-chat-1',
            chatRefresh: 'pat-refresh-1',
          ),
        ),
        refresh: refresh,
        root: root.path,
      );
      expect(
        (await manager.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final recordBefore =
          jsonDecode((await store.read('qoder'))!) as Map<String, dynamic>;
      final localId = recordBefore['localId'] as String;
      final refreshFuture = manager.refresh(ModelPluginSite.qoder);
      await started.future.timeout(const Duration(seconds: 2));

      final external = jsonEncode(
        _browserRecordMap(
          localId: localId,
          uid: 'pat-uid',
          chatToken: 'external-chat',
          chatRefresh: 'external-refresh',
          deviceToken: 'external-device',
          deviceRefresh: 'external-device-refresh',
        ),
      );
      await store.write('qoder', external);
      store.writes.clear();

      gate.complete(
        _patCredential(
          site: ModelPluginSite.qoder,
          uid: 'pat-uid',
          chatToken: 'late-chat',
          chatRefresh: 'late-refresh',
        ),
      );
      final result = await refreshFuture.timeout(const Duration(seconds: 3));
      expect(result.status, PluginAccountStatus.needsRelogin);
      expect(result.failure, PluginAccountFailure.stale);
      expect(store.writes, isEmpty);
      expect(await store.read('qoder'), external);
      final meta = await coordination.readMetadata(ModelPluginSite.qoder);
      expect(meta!.pendingRotation, isTrue);
      await manager.close();
    });

    test('rereads a rotated pat record from another manager without refreshing again', () async {
      final root = createRoot('pat-generation');
      final store = _KeyValueStore();
      final coordinationA = PluginAccountCoordination(rootDirectory: root.path);
      final coordinationB = PluginAccountCoordination(rootDirectory: root.path);
      var calls = 0;
      final refresh = _FakeRefreshAdapter((request) async {
        calls += 1;
        return _patCredential(
          site: request.site,
          uid: request.uid,
          machineId: request.machineId,
          chatToken: 'pat-chat-2',
          chatRefresh: 'pat-refresh-2',
        );
      });
      final managerA = PluginAccountManager(
        secretStore: store,
        loginAdapter: _FakeLoginAdapter(
          (site, _) async => _patCredential(
            site: site,
            uid: 'pat-uid',
            chatToken: 'pat-chat-1',
            chatRefresh: 'pat-refresh-1',
          ),
        ),
        refreshAdapter: refresh,
        coordination: coordinationA,
        now: () => _fixedNow,
      );
      expect(
        (await managerA.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final managerB = PluginAccountManager(
        secretStore: store,
        loginAdapter: _FakeLoginAdapter(
          (site, _) async => fail('managed restore only'),
        ),
        refreshAdapter: refresh,
        coordination: coordinationB,
        now: () => _fixedNow,
      );
      expect(
        (await managerB.restore(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final refreshedB = await managerB.refresh(ModelPluginSite.qoder);
      expect(refreshedB.status, PluginAccountStatus.connected);
      expect(refreshedB.failure, isNull);
      expect(calls, 1);
      final rawAfterB = (await store.read('qoder'))!;
      final metaAfterB = await coordinationB.readMetadata(
        ModelPluginSite.qoder,
      );

      final rereadA = await managerA.refresh(ModelPluginSite.qoder);
      expect(rereadA.status, PluginAccountStatus.connected);
      expect(rereadA.failure, isNull);
      expect(calls, 1);
      expect(await store.read('qoder'), rawAfterB);
      final metaAfterA = await coordinationA.readMetadata(
        ModelPluginSite.qoder,
      );
      expect(metaAfterA!.revision, metaAfterB!.revision);
      expect(metaAfterA.pendingRotation, isFalse);
      await managerA.close();
      await managerB.close();
    });
  });

  group('stored record compatibility and tampering', () {
    test(
      'v1 browser records stay readable and refresh keeps the v1 format',
      () async {
        final store = _KeyValueStore();
        await store.write(
          'qoder',
          jsonEncode(
            _browserRecordMap(
              uid: 'uid-stored',
              machineId: 'machine-stored',
              expiresAt: _farFutureMillis,
              deviceToken: 'stored-device-token',
              deviceRefresh: 'stored-device-refresh',
              chatToken: 'stored-chat-token',
              chatRefresh: 'stored-chat-refresh',
            ),
          ),
        );
        store.writes.clear();
        final refresh = _FakeRefreshAdapter(
          (request) async => _browserCredential(
            site: request.site,
            uid: request.uid,
            machineId: request.machineId,
            expiresAtMillis: _farFutureMillis,
            deviceToken: 'rotated-device',
            deviceRefresh: 'rotated-device-refresh',
            chatToken: 'rotated-chat',
            chatRefresh: 'rotated-chat-refresh',
          ),
        );
        final manager = uncoordinated(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async => fail('restore must not trigger login'),
          ),
          refresh: refresh,
        );
        final restored = await manager
            .restore(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(restored.status, PluginAccountStatus.connected);
        expect(restored.failure, isNull);
        expect(restored.expiresAtMillis, _farFutureMillis);
        expect(store.writes, isEmpty);

        final refreshed = await manager
            .refresh(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(refreshed.status, PluginAccountStatus.connected);
        expect(refreshed.failure, isNull);
        final request = refresh.requests.single;
        expect(request.patAuth, isFalse);
        expect(request.deviceToken, 'stored-device-token');
        expect(request.deviceRefresh, 'stored-device-refresh');
        expect(request.chatToken, 'stored-chat-token');
        expect(request.chatRefresh, 'stored-chat-refresh');
        expect(request.deviceChat, isFalse);
        final record =
            jsonDecode((await store.read('qoder'))!) as Map<String, dynamic>;
        expect(record['version'], pluginAccountRecordVersion);
        expect(record.keys.toSet(), _v1Keys);
        expect(record.containsKey('patAuth'), isFalse);
        expect(record['deviceToken'], 'rotated-device');
        expect(record['chatToken'], 'rotated-chat');
        await manager.close();
      },
    );

    test('rejects mixed, unknown or tampered pat records on restore', () async {
      final cases =
          <String, ({Map<String, Object?> record, ModelPluginSite site})>{
            'v1 with injected patAuth': (
              record: _browserRecordMap()..['patAuth'] = true,
              site: ModelPluginSite.qoder,
            ),
            'v1 with injected raw pat': (
              record: _browserRecordMap()..['pat'] = 'raw-pat-value',
              site: ModelPluginSite.qoder,
            ),
            'v1 float version': (
              record: _browserRecordMap(version: 1.0),
              site: ModelPluginSite.qoder,
            ),
            'v2 float version': (
              record: _patRecordMap(version: 2.0),
              site: ModelPluginSite.qoder,
            ),
            'v2 with patAuth false': (
              record: _patRecordMap(patAuth: false),
              site: ModelPluginSite.qoder,
            ),
            'v2 with string patAuth': (
              record: _patRecordMap(patAuth: 'true'),
              site: ModelPluginSite.qoder,
            ),
            'v2 missing patAuth': (
              record: _patRecordMap()..remove('patAuth'),
              site: ModelPluginSite.qoder,
            ),
            'v2 with device token': (
              record: _patRecordMap(deviceToken: 'raw-pat-device-token'),
              site: ModelPluginSite.qoder,
            ),
            'v2 with device refresh': (
              record: _patRecordMap(deviceRefresh: 'device-refresh'),
              site: ModelPluginSite.qoder,
            ),
            'v2 with deviceChat on qoder': (
              record: _patRecordMap(deviceChat: true),
              site: ModelPluginSite.qoder,
            ),
            'v2 with deviceChat on qoder-cn': (
              record: _patRecordMap(site: 'qoder-cn', deviceChat: true),
              site: ModelPluginSite.qoderCn,
            ),
            'v2 with empty chat token': (
              record: _patRecordMap(chatToken: ''),
              site: ModelPluginSite.qoder,
            ),
            'v2 with blank chat refresh': (
              record: _patRecordMap(chatRefresh: '   '),
              site: ModelPluginSite.qoder,
            ),
            'v2 with raw pat as chat token': (
              record: _patRecordMap(chatToken: 'pt-raw-pat-value'),
              site: ModelPluginSite.qoder,
            ),
            'v2 with whitespace masked raw pat chat token': (
              record: _patRecordMap(chatToken: '  pt-raw-pat-value '),
              site: ModelPluginSite.qoder,
            ),
            'v2 with raw pat as chat refresh': (
              record: _patRecordMap(chatRefresh: 'pt-raw-pat-refresh'),
              site: ModelPluginSite.qoder,
            ),
            'v2 with whitespace masked raw pat chat refresh': (
              record: _patRecordMap(chatRefresh: '  pt-raw-pat-refresh '),
              site: ModelPluginSite.qoder,
            ),
            'v2 with numeric uid': (
              record: _patRecordMap(uid: 7),
              site: ModelPluginSite.qoder,
            ),
            'v2 with numeric machine': (
              record: _patRecordMap(machineId: 7),
              site: ModelPluginSite.qoder,
            ),
            'v2 with injected raw pat': (
              record: _patRecordMap()..['pat'] = 'raw-pat-value',
              site: ModelPluginSite.qoder,
            ),
            'v2 with extra field': (
              record: _patRecordMap()..['extra'] = 1,
              site: ModelPluginSite.qoder,
            ),
            'v2 cross site': (
              record: _patRecordMap(site: 'qoder-cn'),
              site: ModelPluginSite.qoder,
            ),
            'v2 unknown version': (
              record: _patRecordMap(version: 3),
              site: ModelPluginSite.qoder,
            ),
            'v2 string version': (
              record: _patRecordMap(version: '2'),
              site: ModelPluginSite.qoder,
            ),
            'v2 blank uid': (
              record: _patRecordMap(uid: '   '),
              site: ModelPluginSite.qoder,
            ),
            'v2 blank machine': (
              record: _patRecordMap(machineId: ' \t '),
              site: ModelPluginSite.qoder,
            ),
            'v2 control token': (
              record: _patRecordMap(chatToken: 'token\n'),
              site: ModelPluginSite.qoder,
            ),
            'v2 zero expiry': (
              record: _patRecordMap(expiresAt: 0),
              site: ModelPluginSite.qoder,
            ),
            'v2 huge expiry': (
              record: _patRecordMap(expiresAt: _maxEpochMillis + 1),
              site: ModelPluginSite.qoder,
            ),
          };
      for (final entry in cases.entries) {
        final store = _KeyValueStore();
        await store.write(
          entry.value.site.wireName,
          jsonEncode(entry.value.record),
        );
        store.reads.clear();
        store.writes.clear();
        final manager = uncoordinated(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async => fail('restore must not trigger login'),
          ),
        );
        final snapshot = await manager
            .restore(entry.value.site)
            .timeout(const Duration(seconds: 2));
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
          isNot(contains('raw-pat-device-token')),
          reason: entry.key,
        );
        expect(
          '$snapshot',
          isNot(contains('raw-pat-value')),
          reason: entry.key,
        );
        expect(
          '$snapshot',
          isNot(contains('stored-chat-token')),
          reason: entry.key,
        );
        expect(store.writes, isEmpty, reason: entry.key);
        expect(store.deletes, isEmpty, reason: entry.key);
        await manager.close();
      }

      final cnStore = _KeyValueStore();
      await cnStore.write(
        'qoder-cn',
        jsonEncode(_patRecordMap(site: 'qoder-cn', chatRefresh: null)),
      );
      final cnManager = uncoordinated(
        store: cnStore,
        login: _FakeLoginAdapter(
          (site, _) async => fail('restore must not trigger login'),
        ),
      );
      final restoredCn = await cnManager
          .restore(ModelPluginSite.qoderCn)
          .timeout(const Duration(seconds: 2));
      expect(restoredCn.status, PluginAccountStatus.connected);
      expect(restoredCn.failure, isNull);
      await cnManager.close();
    });
  });
}
