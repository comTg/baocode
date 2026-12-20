import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final DateTime _fixedNow = DateTime.utc(2026, 12, 20, 12);

class _FakeSecretStore implements SecretStore {
  final Map<String, String> values = <String, String>{};
  final List<String> reads = <String>[];
  final List<String> writes = <String>[];
  final List<String> deletes = <String>[];
  final List<String> events = <String>[];
  bool failRead = false;
  bool failWrite = false;
  bool failDelete = false;
  Completer<void>? writeStarted;
  Completer<void>? writeGate;

  @override
  Future<String?> read(String id) async {
    reads.add(id);
    events.add('read-start:$id');
    if (failRead) {
      events.add('read-fail:$id');
      throw StateError('read secret detail');
    }
    final value = values[id];
    events.add('read-end:$id');
    return value;
  }

  @override
  Future<void> write(String id, String value) async {
    writes.add(id);
    events.add('write-start:$id');
    final started = writeStarted;
    if (started != null && !started.isCompleted) {
      started.complete();
    }
    final gate = writeGate;
    if (gate != null) {
      await gate.future;
    }
    if (failWrite) {
      events.add('write-fail:$id');
      throw StateError('write secret detail');
    }
    values[id] = value;
    events.add('write-end:$id');
  }

  @override
  Future<void> delete(String id) async {
    deletes.add(id);
    events.add('delete-start:$id');
    if (failDelete) {
      events.add('delete-fail:$id');
      throw StateError('delete secret detail');
    }
    values.remove(id);
    events.add('delete-end:$id');
  }
}

class _FakeLoginAdapter implements PluginAccountLoginAdapter {
  _FakeLoginAdapter(this.handler);

  final Future<PluginLoginCredential> Function(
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

  final Future<PluginLoginCredential> Function(
    PluginAccountRefreshRequest request,
  )
  handler;
  final List<PluginAccountRefreshRequest> requests =
      <PluginAccountRefreshRequest>[];

  @override
  Future<PluginLoginCredential> refresh(PluginAccountRefreshRequest request) {
    requests.add(request);
    return handler(request);
  }
}

PluginLoginCredential _credential({
  required ModelPluginSite site,
  int? expiresAtMillis,
  String uid = 'uid-1',
  String machineId = 'machine-1',
  String deviceToken = 'device-token',
  String? deviceRefresh = 'device-refresh',
  String chatToken = 'chat-token',
  String? chatRefresh = 'chat-refresh',
  bool deviceChat = false,
}) => PluginLoginCredential(
  site: site,
  uid: uid,
  machineId: machineId,
  expiresAtMillis:
      expiresAtMillis ??
      _fixedNow.add(const Duration(hours: 1)).millisecondsSinceEpoch,
  deviceToken: deviceToken,
  deviceRefresh: deviceRefresh,
  chatToken: chatToken,
  chatRefresh: chatRefresh,
  deviceChat: deviceChat,
);

PluginAccountManager _manager({
  required SecretStore store,
  required PluginAccountLoginAdapter login,
  PluginAccountRefreshAdapter? refresh,
  required PluginAccountCoordination coordination,
  Duration refreshTimeout = pluginAccountDefaultRefreshTimeout,
}) => PluginAccountManager(
  secretStore: store,
  loginAdapter: login,
  refreshAdapter: refresh,
  coordination: coordination,
  now: () => _fixedNow,
  refreshTimeout: refreshTimeout,
);

Map<String, dynamic> _storedRecord(
  _FakeSecretStore store,
  ModelPluginSite site,
) => (jsonDecode(store.values[site.wireName]!) as Map<String, dynamic>);

String _dartExecutable() {
  final name = Platform.isWindows ? 'dart.exe' : 'dart';
  final sibling = p.join(p.dirname(Platform.resolvedExecutable), name);
  if (File(sibling).existsSync()) {
    return sibling;
  }
  return Platform.isWindows ? 'dart.exe' : 'dart';
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('plugin-account-coord-');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Directory createRoot(String name) =>
      Directory(p.join(tempDir.path, name))..createSync();

  group('coordination files', () {
    test('metadata stays narrow and lock files persist', () async {
      final root = createRoot('shared');
      final store = _FakeSecretStore();
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final login = _FakeLoginAdapter(
        (site, _) async => _credential(
          site: site,
          deviceToken: 'secret-device-token',
          deviceRefresh: 'secret-device-refresh',
          chatToken: 'secret-chat-token',
          chatRefresh: 'secret-chat-refresh',
        ),
      );
      final manager = _manager(
        store: store,
        login: login,
        coordination: coordination,
      );

      final snapshot = await manager.login(ModelPluginSite.qoder);
      expect(snapshot.status, PluginAccountStatus.connected);
      expect(snapshot.toString(), isNot(contains('secret-device-token')));
      expect(snapshot.toString(), isNot(contains('secret-chat-token')));
      expect(snapshot.toString(), isNot(contains('uid-1')));
      expect(snapshot.toString(), isNot(contains('machine-1')));
      final record = _storedRecord(store, ModelPluginSite.qoder);
      final localId = record['localId'] as String;

      final metadataPath = coordination.metadataPathFor(ModelPluginSite.qoder);
      final lockPath = coordination.lockPathFor(ModelPluginSite.qoder);
      expect(File(metadataPath).existsSync(), isTrue);
      expect(File(lockPath).existsSync(), isTrue);
      final raw = File(metadataPath).readAsStringSync();
      expect(raw.length, lessThanOrEqualTo(pluginAccountMaxMetadataBytes));
      for (final sensitive in <String>[
        'uid-1',
        'machine-1',
        'secret-device-token',
        'secret-device-refresh',
        'secret-chat-token',
        'secret-chat-refresh',
        localId,
      ]) {
        expect(raw, isNot(contains(sensitive)));
      }
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded.keys.toSet(), <String>{
        'version',
        'revision',
        'pendingRotation',
        'disconnected',
      });
      expect(decoded['version'], pluginAccountMetadataVersion);
      expect(decoded['revision'], matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(decoded['pendingRotation'], isFalse);
      expect(decoded['disconnected'], isFalse);
      final revisionAfterLogin = decoded['revision'] as String;
      final entries = Directory(p.dirname(metadataPath))
          .listSync()
          .map((entry) => p.basename(entry.path))
          .toSet();
      expect(entries, containsAll(<String>['qoder.json', 'qoder.lock']));
      expect(
        entries.any((name) => name.startsWith('.plugin-account-')),
        isFalse,
      );

      final disconnected = await manager.disconnect(ModelPluginSite.qoder);
      expect(disconnected.status, PluginAccountStatus.disconnected);
      expect(File(lockPath).existsSync(), isTrue);
      final after = jsonDecode(
        File(metadataPath).readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(after['revision'], isNot(revisionAfterLogin));
      expect(after['revision'], matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(after['pendingRotation'], isFalse);
      expect(after['disconnected'], isFalse);
      await manager.close();
    });

    test(
      'rejects relative roots and unsafe metadata or lock entries',
      () async {
        expect(
          () => PluginAccountCoordination(rootDirectory: 'relative/root'),
          throwsArgumentError,
        );
        final root = createRoot('root');
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final metadataPath = coordination.metadataPathFor(
          ModelPluginSite.qoder,
        );
        final lockPath = coordination.lockPathFor(ModelPluginSite.qoderCn);
        Directory(p.dirname(metadataPath)).createSync(recursive: true);

        Directory(metadataPath).createSync();
        await expectLater(
          coordination.readMetadata(ModelPluginSite.qoder),
          throwsA(
            isA<PluginAccountCoordinationException>().having(
              (error) => error.failure,
              'failure',
              PluginAccountCoordinationFailure.unsafePath,
            ),
          ),
        );
        Directory(metadataPath).deleteSync();

        Directory(lockPath).createSync();
        await expectLater(
          coordination.withSiteLock(ModelPluginSite.qoderCn, (lock) async {}),
          throwsA(
            isA<PluginAccountCoordinationException>().having(
              (error) => error.failure,
              'failure',
              PluginAccountCoordinationFailure.unsafePath,
            ),
          ),
        );
        Directory(lockPath).deleteSync();
      },
    );

    test(
      'rejects symlinked root, metadata and lock paths',
      skip: Platform.isWindows ? 'symlinks need extra privileges' : false,
      () async {
        final target = createRoot('target');
        final linkRoot = Link(p.join(tempDir.path, 'link-root'));
        linkRoot.createSync(target.path);
        final linkedCoordination = PluginAccountCoordination(
          rootDirectory: linkRoot.path,
        );
        await expectLater(
          linkedCoordination.readMetadata(ModelPluginSite.qoder),
          throwsA(
            isA<PluginAccountCoordinationException>().having(
              (error) => error.failure,
              'failure',
              PluginAccountCoordinationFailure.unsafePath,
            ),
          ),
        );

        final root = createRoot('real-root');
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final baseDir = Directory(
          p.dirname(coordination.metadataPathFor(ModelPluginSite.qoder)),
        )..createSync(recursive: true);
        final targetFile = File(p.join(target.path, 'target.json'))
          ..writeAsStringSync('{}');
        final metadataLink = Link(
          coordination.metadataPathFor(ModelPluginSite.qoder),
        )..createSync(targetFile.path);
        await expectLater(
          coordination.readMetadata(ModelPluginSite.qoder),
          throwsA(
            isA<PluginAccountCoordinationException>().having(
              (error) => error.failure,
              'failure',
              PluginAccountCoordinationFailure.unsafePath,
            ),
          ),
        );
        metadataLink.deleteSync();

        final lockTarget = File(p.join(target.path, 'target.lock'))
          ..writeAsStringSync('');
        final lockLink = Link(coordination.lockPathFor(ModelPluginSite.qoderCn))
          ..createSync(lockTarget.path);
        await expectLater(
          coordination.withSiteLock(ModelPluginSite.qoderCn, (lock) async {}),
          throwsA(
            isA<PluginAccountCoordinationException>().having(
              (error) => error.failure,
              'failure',
              PluginAccountCoordinationFailure.unsafePath,
            ),
          ),
        );
        lockLink.deleteSync();
        expect(baseDir.existsSync(), isTrue);
      },
    );

    test('corrupt or oversized metadata fails closed everywhere', () async {
      final root = createRoot('root');
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final store = _FakeSecretStore();
      final login1 = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final manager1 = _manager(
        store: store,
        login: login1,
        coordination: coordination,
      );
      expect(
        (await manager1.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final writesAfterLogin = store.writes.length;
      final deletesAfterLogin = store.deletes.length;
      final readsAfterLogin = store.reads.length;

      final metadataFile = File(
        coordination.metadataPathFor(ModelPluginSite.qoder),
      );
      final login2 = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final refresh2 = _FakeRefreshAdapter(
        (request) async => _credential(site: request.site),
      );
      final manager2 = _manager(
        store: store,
        login: login2,
        refresh: refresh2,
        coordination: PluginAccountCoordination(rootDirectory: root.path),
      );

      metadataFile.writeAsStringSync('{broken');
      var snapshot = await manager2.restore(ModelPluginSite.qoder);
      expect(snapshot.status, isNot(PluginAccountStatus.connected));
      expect(snapshot.failure, PluginAccountFailure.coordinationFailed);
      expect(snapshot.expiresAtMillis, isNull);
      snapshot = await manager2.login(ModelPluginSite.qoder);
      expect(snapshot.failure, PluginAccountFailure.coordinationFailed);
      expect(login2.sites, isEmpty);
      snapshot = await manager2.refresh(ModelPluginSite.qoder);
      expect(snapshot.failure, PluginAccountFailure.coordinationFailed);
      expect(refresh2.requests, isEmpty);

      metadataFile.writeAsStringSync('a' * (pluginAccountMaxMetadataBytes + 1));
      expect(
        (await manager2.restore(ModelPluginSite.qoder)).failure,
        PluginAccountFailure.coordinationFailed,
      );
      metadataFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'version': pluginAccountMetadataVersion,
          'revision': 'a' * 32,
          'pendingRotation': false,
          'disconnected': false,
          'uid': 'uid-1',
        }),
      );
      expect(
        (await manager2.restore(ModelPluginSite.qoder)).failure,
        PluginAccountFailure.coordinationFailed,
      );
      metadataFile.writeAsStringSync('{broken');
      snapshot = await manager2.disconnect(ModelPluginSite.qoder);
      expect(snapshot.status, PluginAccountStatus.cleanupFailed);
      expect(snapshot.failure, isNotNull);

      expect(store.reads.length, readsAfterLogin);
      expect(store.writes.length, writesAfterLogin);
      expect(store.deletes.length, deletesAfterLogin);
      expect(store.values[ModelPluginSite.qoder.wireName], isNotNull);
      await manager1.close();
      await manager2.close();
    });

    test('unsafe metadata path rejects operations without deleting', () async {
      final root = createRoot('root');
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final store = _FakeSecretStore();
      final login1 = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final manager1 = _manager(
        store: store,
        login: login1,
        coordination: coordination,
      );
      expect(
        (await manager1.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final metadataPath = coordination.metadataPathFor(ModelPluginSite.qoder);
      File(metadataPath).deleteSync();
      Directory(metadataPath).createSync();

      final login2 = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final refresh2 = _FakeRefreshAdapter(
        (request) async => _credential(site: request.site),
      );
      final manager2 = _manager(
        store: store,
        login: login2,
        refresh: refresh2,
        coordination: PluginAccountCoordination(rootDirectory: root.path),
      );
      final restored = await manager2.restore(ModelPluginSite.qoder);
      expect(restored.status, PluginAccountStatus.disconnected);
      expect(restored.failure, PluginAccountFailure.coordinationFailed);
      expect(
        (await manager2.login(ModelPluginSite.qoder)).failure,
        PluginAccountFailure.coordinationFailed,
      );
      expect(login2.sites, isEmpty);
      expect(
        (await manager2.refresh(ModelPluginSite.qoder)).failure,
        PluginAccountFailure.coordinationFailed,
      );
      expect(refresh2.requests, isEmpty);
      final blockedDisconnect = await manager2.disconnect(
        ModelPluginSite.qoder,
      );
      expect(blockedDisconnect.status, PluginAccountStatus.cleanupFailed);
      expect(store.deletes, isEmpty);
      expect(store.values[ModelPluginSite.qoder.wireName], isNotNull);
      expect(store.writes.length, 1);
      await manager1.close();
      await manager2.close();
    });

    test(
      'per-site locks serialize the same site and leave others free',
      () async {
        final root = createRoot('locks');
        final first = PluginAccountCoordination(rootDirectory: root.path);
        final second = PluginAccountCoordination(rootDirectory: root.path);
        final entered = Completer<void>();
        final release = Completer<void>();
        var secondCompleted = false;
        final hold = first.withSiteLock(ModelPluginSite.qoder, (lock) async {
          entered.complete();
          await release.future;
        });
        await entered.future.timeout(const Duration(seconds: 2));
        final waiting = second.withSiteLock(ModelPluginSite.qoder, (
          lock,
        ) async {
          secondCompleted = true;
        });
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(secondCompleted, isFalse);
        final otherSite = await second
            .withSiteLock(ModelPluginSite.qoderCn, (lock) async => 'ok')
            .timeout(const Duration(seconds: 2));
        expect(otherSite, 'ok');
        release.complete();
        await hold.timeout(const Duration(seconds: 2));
        await waiting.timeout(const Duration(seconds: 2));
        expect(secondCompleted, isTrue);
        expect(
          File(first.lockPathFor(ModelPluginSite.qoder)).existsSync(),
          isTrue,
        );
        expect(
          File(first.lockPathFor(ModelPluginSite.qoderCn)).existsSync(),
          isTrue,
        );
      },
    );
  });

  group('shared managers and refresh', () {
    test(
      'two managers share storage with independent sites and rotation',
      () async {
        final root = createRoot('shared');
        final store = _FakeSecretStore();
        final coordinationA = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final coordinationB = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final loginA = _FakeLoginAdapter(
          (site, _) async => _credential(
            site: site,
            uid: site == ModelPluginSite.qoder ? 'uid-qoder' : 'uid-cn',
            deviceToken: 'old-device',
            deviceRefresh: 'old-device-refresh',
            chatToken: 'old-chat',
            chatRefresh: 'old-chat-refresh',
          ),
        );
        final gate = Completer<PluginLoginCredential>();
        final refreshStarted = Completer<void>();
        final refreshA = _FakeRefreshAdapter((request) async {
          if (!refreshStarted.isCompleted) {
            refreshStarted.complete();
          }
          await gate.future;
          return _credential(
            site: request.site,
            uid: request.uid,
            machineId: request.machineId,
            deviceToken: 'rotated-device',
            deviceRefresh: 'rotated-device-refresh',
            chatToken: 'rotated-chat',
            chatRefresh: 'rotated-chat-refresh',
          );
        });
        final managerA = _manager(
          store: store,
          login: loginA,
          refresh: refreshA,
          coordination: coordinationA,
        );
        final loginB = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final managerB = _manager(
          store: store,
          login: loginB,
          coordination: coordinationB,
        );

        final initial = await Future.wait(<Future<PluginAccountSnapshot>>[
          managerA.login(ModelPluginSite.qoder),
          managerA.login(ModelPluginSite.qoderCn),
        ]);
        expect(
          initial.map((snapshot) => snapshot.status),
          everyElement(PluginAccountStatus.connected),
        );
        final qoderMetaBefore = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );
        final cnMetaBefore = await coordinationA.readMetadata(
          ModelPluginSite.qoderCn,
        );
        expect(qoderMetaBefore, isNotNull);
        expect(cnMetaBefore, isNotNull);
        expect(qoderMetaBefore!.revision, isNot(cnMetaBefore!.revision));
        final qoderRecordBefore = _storedRecord(store, ModelPluginSite.qoder);
        final qoderLocalId = qoderRecordBefore['localId'];

        final refreshFuture = managerA.refresh(ModelPluginSite.qoder);
        await refreshStarted.future.timeout(const Duration(seconds: 2));
        expect(
          managerA.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.connected,
        );
        final duringMeta = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(duringMeta!.pendingRotation, isTrue);
        expect(
          (await coordinationA.readMetadata(ModelPluginSite.qoderCn))!
              .pendingRotation,
          isFalse,
        );

        final disconnectedCn = await managerB.disconnect(
          ModelPluginSite.qoderCn,
        );
        expect(disconnectedCn.status, PluginAccountStatus.disconnected);
        expect(store.values[ModelPluginSite.qoderCn.wireName], isNull);
        expect(store.values[ModelPluginSite.qoder.wireName], isNotNull);

        gate.complete(_credential(site: ModelPluginSite.qoder));
        final refreshed = await refreshFuture.timeout(
          const Duration(seconds: 3),
        );
        expect(refreshed.status, PluginAccountStatus.connected);
        expect(refreshed.failure, isNull);
        final qoderRecordAfter = _storedRecord(store, ModelPluginSite.qoder);
        expect(qoderRecordAfter['localId'], qoderLocalId);
        expect(qoderRecordAfter['deviceToken'], 'rotated-device');
        expect(qoderRecordAfter['deviceRefresh'], 'rotated-device-refresh');
        expect(qoderRecordAfter['chatToken'], 'rotated-chat');
        expect(qoderRecordAfter['chatRefresh'], 'rotated-chat-refresh');
        final qoderMetaAfter = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(qoderMetaAfter!.pendingRotation, isFalse);
        expect(qoderMetaAfter.disconnected, isFalse);
        expect(qoderMetaAfter.revision, isNot(qoderMetaBefore.revision));

        final restoredB = await managerB.restore(ModelPluginSite.qoder);
        expect(restoredB.status, PluginAccountStatus.connected);
        expect(
          restoredB.expiresAtMillis,
          _fixedNow.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        );
        final restoredCn = await managerA.restore(ModelPluginSite.qoderCn);
        expect(restoredCn.status, PluginAccountStatus.disconnected);
        await managerA.close();
        await managerB.close();
      },
    );

    test('concurrent refresh from two managers rotates only once', () async {
      final root = createRoot('refresh');
      final store = _FakeSecretStore();
      final coordinationA = PluginAccountCoordination(rootDirectory: root.path);
      final coordinationB = PluginAccountCoordination(rootDirectory: root.path);
      final loginA = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final gate = Completer<void>();
      final started = Completer<void>();
      var calls = 0;
      final sharedRefresh = _FakeRefreshAdapter((request) async {
        calls += 1;
        if (!started.isCompleted) {
          started.complete();
        }
        await gate.future;
        return _credential(
          site: request.site,
          uid: request.uid,
          machineId: request.machineId,
          deviceToken: 'device-2',
          deviceRefresh: 'refresh-2',
          chatToken: 'chat-2',
          chatRefresh: 'refresh-2',
        );
      });
      final managerA = _manager(
        store: store,
        login: loginA,
        refresh: sharedRefresh,
        coordination: coordinationA,
      );
      final initial = await managerA.login(ModelPluginSite.qoder);
      expect(initial.status, PluginAccountStatus.connected);
      final original = _storedRecord(store, ModelPluginSite.qoder);
      final localId = original['localId'];
      final revisionBefore = (await coordinationA.readMetadata(
        ModelPluginSite.qoder,
      ))!.revision;

      final loginB = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final managerB = _manager(
        store: store,
        login: loginB,
        refresh: sharedRefresh,
        coordination: coordinationB,
      );
      expect(
        (await managerB.restore(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );

      final first = managerA.refresh(ModelPluginSite.qoder);
      final duplicate = managerA.refresh(ModelPluginSite.qoder);
      await started.future.timeout(const Duration(seconds: 2));
      final second = managerB.refresh(ModelPluginSite.qoder);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, 1);
      gate.complete();
      final results = await Future.wait<PluginAccountSnapshot>(
        <Future<PluginAccountSnapshot>>[first, duplicate, second],
      ).timeout(const Duration(seconds: 3));
      expect(calls, 1);
      expect(
        results.map((snapshot) => snapshot.status),
        everyElement(PluginAccountStatus.connected),
      );
      expect(results.map((snapshot) => snapshot.failure), everyElement(isNull));
      final request = sharedRefresh.requests.single;
      expect(request.deviceToken, 'device-token');
      expect(request.deviceRefresh, 'device-refresh');
      expect(request.chatToken, 'chat-token');
      expect(request.chatRefresh, 'chat-refresh');
      expect(request.toString(), 'PluginAccountRefreshRequest(redacted)');
      expect(request.toString(), isNot(contains('device-token')));
      expect(request.toString(), isNot(contains('uid-1')));

      final record = _storedRecord(store, ModelPluginSite.qoder);
      expect(record['localId'], localId);
      expect(record['uid'], 'uid-1');
      expect(record['machineId'], 'machine-1');
      expect(record['deviceToken'], 'device-2');
      expect(record['deviceRefresh'], 'refresh-2');
      expect(record['chatToken'], 'chat-2');
      expect(record['chatRefresh'], 'refresh-2');
      expect(store.writes, <String>['qoder', 'qoder']);
      final meta = await coordinationB.readMetadata(ModelPluginSite.qoder);
      expect(meta!.pendingRotation, isFalse);
      expect(meta.disconnected, isFalse);
      expect(meta.revision, isNot(revisionBefore));
      await managerA.close();
      await managerB.close();
    });

    test(
      'refresh rereads the same account after another manager rotated it',
      () async {
        final root = createRoot('reread-rotated');
        final store = _FakeSecretStore();
        final coordinationA = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final coordinationB = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final loginA = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        var calls = 0;
        final sharedRefresh = _FakeRefreshAdapter((request) async {
          calls += 1;
          return _credential(
            site: request.site,
            uid: request.uid,
            machineId: request.machineId,
            deviceToken: 'rotated-device',
            deviceRefresh: 'rotated-device-refresh',
            chatToken: 'rotated-chat',
            chatRefresh: 'rotated-chat-refresh',
          );
        });
        final managerA = _manager(
          store: store,
          login: loginA,
          refresh: sharedRefresh,
          coordination: coordinationA,
        );
        expect(
          (await managerA.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final loginB = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final managerB = _manager(
          store: store,
          login: loginB,
          refresh: sharedRefresh,
          coordination: coordinationB,
        );
        expect(
          (await managerB.restore(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final refreshedB = await managerB.refresh(ModelPluginSite.qoder);
        expect(refreshedB.status, PluginAccountStatus.connected);
        expect(refreshedB.failure, isNull);
        expect(calls, 1);
        final rawAfterB = store.values[ModelPluginSite.qoder.wireName];
        final metaAfterB = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );

        final rereadA = await managerA.refresh(ModelPluginSite.qoder);
        expect(rereadA.status, PluginAccountStatus.connected);
        expect(rereadA.failure, isNull);
        expect(calls, 1);
        expect(store.values[ModelPluginSite.qoder.wireName], rawAfterB);
        final metaAfterA = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(metaAfterA!.revision, metaAfterB!.revision);
        expect(metaAfterA.pendingRotation, isFalse);
        await managerA.close();
        await managerB.close();
      },
    );

    test(
      'refresh refuses a different local identity after an account switch',
      () async {
        final root = createRoot('identity-switch');
        final store = _FakeSecretStore();
        final coordinationA = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final coordinationB = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        var refreshCalls = 0;
        final refreshA = _FakeRefreshAdapter((request) async {
          refreshCalls += 1;
          return _credential(
            site: request.site,
            uid: request.uid,
            deviceToken: 'must-not-run',
            deviceRefresh: 'must-not-run',
            chatToken: 'must-not-run',
            chatRefresh: 'must-not-run',
          );
        });
        final managerA = _manager(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async => _credential(site: site, uid: 'uid-x'),
          ),
          refresh: refreshA,
          coordination: coordinationA,
        );
        expect(
          (await managerA.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final localIdX = _storedRecord(store, ModelPluginSite.qoder)['localId'];
        final managerB = _manager(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async => _credential(
              site: site,
              uid: 'uid-y',
              deviceToken: 'y-device',
              deviceRefresh: 'y-refresh',
              chatToken: 'y-chat',
              chatRefresh: 'y-chat-refresh',
            ),
          ),
          coordination: coordinationB,
        );
        expect(
          (await managerB.disconnect(ModelPluginSite.qoder)).status,
          PluginAccountStatus.disconnected,
        );
        expect(
          (await managerB.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final rawY = store.values[ModelPluginSite.qoder.wireName];
        final localIdY = _storedRecord(store, ModelPluginSite.qoder)['localId'];
        expect(localIdY, isNot(localIdX));
        final metaBefore = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );

        final result = await managerA.refresh(ModelPluginSite.qoder);
        expect(refreshCalls, 0);
        expect(refreshA.requests, isEmpty);
        expect(result.status, PluginAccountStatus.connected);
        expect(result.failure, PluginAccountFailure.stale);
        expect(store.values[ModelPluginSite.qoder.wireName], rawY);
        final metaAfter = await coordinationA.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(metaAfter!.revision, metaBefore!.revision);
        expect(metaAfter.pendingRotation, isFalse);
        expect(
          managerA.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.connected,
        );
        await managerA.close();
        await managerB.close();
      },
    );

    test('old window disconnect refuses a different local identity after an account switch', () async {
      final root = createRoot('identity-switch-disconnect');
      final store = _FakeSecretStore();
      final coordinationA = PluginAccountCoordination(rootDirectory: root.path);
      final coordinationB = PluginAccountCoordination(rootDirectory: root.path);
      final refreshA = _FakeRefreshAdapter((request) async {
        fail('refresh must not be invoked for a stale account switch');
      });
      final managerA = _manager(
        store: store,
        login: _FakeLoginAdapter(
          (site, _) async => _credential(site: site, uid: 'uid-x'),
        ),
        refresh: refreshA,
        coordination: coordinationA,
      );
      final xExpiry = _fixedNow
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      final yExpiry = _fixedNow
          .add(const Duration(hours: 3))
          .millisecondsSinceEpoch;
      expect(
        (await managerA.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final managerB = _manager(
        store: store,
        login: _FakeLoginAdapter(
          (site, _) async => _credential(
            site: site,
            uid: 'uid-y',
            expiresAtMillis: yExpiry,
            deviceToken: 'y-device',
            deviceRefresh: 'y-refresh',
            chatToken: 'y-chat',
            chatRefresh: 'y-chat-refresh',
          ),
        ),
        coordination: coordinationB,
      );
      expect(
        (await managerB.restore(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      expect(
        (await managerB.disconnect(ModelPluginSite.qoder)).status,
        PluginAccountStatus.disconnected,
      );
      expect(
        (await managerB.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final rawY = store.values[ModelPluginSite.qoder.wireName];
      final deletesBefore = store.deletes.length;
      final writesBefore = store.writes.length;
      final metaBefore = await coordinationA.readMetadata(
        ModelPluginSite.qoder,
      );

      final rejected = await managerA.disconnect(ModelPluginSite.qoder);
      expect(rejected.status, PluginAccountStatus.connected);
      expect(rejected.failure, PluginAccountFailure.stale);
      expect(rejected.expiresAtMillis, xExpiry);
      expect(refreshA.requests, isEmpty);
      expect(store.values[ModelPluginSite.qoder.wireName], rawY);
      expect(store.deletes.length, deletesBefore);
      expect(store.writes.length, writesBefore);
      final metaAfter = await coordinationA.readMetadata(ModelPluginSite.qoder);
      expect(metaAfter!.revision, metaBefore!.revision);
      expect(metaAfter.pendingRotation, isFalse);
      expect(metaAfter.disconnected, isFalse);
      expect(
        managerA.snapshot(ModelPluginSite.qoder).failure,
        PluginAccountFailure.stale,
      );
      expect(managerA.snapshot(ModelPluginSite.qoder).expiresAtMillis, xExpiry);

      final restored = await managerA.restore(ModelPluginSite.qoder);
      expect(restored.status, PluginAccountStatus.connected);
      expect(restored.failure, isNull);
      expect(restored.expiresAtMillis, yExpiry);
      await managerA.close();
      await managerB.close();
    });

    test('repeated refresh then disconnect refuses a different local identity after an account switch', () async {
      final root = createRoot('identity-switch-repeat');
      final store = _FakeSecretStore();
      final coordinationA = PluginAccountCoordination(rootDirectory: root.path);
      final coordinationB = PluginAccountCoordination(rootDirectory: root.path);
      var refreshCalls = 0;
      final refreshA = _FakeRefreshAdapter((request) async {
        refreshCalls += 1;
        return _credential(site: request.site);
      });
      final managerA = _manager(
        store: store,
        login: _FakeLoginAdapter(
          (site, _) async => _credential(site: site, uid: 'uid-x'),
        ),
        refresh: refreshA,
        coordination: coordinationA,
      );
      final xExpiry = _fixedNow
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      final yExpiry = _fixedNow
          .add(const Duration(hours: 3))
          .millisecondsSinceEpoch;
      expect(
        (await managerA.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final managerB = _manager(
        store: store,
        login: _FakeLoginAdapter(
          (site, _) async => _credential(
            site: site,
            uid: 'uid-y',
            expiresAtMillis: yExpiry,
            deviceToken: 'y-device',
            deviceRefresh: 'y-refresh',
            chatToken: 'y-chat',
            chatRefresh: 'y-chat-refresh',
          ),
        ),
        coordination: coordinationB,
      );
      expect(
        (await managerB.restore(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      expect(
        (await managerB.disconnect(ModelPluginSite.qoder)).status,
        PluginAccountStatus.disconnected,
      );
      expect(
        (await managerB.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final rawY = store.values[ModelPluginSite.qoder.wireName];
      final deletesBefore = store.deletes.length;
      final writesBefore = store.writes.length;
      final metaBefore = await coordinationA.readMetadata(
        ModelPluginSite.qoder,
      );

      for (var attempt = 0; attempt < 2; attempt++) {
        final stale = await managerA.refresh(ModelPluginSite.qoder);
        expect(stale.status, PluginAccountStatus.connected);
        expect(stale.failure, PluginAccountFailure.stale);
        expect(stale.expiresAtMillis, xExpiry);
        expect(refreshCalls, 0);
        expect(refreshA.requests, isEmpty);
        expect(store.values[ModelPluginSite.qoder.wireName], rawY);
        expect(store.writes.length, writesBefore);
        final meta = await coordinationA.readMetadata(ModelPluginSite.qoder);
        expect(meta!.revision, metaBefore!.revision);
        expect(meta.pendingRotation, isFalse);
        expect(meta.disconnected, isFalse);
      }

      final rejected = await managerA.disconnect(ModelPluginSite.qoder);
      expect(rejected.status, PluginAccountStatus.connected);
      expect(rejected.failure, PluginAccountFailure.stale);
      expect(refreshCalls, 0);
      expect(store.values[ModelPluginSite.qoder.wireName], rawY);
      expect(store.deletes.length, deletesBefore);
      expect(store.writes.length, writesBefore);
      final metaAfter = await coordinationA.readMetadata(ModelPluginSite.qoder);
      expect(metaAfter!.revision, metaBefore!.revision);
      expect(metaAfter.pendingRotation, isFalse);
      expect(metaAfter.disconnected, isFalse);

      final restored = await managerA.restore(ModelPluginSite.qoder);
      expect(restored.status, PluginAccountStatus.connected);
      expect(restored.failure, isNull);
      expect(restored.expiresAtMillis, yExpiry);
      await managerA.close();
      await managerB.close();
    });

    test('refresh without a restored local identity is unavailable', () async {
      final root = createRoot('no-identity');
      final store = _FakeSecretStore();
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final seedManager = _manager(
        store: store,
        login: _FakeLoginAdapter((site, _) async => _credential(site: site)),
        coordination: coordination,
      );
      expect(
        (await seedManager.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      await seedManager.close();
      final rawBefore = store.values[ModelPluginSite.qoder.wireName];
      final writesBefore = store.writes.length;
      final metaBefore = await coordination.readMetadata(ModelPluginSite.qoder);
      final refresh = _FakeRefreshAdapter(
        (request) async => _credential(site: request.site),
      );
      final manager = _manager(
        store: store,
        login: _FakeLoginAdapter((site, _) async => _credential(site: site)),
        refresh: refresh,
        coordination: PluginAccountCoordination(rootDirectory: root.path),
      );
      final refused = await manager.refresh(ModelPluginSite.qoder);
      expect(refused.status, PluginAccountStatus.disconnected);
      expect(refused.failure, PluginAccountFailure.refreshUnavailable);
      expect(refresh.requests, isEmpty);
      expect(store.writes.length, writesBefore);
      expect(store.values[ModelPluginSite.qoder.wireName], rawBefore);
      final metaAfter = await coordination.readMetadata(ModelPluginSite.qoder);
      expect(metaAfter!.revision, metaBefore!.revision);
      expect(metaAfter.pendingRotation, isFalse);

      final restored = await manager.restore(ModelPluginSite.qoder);
      expect(restored.status, PluginAccountStatus.connected);
      final refreshed = await manager.refresh(ModelPluginSite.qoder);
      expect(refreshed.status, PluginAccountStatus.connected);
      expect(refresh.requests.length, 1);
      await manager.close();
    });

    test(
      'refresh with no refresh tokens stays connected and unavailable',
      () async {
        final root = createRoot('no-refresh-token');
        final store = _FakeSecretStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final refresh = _FakeRefreshAdapter(
          (request) async => _credential(site: request.site),
        );
        final manager = _manager(
          store: store,
          login: _FakeLoginAdapter(
            (site, _) async =>
                _credential(site: site, deviceRefresh: null, chatRefresh: null),
          ),
          refresh: refresh,
          coordination: coordination,
        );
        final loggedIn = await manager.login(ModelPluginSite.qoder);
        expect(loggedIn.status, PluginAccountStatus.connected);
        final rawBefore = store.values[ModelPluginSite.qoder.wireName];
        final metaBefore = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        final result = await manager.refresh(ModelPluginSite.qoder);
        expect(result.status, PluginAccountStatus.connected);
        expect(result.failure, PluginAccountFailure.refreshUnavailable);
        expect(result.expiresAtMillis, loggedIn.expiresAtMillis);
        expect(refresh.requests, isEmpty);
        expect(store.writes, <String>['qoder']);
        expect(store.values[ModelPluginSite.qoder.wireName], rawBefore);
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
      },
    );

    test(
      'refresh reports another process rotating and rereads after it finishes',
      () async {
        final root = createRoot('external-rotation');
        final store = _FakeSecretStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final refresh = _FakeRefreshAdapter(
          (request) async => _credential(site: request.site),
        );
        final manager = _manager(
          store: store,
          login: _FakeLoginAdapter((site, _) async => _credential(site: site)),
          refresh: refresh,
          coordination: coordination,
        );
        expect(
          (await manager.restore(ModelPluginSite.qoder)).status,
          PluginAccountStatus.disconnected,
        );
        expect(
          (await manager.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        await coordination.withSiteLock(ModelPluginSite.qoder, (lock) async {
          await lock.writeMetadata(
            PluginAccountMetadata(
              revision: lock.newRevision(),
              pendingRotation: true,
              disconnected: false,
            ),
          );
        });
        final unavailable = await manager.refresh(ModelPluginSite.qoder);
        expect(unavailable.status, PluginAccountStatus.needsRelogin);
        expect(unavailable.failure, PluginAccountFailure.pendingRotation);
        expect(refresh.requests, isEmpty);
        expect(store.writes, <String>['qoder']);

        final updated = Map<String, dynamic>.from(
          _storedRecord(store, ModelPluginSite.qoder),
        );
        updated['deviceToken'] = 'external-device';
        updated['deviceRefresh'] = 'external-device-refresh';
        updated['chatToken'] = 'external-chat';
        updated['chatRefresh'] = 'external-chat-refresh';
        final updatedRaw = jsonEncode(updated);
        store.values[ModelPluginSite.qoder.wireName] = updatedRaw;
        await coordination.withSiteLock(ModelPluginSite.qoder, (lock) async {
          await lock.writeMetadata(
            PluginAccountMetadata(
              revision: lock.newRevision(),
              pendingRotation: false,
              disconnected: false,
            ),
          );
        });
        final reread = await manager.refresh(ModelPluginSite.qoder);
        expect(reread.status, PluginAccountStatus.connected);
        expect(reread.failure, isNull);
        expect(refresh.requests, isEmpty);
        expect(store.writes, <String>['qoder']);
        expect(store.values[ModelPluginSite.qoder.wireName], updatedRaw);
        final meta = await coordination.readMetadata(ModelPluginSite.qoder);
        expect(meta!.pendingRotation, isFalse);
        await manager.close();
      },
    );

    test(
      'disconnect during refresh wait does not hang and drops late result',
      () async {
        final root = createRoot('disconnect-refresh');
        final store = _FakeSecretStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final login = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final gate = Completer<PluginLoginCredential>();
        final started = Completer<void>();
        final refresh = _FakeRefreshAdapter((request) {
          if (!started.isCompleted) {
            started.complete();
          }
          return gate.future;
        });
        final manager = _manager(
          store: store,
          login: login,
          refresh: refresh,
          coordination: coordination,
        );
        expect(
          (await manager.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final refreshFuture = manager.refresh(ModelPluginSite.qoder);
        await started.future.timeout(const Duration(seconds: 2));
        final pendingMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(pendingMeta!.pendingRotation, isTrue);

        final disconnected = await manager
            .disconnect(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(disconnected.status, PluginAccountStatus.disconnected);
        expect(disconnected.failure, isNull);
        expect(store.values[ModelPluginSite.qoder.wireName], isNull);
        final clearedMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(clearedMeta!.pendingRotation, isFalse);
        expect(clearedMeta.disconnected, isFalse);

        gate.complete(
          _credential(
            site: ModelPluginSite.qoder,
            deviceToken: 'late-device',
            deviceRefresh: 'late-refresh',
            chatToken: 'late-chat',
            chatRefresh: 'late-chat-refresh',
          ),
        );
        final refreshSnapshot = await refreshFuture.timeout(
          const Duration(seconds: 2),
        );
        expect(refreshSnapshot.status, isNot(PluginAccountStatus.connected));
        expect(refreshSnapshot.failure, PluginAccountFailure.cancelled);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(store.values[ModelPluginSite.qoder.wireName], isNull);
        expect(store.writes, <String>['qoder']);
        final finalMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(finalMeta!.pendingRotation, isFalse);
        expect(finalMeta.disconnected, isFalse);
        await manager.close();
      },
    );

    test(
      'disconnect from another manager discards an in-flight refresh',
      () async {
        final root = createRoot('cross-disconnect');
        final store = _FakeSecretStore();
        final coordinationA = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final coordinationB = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final loginA = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final gate = Completer<PluginLoginCredential>();
        final started = Completer<void>();
        final refreshA = _FakeRefreshAdapter((request) {
          if (!started.isCompleted) {
            started.complete();
          }
          return gate.future;
        });
        final managerA = _manager(
          store: store,
          login: loginA,
          refresh: refreshA,
          coordination: coordinationA,
        );
        expect(
          (await managerA.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final loginB = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final managerB = _manager(
          store: store,
          login: loginB,
          coordination: coordinationB,
        );
        expect(
          (await managerB.restore(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final refreshFuture = managerA.refresh(ModelPluginSite.qoder);
        await started.future.timeout(const Duration(seconds: 2));

        final disconnected = await managerB
            .disconnect(ModelPluginSite.qoder)
            .timeout(const Duration(seconds: 2));
        expect(disconnected.status, PluginAccountStatus.disconnected);
        expect(store.values[ModelPluginSite.qoder.wireName], isNull);
        gate.complete(
          _credential(
            site: ModelPluginSite.qoder,
            deviceToken: 'late-device',
            deviceRefresh: 'late-refresh',
            chatToken: 'late-chat',
            chatRefresh: 'late-chat-refresh',
          ),
        );
        final result = await refreshFuture.timeout(const Duration(seconds: 3));
        expect(result.status, isNot(PluginAccountStatus.connected));
        expect(result.failure, PluginAccountFailure.stale);
        expect(store.values[ModelPluginSite.qoder.wireName], isNull);
        expect(store.writes, <String>['qoder']);
        final meta = await coordinationA.readMetadata(ModelPluginSite.qoder);
        expect(meta!.pendingRotation, isFalse);
        expect(meta.disconnected, isFalse);
        await managerA.close();
        await managerB.close();
      },
    );

    test('stale login cannot overwrite even with the same uid', () async {
      final root = createRoot('stale-login');
      final store = _FakeSecretStore();
      final coordinationA = PluginAccountCoordination(rootDirectory: root.path);
      final coordinationB = PluginAccountCoordination(rootDirectory: root.path);
      final gate = Completer<PluginLoginCredential>();
      final started = Completer<void>();
      final loginA = _FakeLoginAdapter((site, _) {
        if (!started.isCompleted) {
          started.complete();
        }
        return gate.future;
      });
      final managerA = _manager(
        store: store,
        login: loginA,
        coordination: coordinationA,
      );
      final staleFuture = managerA.login(ModelPluginSite.qoder);
      await started.future.timeout(const Duration(seconds: 2));

      final loginB = _FakeLoginAdapter(
        (site, _) async => _credential(
          site: site,
          uid: 'uid-1',
          deviceToken: 'winner-device',
          deviceRefresh: 'winner-device-refresh',
          chatToken: 'winner-chat',
          chatRefresh: 'winner-chat-refresh',
        ),
      );
      final managerB = _manager(
        store: store,
        login: loginB,
        coordination: coordinationB,
      );
      final winner = await managerB.login(ModelPluginSite.qoder);
      expect(winner.status, PluginAccountStatus.connected);
      final winnerRecord = _storedRecord(store, ModelPluginSite.qoder);
      final winnerRevision = (await coordinationB.readMetadata(
        ModelPluginSite.qoder,
      ))!.revision;

      gate.complete(
        _credential(
          site: ModelPluginSite.qoder,
          uid: 'uid-1',
          deviceToken: 'stale-device',
          deviceRefresh: 'stale-device-refresh',
          chatToken: 'stale-chat',
          chatRefresh: 'stale-chat-refresh',
        ),
      );
      final stale = await staleFuture.timeout(const Duration(seconds: 2));
      expect(stale.status, isNot(PluginAccountStatus.connected));
      expect(stale.failure, PluginAccountFailure.stale);
      final afterStale = _storedRecord(store, ModelPluginSite.qoder);
      expect(afterStale['localId'], winnerRecord['localId']);
      expect(afterStale['deviceToken'], 'winner-device');
      expect(afterStale['deviceRefresh'], 'winner-device-refresh');
      expect(afterStale['chatToken'], 'winner-chat');
      expect(afterStale['chatRefresh'], 'winner-chat-refresh');
      expect(store.writes, <String>['qoder']);
      expect(
        (await coordinationA.readMetadata(ModelPluginSite.qoder))!.revision,
        winnerRevision,
      );
      await managerA.close();
      await managerB.close();
    });

    test(
      'disconnect delete failure survives restart and retry clears it',
      () async {
        final root = createRoot('delete-fail');
        final store = _FakeSecretStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final login = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final manager1 = _manager(
          store: store,
          login: login,
          coordination: coordination,
        );
        expect(
          (await manager1.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final metadataBefore = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        store.failDelete = true;
        final failed = await manager1.disconnect(ModelPluginSite.qoder);
        expect(failed.status, PluginAccountStatus.cleanupFailed);
        expect(failed.failure, PluginAccountFailure.deleteFailed);
        expect(store.values[ModelPluginSite.qoder.wireName], isNotNull);
        expect(store.deletes, <String>['qoder']);
        final metadataAfterFail = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(metadataAfterFail!.disconnected, isTrue);
        expect(metadataAfterFail.pendingRotation, isFalse);
        expect(metadataAfterFail.revision, isNot(metadataBefore!.revision));
        await manager1.close();

        final login2 = _FakeLoginAdapter(
          (site, _) async => _credential(
            site: site,
            deviceToken: 'login-after-device',
            deviceRefresh: 'login-after-device-refresh',
            chatToken: 'login-after-chat',
            chatRefresh: 'login-after-chat-refresh',
          ),
        );
        final refresh2 = _FakeRefreshAdapter(
          (request) async => _credential(site: request.site),
        );
        final manager2 = _manager(
          store: store,
          login: login2,
          refresh: refresh2,
          coordination: PluginAccountCoordination(rootDirectory: root.path),
        );
        final restored = await manager2.restore(ModelPluginSite.qoder);
        expect(restored.status, PluginAccountStatus.cleanupFailed);
        expect(restored.failure, PluginAccountFailure.deleteFailed);
        expect(restored.expiresAtMillis, isNull);
        final blockedLogin = await manager2.login(ModelPluginSite.qoder);
        expect(blockedLogin.status, PluginAccountStatus.cleanupFailed);
        expect(blockedLogin.failure, PluginAccountFailure.deleteFailed);
        expect(login2.sites, isEmpty);
        final blockedRefresh = await manager2.refresh(ModelPluginSite.qoder);
        expect(blockedRefresh.status, PluginAccountStatus.cleanupFailed);
        expect(blockedRefresh.failure, PluginAccountFailure.deleteFailed);
        expect(refresh2.requests, isEmpty);

        store.failDelete = false;
        final retried = await manager2.disconnect(ModelPluginSite.qoder);
        expect(retried.status, PluginAccountStatus.disconnected);
        expect(retried.failure, isNull);
        expect(store.values[ModelPluginSite.qoder.wireName], isNull);
        expect(store.deletes, <String>['qoder', 'qoder']);
        final cleared = await coordination.readMetadata(ModelPluginSite.qoder);
        expect(cleared!.disconnected, isFalse);
        expect(cleared.pendingRotation, isFalse);
        expect(cleared.revision, isNot(metadataAfterFail.revision));

        final recovered = await manager2.login(ModelPluginSite.qoder);
        expect(recovered.status, PluginAccountStatus.connected);
        expect(login2.sites, <ModelPluginSite>[ModelPluginSite.qoder]);
        final record = _storedRecord(store, ModelPluginSite.qoder);
        expect(record['deviceToken'], 'login-after-device');
        expect(record['deviceRefresh'], 'login-after-device-refresh');
        expect(record['chatToken'], 'login-after-chat');
        expect(record['chatRefresh'], 'login-after-chat-refresh');
        final recoveredMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(recoveredMeta!.pendingRotation, isFalse);
        expect(recoveredMeta.disconnected, isFalse);
        await manager2.close();
      },
    );

    test('restart clears a disconnect flag after secret deletion', () async {
      final root = createRoot('clear-flag');
      final store = _FakeSecretStore();
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final login1 = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final manager1 = _manager(
        store: store,
        login: login1,
        coordination: coordination,
      );
      expect(
        (await manager1.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      await manager1.close();
      store.values.remove(ModelPluginSite.qoder.wireName);
      await coordination.withSiteLock(ModelPluginSite.qoder, (lock) async {
        await lock.writeMetadata(
          PluginAccountMetadata(
            revision: lock.newRevision(),
            pendingRotation: false,
            disconnected: true,
          ),
        );
      });
      final login2 = _FakeLoginAdapter(
        (site, _) async => _credential(site: site),
      );
      final manager2 = _manager(
        store: store,
        login: login2,
        coordination: PluginAccountCoordination(rootDirectory: root.path),
      );
      final restored = await manager2.restore(ModelPluginSite.qoder);
      expect(restored.status, PluginAccountStatus.disconnected);
      expect(restored.failure, isNull);
      final cleared = await coordination.readMetadata(ModelPluginSite.qoder);
      expect(cleared!.disconnected, isFalse);
      expect(cleared.pendingRotation, isFalse);
      expect(
        (await manager2.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      await manager2.close();
    });
  });

  group('refresh failure and validation', () {
    test(
      'refresh write failure stays pending across restart until new login',
      () async {
        final root = createRoot('refresh-write-fail');
        final store = _FakeSecretStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final login1 = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final refresh1 = _FakeRefreshAdapter(
          (request) async => _credential(
            site: request.site,
            uid: request.uid,
            machineId: request.machineId,
            deviceToken: 'rotated-device',
            deviceRefresh: 'rotated-device-refresh',
            chatToken: 'rotated-chat',
            chatRefresh: 'rotated-chat-refresh',
          ),
        );
        final manager1 = _manager(
          store: store,
          login: login1,
          refresh: refresh1,
          coordination: coordination,
        );
        expect(
          (await manager1.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final initialRaw = store.values[ModelPluginSite.qoder.wireName]!;
        final localId = _storedRecord(store, ModelPluginSite.qoder)['localId'];
        final revisionBefore = (await coordination.readMetadata(
          ModelPluginSite.qoder,
        ))!.revision;
        store.failWrite = true;
        final failed = await manager1.refresh(ModelPluginSite.qoder);
        expect(failed.status, PluginAccountStatus.needsRelogin);
        expect(failed.failure, PluginAccountFailure.writeFailed);
        expect(failed.expiresAtMillis, isNull);
        expect(store.values[ModelPluginSite.qoder.wireName], initialRaw);
        expect(refresh1.requests.length, 1);
        final pendingMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(pendingMeta!.pendingRotation, isTrue);
        expect(pendingMeta.disconnected, isFalse);
        expect(pendingMeta.revision, isNot(revisionBefore));
        await manager1.close();

        store.failWrite = false;
        final login2 = _FakeLoginAdapter(
          (site, _) async => _credential(
            site: site,
            deviceToken: 'login-device',
            deviceRefresh: 'login-device-refresh',
            chatToken: 'login-chat',
            chatRefresh: 'login-chat-refresh',
          ),
        );
        final refresh2 = _FakeRefreshAdapter(
          (request) async =>
              _credential(site: request.site, deviceToken: 'never-device'),
        );
        final manager2 = _manager(
          store: store,
          login: login2,
          refresh: refresh2,
          coordination: PluginAccountCoordination(rootDirectory: root.path),
        );
        final restored = await manager2.restore(ModelPluginSite.qoder);
        expect(restored.status, PluginAccountStatus.needsRelogin);
        expect(restored.failure, PluginAccountFailure.pendingRotation);
        expect(restored.expiresAtMillis, isNull);
        final blockedRefresh = await manager2.refresh(ModelPluginSite.qoder);
        expect(blockedRefresh.status, PluginAccountStatus.needsRelogin);
        expect(blockedRefresh.failure, PluginAccountFailure.pendingRotation);
        expect(refresh2.requests, isEmpty);
        expect(store.values[ModelPluginSite.qoder.wireName], initialRaw);
        expect(refresh1.requests.length, 1);

        final recovered = await manager2.login(ModelPluginSite.qoder);
        expect(recovered.status, PluginAccountStatus.connected);
        expect(login2.sites, <ModelPluginSite>[ModelPluginSite.qoder]);
        final record = _storedRecord(store, ModelPluginSite.qoder);
        expect(record['localId'], localId);
        expect(record['deviceToken'], 'login-device');
        expect(record['deviceRefresh'], 'login-device-refresh');
        expect(record['chatToken'], 'login-chat');
        expect(record['chatRefresh'], 'login-chat-refresh');
        final recoveredMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(recoveredMeta!.pendingRotation, isFalse);
        expect(recoveredMeta.disconnected, isFalse);
        expect(recoveredMeta.revision, isNot(pendingMeta.revision));
        await manager2.close();
      },
    );

    test(
      'refresh timeout persists pending state and drops late result',
      () async {
        final root = createRoot('refresh-timeout');
        final store = _FakeSecretStore();
        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final login = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final gate = Completer<PluginLoginCredential>();
        final started = Completer<void>();
        var calls = 0;
        final refresh = _FakeRefreshAdapter((request) {
          calls += 1;
          if (!started.isCompleted) {
            started.complete();
          }
          return gate.future;
        });
        final manager = _manager(
          store: store,
          login: login,
          refresh: refresh,
          coordination: coordination,
          refreshTimeout: const Duration(milliseconds: 80),
        );
        expect(
          (await manager.login(ModelPluginSite.qoder)).status,
          PluginAccountStatus.connected,
        );
        final initialRaw = store.values[ModelPluginSite.qoder.wireName]!;
        final localId = _storedRecord(store, ModelPluginSite.qoder)['localId'];
        final revisionBefore = (await coordination.readMetadata(
          ModelPluginSite.qoder,
        ))!.revision;
        final future = manager.refresh(ModelPluginSite.qoder);
        await started.future.timeout(const Duration(seconds: 2));
        final duringMeta = await coordination.readMetadata(
          ModelPluginSite.qoder,
        );
        expect(duringMeta!.pendingRotation, isTrue);
        expect(duringMeta.revision, isNot(revisionBefore));
        final snapshot = await future.timeout(const Duration(seconds: 2));
        expect(snapshot.status, PluginAccountStatus.needsRelogin);
        expect(snapshot.failure, PluginAccountFailure.timeout);
        expect(store.values[ModelPluginSite.qoder.wireName], initialRaw);
        expect(store.writes.length, 1);

        gate.complete(
          _credential(
            site: ModelPluginSite.qoder,
            deviceToken: 'late-device',
            deviceRefresh: 'late-device-refresh',
            chatToken: 'late-chat',
            chatRefresh: 'late-chat-refresh',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(store.values[ModelPluginSite.qoder.wireName], initialRaw);
        expect(store.writes.length, 1);
        expect(calls, 1);
        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.needsRelogin,
        );
        expect(
          manager.snapshot(ModelPluginSite.qoder).failure,
          PluginAccountFailure.timeout,
        );
        await manager.close();

        final login2 = _FakeLoginAdapter(
          (site, _) async => _credential(
            site: site,
            deviceToken: 'login-device',
            deviceRefresh: 'login-device-refresh',
            chatToken: 'login-chat',
            chatRefresh: 'login-chat-refresh',
          ),
        );
        final refresh2 = _FakeRefreshAdapter(
          (request) async => _credential(site: request.site),
        );
        final manager2 = _manager(
          store: store,
          login: login2,
          refresh: refresh2,
          coordination: PluginAccountCoordination(rootDirectory: root.path),
        );
        final restored = await manager2.restore(ModelPluginSite.qoder);
        expect(restored.status, PluginAccountStatus.needsRelogin);
        expect(restored.failure, PluginAccountFailure.pendingRotation);
        expect(restored.expiresAtMillis, isNull);
        final blocked = await manager2.refresh(ModelPluginSite.qoder);
        expect(blocked.failure, PluginAccountFailure.pendingRotation);
        expect(refresh2.requests, isEmpty);
        final recovered = await manager2.login(ModelPluginSite.qoder);
        expect(recovered.status, PluginAccountStatus.connected);
        final record = _storedRecord(store, ModelPluginSite.qoder);
        expect(record['localId'], localId);
        expect(record['deviceToken'], 'login-device');
        expect(record['deviceToken'], isNot('late-device'));
        await manager2.close();
      },
    );

    test('refresh drops a late result when stored tokens changed under the same pending marker', () async {
      final root = createRoot('refresh-token-version');
      final store = _FakeSecretStore();
      final coordination = PluginAccountCoordination(rootDirectory: root.path);
      final gate = Completer<PluginLoginCredential>();
      final started = Completer<void>();
      final refresh = _FakeRefreshAdapter((request) {
        if (!started.isCompleted) {
          started.complete();
        }
        return gate.future;
      });
      final manager = _manager(
        store: store,
        login: _FakeLoginAdapter((site, _) async => _credential(site: site)),
        refresh: refresh,
        coordination: coordination,
      );
      expect(
        (await manager.login(ModelPluginSite.qoder)).status,
        PluginAccountStatus.connected,
      );
      final future = manager.refresh(ModelPluginSite.qoder);
      await started.future.timeout(const Duration(seconds: 2));
      final external = Map<String, dynamic>.from(
        _storedRecord(store, ModelPluginSite.qoder),
      );
      external['deviceToken'] = 'external-device';
      external['deviceRefresh'] = 'external-device-refresh';
      external['chatToken'] = 'external-chat';
      external['chatRefresh'] = 'external-chat-refresh';
      final externalRaw = jsonEncode(external);
      store.values[ModelPluginSite.qoder.wireName] = externalRaw;

      gate.complete(
        _credential(
          site: ModelPluginSite.qoder,
          deviceToken: 'stale-rotated-device',
          deviceRefresh: 'stale-rotated-refresh',
          chatToken: 'stale-rotated-chat',
          chatRefresh: 'stale-rotated-chat-refresh',
        ),
      );
      final result = await future.timeout(const Duration(seconds: 3));
      expect(result.status, PluginAccountStatus.needsRelogin);
      expect(result.failure, PluginAccountFailure.stale);
      expect(store.writes, <String>['qoder']);
      expect(store.values[ModelPluginSite.qoder.wireName], externalRaw);
      final meta = await coordination.readMetadata(ModelPluginSite.qoder);
      expect(meta!.pendingRotation, isTrue);
      await manager.close();
    });

    test(
      'refresh reuses validation for site identity expiry and size',
      () async {
        final cases =
            <
              String,
              ({
                PluginAccountFailure failure,
                PluginLoginCredential Function(PluginAccountRefreshRequest)
                build,
              })
            >{
              'site': (
                failure: PluginAccountFailure.siteMismatch,
                build: (request) => _credential(site: ModelPluginSite.qoderCn),
              ),
              'identity': (
                failure: PluginAccountFailure.identityMismatch,
                build: (request) =>
                    _credential(site: request.site, uid: 'uid-other'),
              ),
              'expiry': (
                failure: PluginAccountFailure.sessionExpired,
                build: (request) => _credential(
                  site: request.site,
                  expiresAtMillis: _fixedNow.millisecondsSinceEpoch - 1,
                ),
              ),
              'size': (
                failure: PluginAccountFailure.invalidCredential,
                build: (request) => _credential(
                  site: request.site,
                  deviceToken: 'a' * (32 * 1024),
                  deviceRefresh: null,
                  chatToken: 'b' * (32 * 1024),
                  chatRefresh: null,
                ),
              ),
            };
        var index = 0;
        for (final entry in cases.entries) {
          index += 1;
          final root = createRoot('invalid-$index-${entry.key}');
          final store = _FakeSecretStore();
          final coordination = PluginAccountCoordination(
            rootDirectory: root.path,
          );
          final login = _FakeLoginAdapter(
            (site, _) async => _credential(site: site),
          );
          final refresh = _FakeRefreshAdapter((request) async {
            return entry.value.build(request);
          });
          final manager = _manager(
            store: store,
            login: login,
            refresh: refresh,
            coordination: coordination,
          );
          expect(
            (await manager.login(ModelPluginSite.qoder)).status,
            PluginAccountStatus.connected,
            reason: entry.key,
          );
          final oldRaw = store.values[ModelPluginSite.qoder.wireName];
          final result = await manager.refresh(ModelPluginSite.qoder);
          expect(
            result.status,
            PluginAccountStatus.needsRelogin,
            reason: entry.key,
          );
          expect(result.failure, entry.value.failure, reason: entry.key);
          expect(
            store.values[ModelPluginSite.qoder.wireName],
            oldRaw,
            reason: entry.key,
          );
          expect(store.writes.length, 1, reason: entry.key);
          expect(refresh.requests.length, 1, reason: entry.key);
          final meta = await coordination.readMetadata(ModelPluginSite.qoder);
          expect(meta!.pendingRotation, isTrue, reason: entry.key);
          expect(meta.disconnected, isFalse, reason: entry.key);
          await manager.close();
        }
      },
    );
  });

  group('cross-process lock', () {
    test('a Dart subprocess holds the site lock until released', () async {
      final root = createRoot('subprocess');
      final fixture = p.join(
        Directory.current.path,
        'test',
        'models',
        'plugins',
        'fixtures',
        'plugin_account_lock_fixture.dart',
      );
      expect(File(fixture).existsSync(), isTrue, reason: fixture);
      final child = await Process.start(_dartExecutable(), <String>[
        fixture,
        root.path,
        ModelPluginSite.qoder.wireName,
      ], workingDirectory: Directory.current.path);
      final lines = StreamIterator<String>(
        child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      final stderrFuture = child.stderr.transform(utf8.decoder).join();
      try {
        expect(
          await lines.moveNext().timeout(const Duration(seconds: 15)),
          isTrue,
        );
        expect(lines.current.trim(), 'LOCKED');

        final coordination = PluginAccountCoordination(
          rootDirectory: root.path,
        );
        final otherSite = await coordination
            .withSiteLock(ModelPluginSite.qoderCn, (lock) async => 'ok')
            .timeout(const Duration(seconds: 3));
        expect(otherSite, 'ok');

        final store = _FakeSecretStore();
        final login = _FakeLoginAdapter(
          (site, _) async => _credential(site: site),
        );
        final manager = _manager(
          store: store,
          login: login,
          coordination: PluginAccountCoordination(rootDirectory: root.path),
        );
        final loginFuture = manager.login(ModelPluginSite.qoder);
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(login.sites, isEmpty);
        expect(
          manager.snapshot(ModelPluginSite.qoder).status,
          PluginAccountStatus.authorizing,
        );

        child.stdin.writeln('release');
        await child.stdin.flush();
        expect(
          await lines.moveNext().timeout(const Duration(seconds: 15)),
          isTrue,
        );
        expect(lines.current.trim(), 'RELEASED');
        await child.stdin.close();
        final snapshot = await loginFuture.timeout(const Duration(seconds: 5));
        expect(snapshot.status, PluginAccountStatus.connected);
        expect(login.sites, <ModelPluginSite>[ModelPluginSite.qoder]);
        final exitCode = await child.exitCode.timeout(
          const Duration(seconds: 15),
        );
        final stderrText = await stderrFuture;
        expect(exitCode, 0, reason: stderrText);
        await manager.close();
      } finally {
        await lines.cancel();
        try {
          await child.stdin.close();
        } on Object {
          // Process may already be gone.
        }
      }
    });

    test(
      'lock acquisition times out without fallback and works after release',
      () async {
        final root = createRoot('subprocess-timeout');
        final fixture = p.join(
          Directory.current.path,
          'test',
          'models',
          'plugins',
          'fixtures',
          'plugin_account_lock_fixture.dart',
        );
        final child = await Process.start(_dartExecutable(), <String>[
          fixture,
          root.path,
          ModelPluginSite.qoder.wireName,
        ], workingDirectory: Directory.current.path);
        final lines = StreamIterator<String>(
          child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
        );
        final stderrFuture = child.stderr.transform(utf8.decoder).join();
        try {
          expect(
            await lines.moveNext().timeout(const Duration(seconds: 15)),
            isTrue,
          );
          expect(lines.current.trim(), 'LOCKED');
          final coordination = PluginAccountCoordination(
            rootDirectory: root.path,
            lockTimeout: const Duration(milliseconds: 120),
          );
          final stopwatch = Stopwatch()..start();
          PluginAccountCoordinationFailure? failure;
          try {
            await coordination.withSiteLock(
              ModelPluginSite.qoder,
              (lock) async => 'unexpected',
            );
          } on PluginAccountCoordinationException catch (error) {
            failure = error.failure;
          }
          stopwatch.stop();
          expect(failure, PluginAccountCoordinationFailure.lockFailed);
          expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));

          child.stdin.writeln('release');
          await child.stdin.flush();
          expect(
            await lines.moveNext().timeout(const Duration(seconds: 15)),
            isTrue,
          );
          expect(lines.current.trim(), 'RELEASED');
          await child.stdin.close();
          expect(
            await child.exitCode.timeout(const Duration(seconds: 15)),
            0,
            reason: await stderrFuture,
          );
          final result = await coordination
              .withSiteLock(ModelPluginSite.qoder, (lock) async => 'ok')
              .timeout(const Duration(seconds: 2));
          expect(result, 'ok');
        } finally {
          await lines.cancel();
          try {
            await child.stdin.close();
          } on Object {
            // Process may already be gone.
          }
        }
      },
    );
  });
}
