import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_catalog.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/plugins/qoder_login_http.dart';
import 'package:baocode/models/plugins/qoder_pat_bridge.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _site = ModelPluginSite.qoder;
const _pat = 'pt-international-local-only';
const _session = 'synthetic-session-1';
const _transaction = '0123456789abcdef0123456789abcdef';
const _exchange = '/api/v1/jobToken/exchange';
const _identity = '/api/v1/userinfo';

class _TrustFixtureCA extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(
        SecurityContext()
          ..setTrustedCertificates('test/network/fixtures/ca.pem'),
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final node = Platform.environment['BAOCODE_TEST_NODE'];
  final packages = Platform.environment['BAOCODE_TEST_QODER_PACKAGES'];
  final supported =
      Platform.isLinux &&
      node != null &&
      packages != null &&
      File('/usr/bin/bwrap').existsSync();
  final skip = supported
      ? false
      : 'Requires pinned Node, bubblewrap and BAOCODE_TEST_QODER_PACKAGES';
  final runtime = NodeRuntimeFound(
    source: NodeRuntimeSource.custom,
    executable: node ?? '/unavailable',
    version: '24.24.0',
  );
  final release = PluginPackageCatalog.builtIn.release('0.2.109')!;
  test('production login is denied before starting the runtime', () async {
    final bridge = QoderPatBridge(
      release: release,
      runtime: runtime,
      packageDirectory: '/unavailable',
    );
    await expectLater(
      bridge.exchange(
        pat: _pat,
        transactionId: _transaction,
        cancelled: Completer<void>().future,
      ),
      throwsA(
        isA<PluginDesktopLoginException>().having(
          (e) => e.failure,
          'failure',
          PluginDesktopLoginFailure.notApproved,
        ),
      ),
    );
  });

  group(
    'international PAT via isolated public plugin and real loopback HTTP',
    () {
      late HttpServer server;
      late QoderPatBridge bridge;
      final requests = <String>[];
      final expires = DateTime.now()
          .add(const Duration(hours: 4))
          .millisecondsSinceEpoch;
      late Map<String, Object> session;
      late Map<String, Object> identity;
      late Completer<void> received;
      Completer<void>? holdExchange;
      setUp(() async {
        HttpOverrides.global = null;
        requests.clear();
        received = Completer<void>();
        holdExchange = null;
        session = {
          'token': _session,
          'refresh_token': 'synthetic-refresh',
          'expires_at': expires,
        };
        identity = {
          'id': 'international-user',
          'email': 'unnecessary@example.invalid',
        };
        server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          SecurityContext()
            ..useCertificateChain('test/network/fixtures/server.pem')
            ..usePrivateKey('test/network/fixtures/server.key'),
        );
        HttpOverrides.global = _TrustFixtureCA();
        bridge = QoderPatBridge.forTesting(
          release: release,
          runtime: runtime,
          packageDirectory: p.join(packages!, release.version),
          http: QoderLoginHttp.loopback(
            Uri.parse('https://127.0.0.1:${server.port}'),
          ),
        );
        server.listen((req) async {
          requests.add('${req.method} ${req.uri}');
          final data = await utf8.decoder.bind(req).join();
          final response = req.response;
          response.headers.contentType = ContentType.json;
          expect(req.headers.value('cookie'), isNull);
          if (req.uri.path == _exchange) {
            expect(req.headers.value('authorization'), isNull);
            expect(jsonDecode(data), {'personal_token': _pat});
            response.cookies.add(Cookie('must-not-follow', 'test'));
            if (!received.isCompleted) received.complete();
            await holdExchange?.future;
            response.write(jsonEncode(session));
          } else {
            expect(req.headers.value('authorization'), 'Bearer $_session');
            expect(data, isEmpty);
            response.write(jsonEncode(identity));
          }
          await response.close().catchError((Object _) {});
        });
      });
      tearDown(() async {
        if (holdExchange != null && !holdExchange!.isCompleted) {
          holdExchange!.complete();
        }
        HttpOverrides.global = null;
        await server.close(force: true);
      });
      PluginAccountManager open(MemorySecretStore store) =>
          PluginAccountManager.uncoordinated(
            secretStore: store,
            loginAdapter: PluginDesktopLoginAdapter.qoderPatForTesting(
              confirmPatUser: (site, _) async => site == _site,
              isSecureStorageAvailable: () async => true,
              prompt: (_) async => _pat,
              exchange: bridge.exchange,
            ),
          );
      test('one exchange and one identity lookup, no PAT saved, restore without replay', () async {
        final store = MemorySecretStore();
        final manager = open(store);
        addTearDown(manager.close);
        final snapshot = await manager.login(_site);
        expect(requests, ['POST $_exchange', 'GET $_identity']);
        expect(snapshot.failure, isNull);
        expect(snapshot.status, PluginAccountStatus.connected);
        expect(snapshot.modelsSynced, isFalse);
        final saved = (await store.read('qoder'))!;
        expect(saved, isNot(contains(_pat)));
        expect(saved, isNot(contains('unnecessary')));
        final record = jsonDecode(saved) as Map;
        expect(record['chatToken'], _session);
        expect(record['chatRefresh'], 'synthetic-refresh');
        expect(record['uid'], 'international-user');
        expect(record['patAuth'], true);
        expect(record['machineId'], hasLength(36));
        expect(await store.read('qoder-cn'), isNull);
        await manager.close();
        final reopened = open(store);
        addTearDown(reopened.close);
        expect(
          (await reopened.restore(_site)).status,
          PluginAccountStatus.connected,
        );
        await reopened.disconnect(_site);
        expect(await store.read('qoder'), isNull);
        expect(requests, hasLength(2));
      });
      test(
        'untrusted TLS certificate stops login before the HTTP body',
        () async {
          HttpOverrides.global = null;
          final store = MemorySecretStore();
          final manager = open(store);
          addTearDown(manager.close);
          expect(
            (await manager.login(_site)).failure,
            PluginAccountFailure.authFailed,
          );
          expect(requests, isEmpty);
          expect(await store.read('qoder'), isNull);
        },
      );
      test('a different package version cannot initiate exchange', () async {
        final mismatch = QoderPatBridge.forTesting(
          release: PluginPackageCatalog.builtIn.release('0.2.108')!,
          runtime: runtime,
          packageDirectory: bridge.packageDirectory,
          http: QoderLoginHttp.loopback(
            Uri.parse('https://127.0.0.1:${server.port}'),
          ),
        );
        await expectLater(
          mismatch.exchange(
            pat: _pat,
            transactionId: _transaction,
            cancelled: Completer<void>().future,
          ),
          throwsA(isA<PluginDesktopLoginException>()),
        );
        expect(requests, isEmpty);
      });
      test('expired exchange cannot start identity lookup', () async {
        session['expires_at'] = DateTime.now()
            .subtract(const Duration(minutes: 1))
            .millisecondsSinceEpoch;
        final manager = open(MemorySecretStore());
        addTearDown(manager.close);
        expect(
          (await manager.login(_site)).failure,
          PluginAccountFailure.authFailed,
        );
        expect(requests, ['POST $_exchange']);
      });
      test('a PAT echoed as a token is never forwarded', () async {
        session['token'] = _pat;
        final store = MemorySecretStore();
        final manager = open(store);
        addTearDown(manager.close);
        expect(
          (await manager.login(_site)).failure,
          PluginAccountFailure.authFailed,
        );
        expect(requests, ['POST $_exchange']);
        expect(await store.read('qoder'), isNull);
      });
      test(
        'a missing account id fails without disclosing a response body',
        () async {
          identity = {'message': 'private error $_pat'};
          await expectLater(
            bridge.exchange(
              pat: _pat,
              transactionId: _transaction,
              cancelled: Completer<void>().future,
            ),
            throwsA(
              isA<PluginDesktopLoginException>()
                  .having(
                    (e) => e.failure,
                    'failure',
                    PluginDesktopLoginFailure.operationFailed,
                  )
                  .having((e) => e.toString(), 'error', isNot(contains(_pat))),
            ),
          );
          expect(requests, ['POST $_exchange', 'GET $_identity']);
        },
      );
      test(
        'cancelling during exchange prevents identity lookup and writeback',
        () async {
          final store = MemorySecretStore();
          final manager = open(store);
          addTearDown(manager.close);
          holdExchange = Completer<void>();
          final done = manager.login(_site);
          await received.future.timeout(const Duration(seconds: 10));
          await manager.cancel(_site);
          holdExchange!.complete();
          expect((await done).failure, PluginAccountFailure.cancelled);
          await manager.close();
          expect(requests, ['POST $_exchange']);
          expect(await store.read('qoder'), isNull);
        },
      );
    },
    skip: skip,
  );
}
