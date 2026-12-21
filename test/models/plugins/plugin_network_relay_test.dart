import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/plugins/plugin_network_gate.dart';
import 'package:baocode/models/plugins/plugin_packages.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _first = '模拟首段';
const _tail = '，模拟结束。';
const _uid = 'synthetic-relay-user';
const _modelName = 'First Turn Fixture';
const _limit = Duration(seconds: 20);
const _versions = ['0.2.108', '0.2.109'];
const _hostPlaceholder = '__BUNDLED_HOST__';
const _catalogPath = '/algo/api/v2/model/list';
const _catalogQuery = 'Encode=1';
const _chatPath = '/algo/api/v2/service/pro/sse/agent_chat_generation';
const _chatQuery = 'FetchKeys=llm_model_result&AgentId=agent_common&Encode=1';

class _TrustFixtureCA extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(
        SecurityContext()
          ..setTrustedCertificates('test/network/fixtures/ca.pem'),
      );
}

class _Launcher implements ModelPluginLauncher {
  Process? child;

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    if (child != null) throw StateError('Unexpected second launch');
    final process = await LinuxPluginSandbox().start(
      runtime: NodeRuntimeFound(
        source: NodeRuntimeSource.custom,
        executable: spec.nodeExecutable,
        version: '24.24.0',
      ),
      hostPath: spec.hostScriptPath,
      packageDir: spec.packageDirectory,
      version: spec.packageVersion,
      site: spec.site.wireName,
    );
    child = process;
    return ModelPluginProcess.fromProcess(process);
  }
}

class _LaunchProbe implements ModelPluginLauncher {
  int launches = 0;

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    launches++;
    throw StateError('Unexpected launch');
  }
}

class _Seen {
  _Seen(HttpRequest request, this.body)
    : method = request.method,
      path = request.uri.path,
      query = request.uri.query {
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(',');
    });
  }

  final String method;
  final String path;
  final String query;
  final List<int> body;
  final Map<String, String> headers = <String, String>{};

  String? header(String name) => headers[name.toLowerCase()];
}

class _ScriptedServer {
  late HttpServer server;
  late String model;
  String chatMode = 'ok';
  final List<_Seen> requests = <_Seen>[];
  int catalogGets = 0;
  int chatPosts = 0;
  int unexpected = 0;

  Future<void> start() async {
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain('test/network/fixtures/server.pem')
        ..usePrivateKey('test/network/fixtures/server.key'),
    );
    server.listen((request) async {
      try {
        final bytes = <int>[];
        await for (final chunk in request) {
          bytes.addAll(chunk);
        }
        final seen = _Seen(request, bytes);
        requests.add(seen);
        if (request.method == 'GET' &&
            request.uri.path == _catalogPath &&
            request.uri.query == _catalogQuery) {
          catalogGets++;
          await _replyJson(
            request,
            jsonEncode({
              'app': [
                {
                  'key': model,
                  'display_name': _modelName,
                  'enable': true,
                  'max_input_tokens': 65536,
                },
              ],
              'chat': <Object>[],
            }),
          );
          return;
        }
        if (request.method == 'POST' &&
            request.uri.path == _chatPath &&
            request.uri.query == _chatQuery) {
          chatPosts++;
          switch (chatMode) {
            case 'ok':
              request.response.headers.contentType = ContentType(
                'text',
                'event-stream',
                charset: 'utf-8',
              );
              request.response.write(_sse());
              await request.response.close();
            case '401':
              request.response.statusCode = HttpStatus.unauthorized;
              await _replyJson(
                request,
                '{"code":"105","message":"Login expired"}',
              );
            case '145':
              request.response.statusCode = HttpStatus.forbidden;
              await _replyJson(
                request,
                '{"code":"145","message":"Free usage limit reached for this model"}',
              );
            case '146':
              request.response.statusCode = HttpStatus.forbidden;
              await _replyJson(
                request,
                '{"code":"146","message":"Daily free usage limit reached for this model"}',
              );
            case '10605':
              request.response.statusCode = HttpStatus.forbidden;
              await _replyJson(
                request,
                jsonEncode({
                  'code': '10605',
                  'message': 'Qoder queued the request',
                  'queue': {
                    'isQueued': true,
                    'serviceAvailable': true,
                    'retryAfterSeconds': 1,
                    'queueCount': 1,
                    'modelKey': model,
                    'queueType': 'free',
                  },
                }),
              );
            default:
              throw StateError('Unknown chat mode');
          }
          return;
        }
        unexpected++;
        request.response.statusCode = HttpStatus.notFound;
        await _replyJson(request, '{}');
      } on Object {
        // The host may abort a response.
      }
    });
  }

  Future<void> _replyJson(HttpRequest request, String body) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(body);
    await request.response.close();
  }

  String _sse() {
    String event(String content, String? finish) =>
        'data: ${jsonEncode({
          'statusCodeValue': 200,
          'body': jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': content},
                'finish_reason': finish,
              },
            ],
          }),
        })}\n\n';
    final firstEvent = event(_first, null);
    final tailEvent = event(_tail, 'stop');
    return '$firstEvent$tailEvent'
        'data: ${jsonEncode({'statusCodeValue': 200, 'body': '[DONE]'})}\n\n';
  }

  Future<void> close() async {
    await server.close(force: true);
  }
}

Map<String, Object?> _chatBody(String model) => {
  'model': model,
  'stream': true,
  'messages': [
    {'role': 'user', 'content': '你好'},
  ],
};

Future<String> _collect(Stream<List<int>> stream) async {
  final bytes = <int>[];
  await for (final chunk in stream) {
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes, allowMalformed: true);
}

Future<ModelPluginException> _chatError(
  ModelPluginHost host,
  String model,
  PluginNetworkGrant grant,
) async {
  try {
    await _collect(host.chat(_chatBody(model), grant: grant));
    fail('Expected the plugin chat to fail');
  } on ModelPluginException catch (error) {
    return error;
  }
}

File _writeRelayHost() {
  final hostBytes = File(p.absolute('assets/model_plugins/host.mjs'))
      .readAsBytesSync();
  final template = File(
    p.absolute('test/models/plugins/fixtures/relay-turn.mjs'),
  ).readAsStringSync();
  if (_hostPlaceholder.allMatches(template).length != 1) {
    fail('The relay fixture must contain one $_hostPlaceholder.');
  }
  final hostUrl = 'data:text/javascript;base64,${base64Encode(hostBytes)}';
  final directory = Directory.systemTemp.createTempSync('relay-turn-host-');
  final file = File(p.join(directory.path, 'host.mjs'));
  file.writeAsStringSync(template.replaceFirst(_hostPlaceholder, hostUrl));
  return file;
}

void _verifyApprovedPackage(String packagesRoot, String version) {
  final release = PluginPackageCatalog.builtIn.release(version);
  if (release == null) {
    fail('Approved package release $version is missing from the catalog.');
  }
  final packageDirectory = p.join(p.absolute(packagesRoot), version);
  final directoryType = FileSystemEntity.typeSync(
    packageDirectory,
    followLinks: false,
  );
  if (directoryType != FileSystemEntityType.directory) {
    fail('Approved package directory is missing: $packageDirectory');
  }
  for (final name in pluginPackageFileNames) {
    final filePath = p.join(packageDirectory, name);
    final fileType = FileSystemEntity.typeSync(filePath, followLinks: false);
    if (fileType != FileSystemEntityType.file) {
      fail('Approved package file is missing: $version/$name');
    }
    final file = File(filePath);
    if (file.lengthSync() > maxPluginPackageFileBytes) {
      fail('Approved package file is too large: $version/$name');
    }
    final digest = sha256.convert(file.readAsBytesSync()).toString();
    final expected = release.sha256For(name);
    if (expected == null || digest != expected) {
      fail('Approved package file digest mismatch: $version/$name');
    }
  }
}

String? _skipReason(String? node, String? packagesRoot) {
  if (!Platform.isLinux) return 'Requires Linux with bubblewrap.';
  if (node == null || node.isEmpty) {
    return 'Set BAOCODE_TEST_NODE to a verified Node executable.';
  }
  if (!File('/usr/bin/bwrap').existsSync()) {
    return 'Requires bubblewrap at /usr/bin/bwrap.';
  }
  if (packagesRoot == null || packagesRoot.isEmpty) {
    return 'Set BAOCODE_TEST_QODER_PACKAGES to the approved package root.';
  }
  return null;
}

Future<void> _runRelayScenario(
  String version,
  ModelPluginSite site, {
  required String node,
  required String packagesRoot,
}) async {
  final server = _ScriptedServer();
  addTearDown(server.close);
  await server.start();
  final model = 'first-turn-${site.wireName}-model';
  server.model = model;
  final hostFile = _writeRelayHost();
  addTearDown(() async {
    final directory = hostFile.parent;
    if (!directory.existsSync()) return;
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup.
    }
  });
  final originalOverrides = HttpOverrides.current;
  HttpOverrides.global = _TrustFixtureCA();
  addTearDown(() => HttpOverrides.global = originalOverrides);
  final gate = PluginNetworkGate.loopback(
    Uri.parse('https://127.0.0.1:${server.server.port}'),
    site: site,
    uid: _uid,
  );
  final launcher = _Launcher();
  final host = ModelPluginHost(
    nodeExecutable: node,
    hostScriptPath: hostFile.path,
    packageDirectory: p.join(p.absolute(packagesRoot), version),
    packageVersion: version,
    site: site,
    accountId: 'synthetic-relay-account',
    network: gate,
    launcher: launcher,
  );
  addTearDown(() async {
    await host.close().timeout(_limit);
    final child = launcher.child;
    if (child != null) {
      await child.exitCode.timeout(_limit);
    }
  });

  // Catalog: one grant, exactly one GET on the relay.
  final catalogGrant = gate.issue(PluginNetworkOperation.catalog);
  final entries =
      (await host.listModels(grant: catalogGrant).timeout(_limit) as List)
          .cast<Map>();
  expect(entries, [
    {'id': model, 'name': _modelName},
  ]);
  expect(server.catalogGets, 1);
  expect(server.chatPosts, 0);
  expect(server.unexpected, 0);
  final catalogSeen = server.requests.single;
  expect(catalogSeen.path, _catalogPath);
  expect(catalogSeen.query, _catalogQuery);
  expect(catalogSeen.header('cosy-user'), _uid);
  expect(catalogSeen.header('cosy-data-policy'), 'disagree');
  expect(gate.isViolated(catalogGrant.operationId), isFalse);

  // Chat: one grant, one POST, both Chinese stream segments arrive.
  var baselinePosts = server.chatPosts;
  final chatGrant = gate.issue(PluginNetworkOperation.chat, model: model);
  final output = await _collect(host.chat(_chatBody(model), grant: chatGrant))
      .timeout(_limit);
  expect(output, contains(_first));
  expect(output, contains(_tail));
  expect(output, isNot(contains('unsupported')));
  expect(server.chatPosts, baselinePosts + 1);
  expect(server.unexpected, 0);
  final chatSeen = server.requests.last;
  expect(chatSeen.method, 'POST');
  expect(chatSeen.path, _chatPath);
  expect(chatSeen.query, _chatQuery);
  expect(chatSeen.body, isNotEmpty);
  expect(chatSeen.header('x-model-key'), model);
  expect(chatSeen.header('cosy-user'), _uid);
  expect(chatSeen.header('cosy-paid-confirmed'), isNull);

  // 401 renewal/resend: the refresh request is blocked before any socket.
  server.chatMode = '401';
  baselinePosts = server.chatPosts;
  final lapsedGrant = gate.issue(PluginNetworkOperation.chat, model: model);
  final lapsed = await _chatError(host, model, lapsedGrant);
  expect(lapsed.failure, ModelPluginFailure.requestFailed);
  expect(lapsed.code, 'upstream_error');
  expect(server.chatPosts, baselinePosts + 1);
  expect(server.unexpected, 0);
  expect(gate.isViolated(lapsedGrant.operationId), isTrue);

  for (final code in ['145', '146']) {
    server.chatMode = code;
    baselinePosts = server.chatPosts;
    final paidGrant = gate.issue(PluginNetworkOperation.chat, model: model);
    final paid = await _chatError(host, model, paidGrant);
    expect(paid.failure, ModelPluginFailure.requestFailed);
    expect(paid.code, 'upstream_error');
    expect(server.chatPosts, baselinePosts + 1);
    expect(server.unexpected, 0);
    final seen = server.requests.last;
    expect(seen.header('cosy-paid-confirmed'), isNull);
    expect(gate.isViolated(paidGrant.operationId), isTrue);
  }

  // Unregistered model: blocked before any catalog or chat request leaves.
  final requestsBefore = server.requests.length;
  final unregisteredGrant = gate.issue(
    PluginNetworkOperation.chat,
    model: 'unregistered-model',
  );
  final unregistered = await _chatError(
    host,
    'unregistered-model',
    unregisteredGrant,
  );
  expect(unregistered.failure, ModelPluginFailure.requestFailed);
  expect(unregistered.code, 'invalid_request');
  expect(server.requests, hasLength(requestsBefore));

  // Account rotation revokes old grants; the old ticket reaches no server.
  final oldGrant = gate.issue(PluginNetworkOperation.catalog);
  gate.revoke();
  final requestsBeforeRevoke = server.requests.length;
  try {
    await host.listModels(grant: oldGrant).timeout(_limit);
    fail('Expected the revoked catalog grant to fail');
  } on ModelPluginException catch (error) {
    expect(error.failure, ModelPluginFailure.requestFailed);
    expect(error.code, 'upstream_error');
  }
  expect(gate.isViolated(oldGrant.operationId), isTrue);
  expect(server.requests, hasLength(requestsBeforeRevoke));

  // A new generation can still synchronize, proving the old grant alone was
  // rejected and not the host or account.
  final resyncGrant = gate.issue(PluginNetworkOperation.catalog);
  final resynced =
      (await host.listModels(grant: resyncGrant).timeout(_limit) as List)
          .cast<Map>();
  expect(resynced, [
    {'id': model, 'name': _modelName},
  ]);
  expect(server.catalogGets, 2);

  // A grant issued for the other site is rejected before the host starts.
  final otherSite = site == ModelPluginSite.qoder
      ? ModelPluginSite.qoderCn
      : ModelPluginSite.qoder;
  final otherGate = PluginNetworkGate.loopback(
    Uri.parse('https://127.0.0.1:${server.server.port}'),
    site: otherSite,
    uid: _uid,
  );
  final otherGrant = otherGate.issue(PluginNetworkOperation.catalog);
  final requestsBeforeOther = server.requests.length;
  try {
    await host.listModels(grant: otherGrant).timeout(_limit);
    fail('Expected the other-site catalog grant to fail');
  } on ModelPluginException catch (error) {
    expect(error.failure, ModelPluginFailure.invalidConfiguration);
  }
  expect(server.requests, hasLength(requestsBeforeOther));

  // 10605 queue: the plugin holds a 200 SSE comment, and its queue status
  // poll is a second request on the same single-use chat grant, so it is
  // rejected before any server call and no chat resend occurs.
  server.chatMode = '10605';
  baselinePosts = server.chatPosts;
  final queuedGrant = gate.issue(PluginNetworkOperation.chat, model: model);
  final chunks = <int>[];
  final firstData = Completer<void>();
  final lateErrors = <Object>[];
  late StreamSubscription<List<int>>? subscription;
  try {
    subscription = host
        .chat(_chatBody(model), grant: queuedGrant)
        .listen(
          (data) {
            chunks.addAll(data);
            if (!firstData.isCompleted) firstData.complete();
          },
          onError: (Object error) {
            if (!firstData.isCompleted) {
              firstData.completeError(error);
            } else {
              lateErrors.add(error);
            }
          },
          onDone: () {
            if (!firstData.isCompleted) firstData.complete();
          },
        );
    await firstData.future.timeout(_limit);
    final heldText = utf8.decode(chunks, allowMalformed: true);
    expect(heldText, startsWith(':'));
    final watch = Stopwatch()..start();
    while (!gate.isViolated(queuedGrant.operationId)) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        fail('The queue status poll was not blocked.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(server.chatPosts, baselinePosts + 1);
    expect(server.unexpected, 0);
    expect(server.requests.last.header('cosy-paid-confirmed'), isNull);
    await subscription.cancel().timeout(_limit);
    subscription = null;
  } finally {
    if (subscription != null) {
      await subscription.cancel().timeout(_limit);
    }
  }
  expect(lateErrors, isEmpty);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('chat grant model mismatch fails before launch', () async {
    final gate = PluginNetworkGate.loopback(
      Uri.parse('https://127.0.0.1:1'),
      site: ModelPluginSite.qoder,
      uid: _uid,
    );
    final launcher = _LaunchProbe();
    final host = ModelPluginHost(
      nodeExecutable: p.absolute('unused-node'),
      hostScriptPath: p.absolute('assets/model_plugins/host.mjs'),
      packageDirectory: p.absolute('assets/model_plugins'),
      packageVersion: '0.2.109',
      site: ModelPluginSite.qoder,
      network: gate,
      launcher: launcher,
    );
    addTearDown(host.close);
    final grant = gate.issue(
      PluginNetworkOperation.chat,
      model: 'granted-model',
    );
    final error = await _chatError(host, 'other-model', grant);
    expect(error.failure, ModelPluginFailure.invalidConfiguration);
    expect(error.code, isNull);
    expect(launcher.launches, 0);
    expect(gate.isViolated(grant.operationId), isFalse);
  });
  final node = Platform.environment['BAOCODE_TEST_NODE'];
  final packagesRoot = Platform.environment['BAOCODE_TEST_QODER_PACKAGES'];
  final skip = _skipReason(node, packagesRoot);
  for (final version in _versions) {
    for (final site in ModelPluginSite.values) {
      test(
        '${site.wireName} $version: relay enforces catalog, chat, payment, '
        'queue and account boundaries',
        () async {
          _verifyApprovedPackage(packagesRoot!, version);
          await _runRelayScenario(
            version,
            site,
            node: node!,
            packagesRoot: packagesRoot,
          );
        },
        skip: skip,
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }
  }
}
