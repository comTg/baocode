import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final PluginOfflinePackage _defaultPackage = PluginOfflinePackage(
  name: modelPluginPackageName,
  version: '0.2.109',
  digest: '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
);

const _defaultSession = PluginOfflineSyntheticSession(
  uid: 'fixture-user-1',
  expiresAtMillis: 1234567890,
  syntheticToken: 'synthetic-token-1',
);

const _defaultIdentity = PluginOfflineIdentity(
  uid: 'fixture-user-1',
  label: 'Fixture 用户',
);

const _defaultCatalog = PluginOfflineCatalog(
  models: <PluginOfflineCatalogModel>[
    PluginOfflineCatalogModel(id: 'fixture-model-1', name: 'Fixture 模型一'),
    PluginOfflineCatalogModel(id: 'fixture-model-2', name: 'Fixture 模型二'),
  ],
);

const Set<String> _authHelloKeys = {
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
  'maxFrameBytes',
  'maxPolls',
  'pollIntervalMillis',
};

const Set<String> _catalogHelloKeys = {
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
  'maxFrameBytes',
};

const Set<String> _patHelloKeys = {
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
  'maxFrameBytes',
};

Map<String, Object?> _sessionData([
  PluginOfflineSyntheticSession session = _defaultSession,
]) => <String, Object?>{
  'uid': session.uid,
  'expiresAtMillis': session.expiresAtMillis,
  'syntheticToken': session.syntheticToken,
};

Map<String, Object?> _identityData([
  PluginOfflineIdentity identity = _defaultIdentity,
]) => <String, Object?>{'uid': identity.uid, 'label': identity.label};

Map<String, Object?> _catalogData([
  PluginOfflineCatalog catalog = _defaultCatalog,
]) => <String, Object?>{
  'models': <Object?>[
    for (final model in catalog.models)
      <String, Object?>{'id': model.id, 'name': model.name},
  ],
};

class _FakeProcess implements ModelPluginProcess {
  _FakeProcess() {
    _stdout = StreamController<List<int>>(
      onCancel: () => stdoutCancelled = true,
    );
    _stderr = StreamController<List<int>>(
      onCancel: () => stderrCancelled = true,
    );
  }

  late final StreamController<List<int>> _stdout;
  late final StreamController<List<int>> _stderr;
  final Completer<int> _exit = Completer<int>();
  final List<int> _input = <int>[];
  final List<Map<String, Object?>> frames = <Map<String, Object?>>[];
  final List<List<int>> writes = <List<int>>[];
  bool Function(Map<String, Object?> frame)? hangWrite;
  bool hangCloseInput = false;
  bool delayKill = false;
  bool throwOnStdout = false;
  bool throwOnStderr = false;
  bool throwOnExitCode = false;
  bool stdoutCancelled = false;
  bool stderrCancelled = false;
  bool killCalled = false;
  bool inputClosed = false;
  int killCalls = 0;
  int closeInputCalls = 0;
  int stderrBytes = 0;

  @override
  Stream<List<int>> get stdout {
    if (throwOnStdout) {
      throw StateError('SECRET stdout initialization failure');
    }
    return _stdout.stream;
  }

  @override
  Stream<List<int>> get stderr {
    if (throwOnStderr) {
      throw StateError('SECRET stderr initialization failure');
    }
    return _stderr.stream;
  }

  @override
  Future<void> write(List<int> bytes) async {
    writes.add(List<int>.of(bytes));
    for (final byte in bytes) {
      if (byte == 0x0a) {
        final line = utf8.decode(_input);
        _input.clear();
        if (line.trim().isEmpty) continue;
        final frame = (jsonDecode(line) as Map).cast<String, Object?>();
        if (hangWrite?.call(frame) ?? false) {
          return Completer<void>().future;
        }
        frames.add(frame);
      } else {
        _input.add(byte);
      }
    }
  }

  @override
  Future<void> closeInput() async {
    closeInputCalls++;
    if (hangCloseInput) return Completer<void>().future;
    if (inputClosed) return;
    inputClosed = true;
    if (!_exit.isCompleted) _exit.complete(0);
  }

  @override
  Future<int> get exitCode {
    if (throwOnExitCode) {
      throw StateError('SECRET exitCode initialization failure');
    }
    return _exit.future;
  }

  @override
  void kill() {
    killCalls++;
    killCalled = true;
    if (!delayKill && !_exit.isCompleted) _exit.complete(-9);
  }

  void send(Map<String, Object?> frame) {
    if (_stdout.isClosed) return;
    _stdout.add(utf8.encode('${jsonEncode(frame)}\n'));
  }

  void sendRaw(List<int> bytes) {
    if (_stdout.isClosed) return;
    _stdout.add(bytes);
  }

  void sendStderr(String text) {
    if (_stderr.isClosed) return;
    final bytes = utf8.encode(text);
    stderrBytes += bytes.length;
    _stderr.add(bytes);
  }

  void crash([int code = 2]) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  Future<void> dispose() async {
    if (!_stdout.isClosed) unawaited(_stdout.close());
    if (!_stderr.isClosed) unawaited(_stderr.close());
  }
}

class _FakeResponder implements PluginOfflineResponder {
  _FakeResponder({
    FutureOr<PluginOfflinePollStatus> Function(int pollIndex)? poll,
    FutureOr<PluginOfflineSyntheticSession> Function()? exchange,
    FutureOr<PluginOfflineIdentity> Function()? identity,
    FutureOr<PluginOfflineCatalog> Function()? catalog,
  }) : pollHandler = poll ?? ((_) => PluginOfflinePollStatus.approved),
       exchangeHandler = exchange ?? (() => _defaultSession),
       identityHandler = identity ?? (() => _defaultIdentity),
       catalogHandler = catalog ?? (() => _defaultCatalog);

  final FutureOr<PluginOfflinePollStatus> Function(int pollIndex) pollHandler;
  final FutureOr<PluginOfflineSyntheticSession> Function() exchangeHandler;
  final FutureOr<PluginOfflineIdentity> Function() identityHandler;
  final FutureOr<PluginOfflineCatalog> Function() catalogHandler;

  final List<String> calls = <String>[];
  final List<ModelPluginSite> sites = <ModelPluginSite>[];
  final List<String> operationIds = <String>[];
  final List<String> generations = <String>[];
  final List<int> pollIndexes = <int>[];

  void _record(
    String call,
    ModelPluginSite site,
    String operationId,
    String generation,
  ) {
    calls.add(call);
    sites.add(site);
    operationIds.add(operationId);
    generations.add(generation);
  }

  @override
  FutureOr<PluginOfflinePollStatus> poll({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
    required int pollIndex,
  }) {
    _record('poll', site, operationId, generation);
    pollIndexes.add(pollIndex);
    return pollHandler(pollIndex);
  }

  @override
  FutureOr<PluginOfflineSyntheticSession> exchange({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  }) {
    _record('exchange', site, operationId, generation);
    return exchangeHandler();
  }

  @override
  FutureOr<PluginOfflineIdentity> identity({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  }) {
    _record('identity', site, operationId, generation);
    return identityHandler();
  }

  @override
  FutureOr<PluginOfflineCatalog> catalog({
    required ModelPluginSite site,
    required String operationId,
    required String generation,
  }) {
    _record('catalog', site, operationId, generation);
    return catalogHandler();
  }
}

_FakeProcess _fake() {
  final process = _FakeProcess();
  addTearDown(process.dispose);
  return process;
}

PluginOfflineChannel _channel(
  _FakeProcess process,
  _FakeResponder responder, {
  ModelPluginSite site = ModelPluginSite.qoder,
  PluginOfflinePurpose purpose = PluginOfflinePurpose.simulatedAuth,
  PluginOfflinePackage? package,
  int maxFrameBytes = pluginOfflineDefaultMaxFrameBytes,
  Duration timeout = const Duration(seconds: 2),
  Duration pollInterval = const Duration(milliseconds: 10),
  int maxPolls = 3,
}) => PluginOfflineChannel(
  process: process,
  site: site,
  package: package ?? _defaultPackage,
  purpose: purpose,
  responder: responder,
  maxFrameBytes: maxFrameBytes,
  timeout: timeout,
  pollInterval: pollInterval,
  maxPolls: maxPolls,
);

Map<String, Object?> _readyFromHello(
  Map<String, Object?> hello, {
  Map<String, Object?> overrides = const {},
  Set<String> remove = const {},
}) {
  final frame = <String, Object?>{
    'type': 'ready',
    'id': hello['id'],
    'protocol': pluginOfflineProtocol,
    'protocolVersion': pluginOfflineProtocolVersion,
    'site': hello['site'],
    'package': hello['package'],
    'packageVersion': hello['packageVersion'],
    'packageDigest': hello['packageDigest'],
    'purpose': hello['purpose'],
    'generation': hello['generation'],
    ...overrides,
  };
  for (final key in remove) {
    frame.remove(key);
  }
  return frame;
}

void _sendReady(
  _FakeProcess process,
  Map<String, Object?> hello, {
  Map<String, Object?> overrides = const {},
  Set<String> remove = const {},
}) =>
    process.send(_readyFromHello(hello, overrides: overrides, remove: remove));

void _sendRequest(
  _FakeProcess process,
  Map<String, Object?> hello,
  int seq,
  String op, {
  Map<String, Object?> extra = const {},
  Map<String, Object?> overrides = const {},
}) {
  process.send(<String, Object?>{
    'type': 'request',
    'id': hello['id'],
    'seq': seq,
    'op': op,
    ...extra,
    ...overrides,
  });
}

void _sendComplete(
  _FakeProcess process,
  Map<String, Object?> hello,
  int seq,
  Map<String, Object?> result, {
  Map<String, Object?> extra = const {},
  Map<String, Object?> overrides = const {},
}) {
  process.send(<String, Object?>{
    'type': 'complete',
    'id': hello['id'],
    'seq': seq,
    'result': result,
    ...extra,
    ...overrides,
  });
}

Map<String, Object?> _completeFrame(
  Map<String, Object?> hello,
  int seq,
  Map<String, Object?> result,
) => <String, Object?>{
  'type': 'complete',
  'id': hello['id'],
  'seq': seq,
  'result': result,
};

List<int> _frameLine(Map<String, Object?> frame, {bool crlf = false}) =>
    utf8.encode('${jsonEncode(frame)}${crlf ? '\r\n' : '\n'}');

void _sendChunked(_FakeProcess process, List<int> bytes, int chunkSize) {
  for (var offset = 0; offset < bytes.length; offset += chunkSize) {
    process.sendRaw(
      bytes.sublist(offset, min(offset + chunkSize, bytes.length)),
    );
  }
}

Future<void> _waitUntil(bool Function() condition, {int tries = 500}) async {
  for (var i = 0; i < tries; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  throw StateError('Condition was not met in time.');
}

Future<Map<String, Object?>> _waitHello(_FakeProcess process) async {
  await _waitUntil(() => process.frames.isNotEmpty);
  return process.frames.first;
}

Future<Map<String, Object?>> _waitFrame(_FakeProcess process, int count) async {
  await _waitUntil(() => process.frames.length >= count);
  return process.frames[count - 1];
}

Future<PluginOfflineException> _expectFailure(
  Future<PluginOfflineResult> future,
  PluginOfflineFailure failure, {
  String? code,
}) async {
  try {
    await future;
  } on PluginOfflineException catch (error) {
    expect(error.failure, failure);
    if (code != null) expect(error.code, code);
    return error;
  }
  throw StateError('Expected PluginOfflineException($failure).');
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_open(_FakeProcess process, PluginOfflineChannel channel) async {
  final future = channel.run();
  final hello = await _waitHello(process);
  _sendReady(process, hello);
  return (hello: hello, future: future);
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_openAuthApproved(_FakeProcess process, PluginOfflineChannel channel) async {
  final opened = await _open(process, channel);
  _sendRequest(process, opened.hello, 1, 'auth.poll');
  final response = await _waitFrame(process, 2);
  expect(response['data'], <String, Object?>{'status': 'approved'});
  return opened;
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_openAuthExchanged(_FakeProcess process, PluginOfflineChannel channel) async {
  final opened = await _openAuthApproved(process, channel);
  _sendRequest(process, opened.hello, 2, 'auth.exchange');
  final response = await _waitFrame(process, 3);
  expect(response['data'], _sessionData());
  return opened;
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_openAuthIdentity(_FakeProcess process, PluginOfflineChannel channel) async {
  final opened = await _openAuthExchanged(process, channel);
  _sendRequest(process, opened.hello, 3, 'auth.identity');
  final response = await _waitFrame(process, 4);
  expect(response['data'], _identityData());
  return opened;
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_openPatExchanged(_FakeProcess process, PluginOfflineChannel channel) async {
  final opened = await _open(process, channel);
  _sendRequest(process, opened.hello, 1, 'auth.exchange');
  final response = await _waitFrame(process, 2);
  expect(response['data'], _sessionData());
  return opened;
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_openPatIdentity(_FakeProcess process, PluginOfflineChannel channel) async {
  final opened = await _openPatExchanged(process, channel);
  _sendRequest(process, opened.hello, 2, 'auth.identity');
  final response = await _waitFrame(process, 3);
  expect(response['data'], _identityData());
  return opened;
}

Future<({Map<String, Object?> hello, Future<PluginOfflineResult> future})>
_openCatalog(_FakeProcess process, PluginOfflineChannel channel) async {
  final opened = await _open(process, channel);
  _sendRequest(process, opened.hello, 1, 'catalog');
  final response = await _waitFrame(process, 2);
  expect(response['data'], _catalogData());
  return opened;
}

Future<void> _expectProtocolFailure(
  Future<PluginOfflineResult> future,
  _FakeProcess process, {
  required int frames,
}) async {
  final error = await _expectFailure(
    future,
    PluginOfflineFailure.protocolFailed,
  );
  expect(
    error.message,
    'The offline plugin host violated the offline channel protocol.',
  );
  expect(error.code, isNull);
  expect(process.frames, hasLength(frames));
  expect(process.killCalled, isTrue);
  expect(process.inputClosed, isTrue);
}

class _SpawnedProcess implements ModelPluginProcess {
  _SpawnedProcess(this.process)
    : _adapter = ModelPluginProcess.fromProcess(process);

  final Process process;
  final ModelPluginProcess _adapter;
  bool killed = false;

  @override
  Stream<List<int>> get stdout => _adapter.stdout;

  @override
  Stream<List<int>> get stderr => _adapter.stderr;

  @override
  Future<void> write(List<int> bytes) => _adapter.write(bytes);

  @override
  Future<void> closeInput() => _adapter.closeInput();

  @override
  Future<int> get exitCode => _adapter.exitCode;

  @override
  void kill() {
    killed = true;
    _adapter.kill();
  }
}

Future<Process> _spawnFixture(
  String node,
  String script,
  Directory workDirectory,
) => Process.start(
  node,
  <String>[script],
  workingDirectory: workDirectory.path,
  environment: Platform.isWindows
      ? <String, String>{
          'SystemRoot':
              Platform.environment['SystemRoot'] ??
              Platform.environment['WINDIR'] ??
              r'C:\Windows',
          'TEMP': workDirectory.path,
          'TMP': workDirectory.path,
        }
      : <String, String>{
          'HOME': workDirectory.path,
          'TMPDIR': workDirectory.path,
          'LANG': 'C',
        },
  includeParentEnvironment: false,
  runInShell: false,
);

void main() {
  group('configuration and handshake', () {
    test('rejects invalid configuration without writing frames and reclaims '
        'the process exactly once', () {
      const version = '0.2.109';
      const digest =
          '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164';
      const olderDigest =
          '07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed';
      final invalid = <PluginOfflineChannel Function(_FakeProcess process)>[
        (process) => _channel(process, _FakeResponder(), maxFrameBytes: 512),
        (process) => _channel(
          process,
          _FakeResponder(),
          maxFrameBytes: pluginOfflineAbsoluteMaxFrameBytes + 1,
        ),
        (process) =>
            _channel(process, _FakeResponder(), timeout: Duration.zero),
        (process) =>
            _channel(process, _FakeResponder(), pollInterval: Duration.zero),
        (process) => _channel(
          process,
          _FakeResponder(),
          pollInterval: const Duration(microseconds: 500),
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          pollInterval: const Duration(milliseconds: 60001),
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          pollInterval: const Duration(milliseconds: 1, microseconds: 1),
        ),
        (process) => _channel(process, _FakeResponder(), maxPolls: 0),
        (process) => _channel(
          process,
          _FakeResponder(),
          maxPolls: pluginOfflineAbsoluteMaxPolls + 1,
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          package: const PluginOfflinePackage(
            name: 'other-package',
            version: version,
            digest: digest,
          ),
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          package: const PluginOfflinePackage(
            name: modelPluginPackageName,
            version: '0.2.109-beta.1',
            digest: digest,
          ),
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          package: const PluginOfflinePackage(
            name: modelPluginPackageName,
            version: '9.9.9',
            digest: digest,
          ),
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          package: const PluginOfflinePackage(
            name: modelPluginPackageName,
            version: version,
            digest: olderDigest,
          ),
        ),
        (process) => _channel(
          process,
          _FakeResponder(),
          package: PluginOfflinePackage(
            name: modelPluginPackageName,
            version: version,
            digest: 'a' * 64,
          ),
        ),
      ];
      for (final build in invalid) {
        final process = _fake();
        expect(
          () => build(process),
          throwsA(
            isA<PluginOfflineException>().having(
              (error) => error.failure,
              'failure',
              PluginOfflineFailure.invalidConfiguration,
            ),
          ),
        );
        expect(process.frames, isEmpty);
        expect(process.writes, isEmpty);
        expect(process.killCalls, 1);
        expect(process.closeInputCalls, 1);
      }
    });

    test(
      'accepts only built-in approved releases with the pinned index digest',
      () async {
        const releases = <(String, String)>[
          (
            '0.2.108',
            '07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed',
          ),
          (
            '0.2.109',
            '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
          ),
        ];
        for (final (version, digest) in releases) {
          final process = _fake();
          final channel = _channel(
            process,
            _FakeResponder(),
            purpose: PluginOfflinePurpose.simulatedCatalog,
            package: PluginOfflinePackage(
              name: modelPluginPackageName,
              version: version,
              digest: digest,
            ),
          );
          final opened = await _openCatalog(process, channel);
          expect(opened.hello['packageVersion'], version);
          expect(opened.hello['packageDigest'], digest);
          _sendComplete(process, opened.hello, 2, _catalogData());
          final result = await opened.future as PluginOfflineCatalogResult;
          expect(result.models, hasLength(2));
          expect(process.killCalls, 1);
          expect(process.closeInputCalls, 1);
        }
      },
    );

    test(
      'writes whole millisecond poll intervals within fixture bounds',
      () async {
        for (final millis in <int>[1, 60000]) {
          final process = _fake();
          final channel = _channel(
            process,
            _FakeResponder(),
            pollInterval: Duration(milliseconds: millis),
          );
          final future = channel.run();
          final hello = await _waitHello(process);
          expect(hello['pollIntervalMillis'], isA<int>());
          expect(hello['pollIntervalMillis'], millis);
          channel.cancel();
          await _expectFailure(future, PluginOfflineFailure.cancelled);
          expect(process.killCalls, 1);
          expect(process.closeInputCalls, 1);
        }
      },
    );

    test('binds v2 trusted fields and random identifiers for auth', () async {
      final process = _fake();
      final responder = _FakeResponder();
      final channel = _channel(
        process,
        responder,
        site: ModelPluginSite.qoderCn,
        pollInterval: const Duration(milliseconds: 10),
        maxPolls: 4,
      );
      final opened = await _open(process, channel);
      final hello = opened.hello;
      expect(hello.keys.toSet(), _authHelloKeys);
      expect(hello['type'], 'hello');
      expect(hello['protocol'], pluginOfflineProtocol);
      expect(hello['protocolVersion'], 2);
      expect(hello['site'], 'qoder-cn');
      expect(hello['package'], modelPluginPackageName);
      expect(hello['packageVersion'], '0.2.109');
      expect(hello['packageDigest'], _defaultPackage.digest);
      expect(hello['purpose'], 'simulated-auth');
      expect(hello['maxFrameBytes'], pluginOfflineDefaultMaxFrameBytes);
      expect(hello['maxPolls'], 4);
      expect(hello['pollIntervalMillis'], 10);
      final operationId = hello['id'] as String;
      final generation = hello['generation'] as String;
      expect(operationId, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(generation, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(operationId, channel.operationId);
      expect(generation, channel.generation);
      expect(operationId, isNot(generation));

      _sendRequest(process, hello, 1, 'auth.poll');
      final response = await _waitFrame(process, 2);
      expect(response, <String, Object?>{
        'type': 'response',
        'id': operationId,
        'seq': 1,
        'data': <String, Object?>{'status': 'approved'},
      });
      _sendRequest(process, hello, 2, 'auth.exchange');
      final exchangeResponse = await _waitFrame(process, 3);
      expect(exchangeResponse['seq'], 2);
      expect(exchangeResponse['data'], _sessionData());
      _sendComplete(process, hello, 3, _sessionData());
      final result = await opened.future as PluginOfflineAuthResult;
      expect(result.site, ModelPluginSite.qoderCn);
      expect(result.uid, _defaultSession.uid);
      expect(result.expiresAtMillis, _defaultSession.expiresAtMillis);
      expect(result.syntheticToken, _defaultSession.syntheticToken);
      expect(result.identity, isNull);
      expect(responder.calls, <String>['poll', 'exchange']);
      expect(responder.sites, everyElement(ModelPluginSite.qoderCn));
      expect(responder.operationIds, everyElement(operationId));
      expect(responder.generations, everyElement(generation));
      expect(responder.pollIndexes, <int>[1]);
      expect(process.killCalled, isTrue);
      expect(process.inputClosed, isTrue);

      final second = PluginOfflineChannel(
        process: _fake(),
        site: ModelPluginSite.qoder,
        package: _defaultPackage,
        purpose: PluginOfflinePurpose.simulatedAuth,
        responder: _FakeResponder(),
      );
      expect(second.operationId, isNot(channel.operationId));
      expect(second.generation, isNot(channel.generation));
    });

    test('binds catalog hello without poll fields', () async {
      final process = _fake();
      final responder = _FakeResponder();
      final channel = _channel(
        process,
        responder,
        purpose: PluginOfflinePurpose.simulatedCatalog,
        site: ModelPluginSite.qoderCn,
      );
      final opened = await _open(process, channel);
      _sendRequest(process, opened.hello, 1, 'catalog');
      final response = await _waitFrame(process, 2);
      expect(response['data'], _catalogData());
      _sendComplete(process, opened.hello, 2, _catalogData());
      final hello = opened.hello;
      expect(hello.keys.toSet(), _catalogHelloKeys);
      expect(hello['purpose'], 'simulated-catalog');
      expect(hello.containsKey('maxPolls'), isFalse);
      expect(hello.containsKey('pollIntervalMillis'), isFalse);
      final result = await opened.future;
      expect(result, isA<PluginOfflineCatalogResult>());
      expect(responder.calls, <String>['catalog']);
      expect(responder.sites, <ModelPluginSite>[ModelPluginSite.qoderCn]);
    });

    test('rejects v1 and mismatched handshake echoes', () async {
      Future<void> expectHandshakeFailure(
        Map<String, Object?> overrides, {
        Set<String> remove = const {},
      }) async {
        final process = _fake();
        final responder = _FakeResponder();
        final channel = _channel(process, responder);
        final future = channel.run();
        final hello = await _waitHello(process);
        _sendReady(process, hello, overrides: overrides, remove: remove);
        final error = await _expectFailure(
          future,
          PluginOfflineFailure.handshakeFailed,
        );
        expect(error.message, 'The offline plugin host handshake failed.');
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
        expect(responder.calls, isEmpty);
      }

      final variants = <({Map<String, Object?> overrides, Set<String> remove})>[
        (overrides: <String, Object?>{'protocolVersion': 1}, remove: const {}),
        (overrides: <String, Object?>{'protocolVersion': 3}, remove: const {}),
        (overrides: <String, Object?>{'protocol': 'other'}, remove: const {}),
        (overrides: <String, Object?>{'site': 'qoder-cn'}, remove: const {}),
        (overrides: <String, Object?>{'package': 'other'}, remove: const {}),
        (
          overrides: <String, Object?>{'packageVersion': '0.2.108'},
          remove: const {},
        ),
        (
          overrides: <String, Object?>{'packageDigest': 'b' * 64},
          remove: const {},
        ),
        (
          overrides: <String, Object?>{'purpose': 'simulated-catalog'},
          remove: const {},
        ),
        (
          overrides: <String, Object?>{'generation': 'b' * 32},
          remove: const {},
        ),
        (overrides: <String, Object?>{'id': 'other-id'}, remove: const {}),
        (overrides: <String, Object?>{'extra': true}, remove: const {}),
        (overrides: const {}, remove: const {'generation'}),
        (overrides: const {}, remove: const {'packageDigest'}),
      ];
      for (final variant in variants) {
        await expectHandshakeFailure(variant.overrides, remove: variant.remove);
      }
    });

    test('sanitizes handshake error frames and checks codes', () async {
      Future<PluginOfflineException> expectError(
        Map<String, Object?> Function(Map<String, Object?> hello) build,
      ) async {
        final process = _fake();
        final responder = _FakeResponder();
        final channel = _channel(process, responder);
        final future = channel.run();
        final hello = await _waitHello(process);
        process.send(build(hello));
        final error = await _expectFailure(
          future,
          PluginOfflineFailure.handshakeFailed,
        );
        expect(error.message, 'The offline plugin host handshake failed.');
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        return error;
      }

      var error = await expectError(
        (hello) => <String, Object?>{
          'type': 'error',
          'id': hello['id'],
          'code': 'version_mismatch',
        },
      );
      expect(error.code, 'version_mismatch');
      error = await expectError(
        (hello) => <String, Object?>{
          'type': 'error',
          'id': hello['id'],
          'code': 'version_mismatch',
          'message': 'secret handshake detail',
        },
      );
      expect(error.code, isNull);
      expect(error.toString(), isNot(contains('secret')));
      error = await expectError(
        (hello) => <String, Object?>{
          'type': 'error',
          'id': hello['id'],
          'code': 'secret-code',
        },
      );
      expect(error.code, isNull);
      expect(error.toString(), isNot(contains('secret')));
    });
  });

  group('simulated auth', () {
    test(
      'runs poll, exchange, optional identity and complete for both sites',
      () async {
        const sessions = <ModelPluginSite, String>{
          ModelPluginSite.qoder: 'qoder',
          ModelPluginSite.qoderCn: 'qoder-cn',
        };
        for (final site in ModelPluginSite.values) {
          final process = _fake();
          final label = '用户-${sessions[site]}';
          final identity = PluginOfflineIdentity(
            uid: _defaultSession.uid,
            label: label,
          );
          final responder = _FakeResponder(
            poll: (pollIndex) => pollIndex == 1
                ? PluginOfflinePollStatus.pending
                : PluginOfflinePollStatus.approved,
            identity: () => identity,
          );
          final channel = _channel(
            process,
            responder,
            site: site,
            pollInterval: const Duration(milliseconds: 10),
            maxPolls: 3,
          );
          final future = channel.run();
          final hello = await _waitHello(process);
          _sendReady(process, hello);

          _sendRequest(process, hello, 1, 'auth.poll');
          var response = await _waitFrame(process, 2);
          expect(response, <String, Object?>{
            'type': 'response',
            'id': hello['id'],
            'seq': 1,
            'data': <String, Object?>{'status': 'pending'},
          });
          await Future<void>.delayed(const Duration(milliseconds: 20));
          _sendRequest(process, hello, 2, 'auth.poll');
          response = await _waitFrame(process, 3);
          expect(response['seq'], 2);
          expect(response['data'], <String, Object?>{'status': 'approved'});
          _sendRequest(process, hello, 3, 'auth.exchange');
          response = await _waitFrame(process, 4);
          expect(response['seq'], 3);
          expect(response['data'], _sessionData());
          _sendRequest(process, hello, 4, 'auth.identity');
          response = await _waitFrame(process, 5);
          expect(response['seq'], 4);
          expect(response['data'], _identityData(identity));
          _sendComplete(process, hello, 5, <String, Object?>{
            ..._sessionData(),
            'identity': _identityData(identity),
          });
          final result = await future as PluginOfflineAuthResult;
          expect(result.site, site);
          expect(result.uid, _defaultSession.uid);
          expect(result.expiresAtMillis, _defaultSession.expiresAtMillis);
          expect(result.syntheticToken, _defaultSession.syntheticToken);
          expect(result.identity?.uid, identity.uid);
          expect(result.identity?.label, label);
          expect(responder.calls, <String>[
            'poll',
            'poll',
            'exchange',
            'identity',
          ]);
          expect(responder.sites, everyElement(site));
          expect(responder.pollIndexes, <int>[1, 2]);
          expect(responder.operationIds.toSet(), <String>{
            hello['id'] as String,
          });
          expect(responder.generations.toSet(), <String>{
            hello['generation'] as String,
          });
          expect(process.frames, hasLength(5));
          expect(process.killCalled, isTrue);
          expect(process.inputClosed, isTrue);
        }
      },
    );

    test('skips the optional identity step', () async {
      final process = _fake();
      final responder = _FakeResponder();
      final channel = _channel(process, responder);
      final opened = await _openAuthExchanged(process, channel);
      _sendComplete(process, opened.hello, 3, _sessionData());
      final result = await opened.future as PluginOfflineAuthResult;
      expect(result.identity, isNull);
      expect(responder.calls, <String>['poll', 'exchange']);
      expect(responder.pollIndexes, <int>[1]);
      expect(process.frames, hasLength(3));
    });

    test('fails closed on denied or expired simulated polls', () async {
      for (final entry in <PluginOfflinePollStatus, PluginOfflineFailure>{
        PluginOfflinePollStatus.denied: PluginOfflineFailure.authDenied,
        PluginOfflinePollStatus.expired: PluginOfflineFailure.authExpired,
      }.entries) {
        final process = _fake();
        final responder = _FakeResponder(poll: (_) => entry.key);
        final channel = _channel(process, responder);
        final opened = await _open(process, channel);
        _sendRequest(process, opened.hello, 1, 'auth.poll');
        final error = await _expectFailure(opened.future, entry.value);
        expect(error.message, isNot(contains('secret')));
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
        expect(responder.pollIndexes, <int>[1]);
      }
    });

    test('sanitizes responder throws and invalid synthetic data', () async {
      Future<PluginOfflineException> expectPollFailure(
        _FakeResponder responder,
      ) async {
        final process = _fake();
        final channel = _channel(process, responder);
        final opened = await _open(process, channel);
        _sendRequest(process, opened.hello, 1, 'auth.poll');
        final error = await _expectFailure(
          opened.future,
          PluginOfflineFailure.responderFailed,
        );
        expect(error.message, 'The simulated offline responder failed.');
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        return error;
      }

      Future<PluginOfflineException> expectExchangeFailure(
        _FakeResponder responder,
      ) async {
        final process = _fake();
        final channel = _channel(process, responder);
        final opened = await _openAuthApproved(process, channel);
        _sendRequest(process, opened.hello, 2, 'auth.exchange');
        final error = await _expectFailure(
          opened.future,
          PluginOfflineFailure.responderFailed,
        );
        expect(error.message, 'The simulated offline responder failed.');
        expect(process.frames, hasLength(2));
        expect(process.killCalled, isTrue);
        return error;
      }

      Future<PluginOfflineException> expectIdentityFailure(
        _FakeResponder responder,
      ) async {
        final process = _fake();
        final channel = _channel(process, responder);
        final opened = await _openAuthExchanged(process, channel);
        _sendRequest(process, opened.hello, 3, 'auth.identity');
        final error = await _expectFailure(
          opened.future,
          PluginOfflineFailure.responderFailed,
        );
        expect(error.message, 'The simulated offline responder failed.');
        expect(process.frames, hasLength(3));
        expect(process.killCalled, isTrue);
        return error;
      }

      var error = await expectPollFailure(
        _FakeResponder(poll: (_) => throw StateError('secret-poll-detail')),
      );
      expect(error.toString(), isNot(contains('secret')));

      final exchangeCases =
          <FutureOr<PluginOfflineSyntheticSession> Function()>[
            () => throw StateError('secret-exchange-detail'),
            () => const PluginOfflineSyntheticSession(
              uid: 'bad uid',
              expiresAtMillis: 123,
              syntheticToken: 'synthetic-ok',
            ),
            () => const PluginOfflineSyntheticSession(
              uid: 'fixture-user-1',
              expiresAtMillis: 123,
              syntheticToken: 'real-looking-token',
            ),
            () => const PluginOfflineSyntheticSession(
              uid: 'fixture-user-1',
              expiresAtMillis: 0,
              syntheticToken: 'synthetic-ok',
            ),
          ];
      for (final handler in exchangeCases) {
        error = await expectExchangeFailure(_FakeResponder(exchange: handler));
        expect(error.toString(), isNot(contains('secret')));
        expect(error.toString(), isNot(contains('real-looking-token')));
      }

      final identityCases = <FutureOr<PluginOfflineIdentity> Function()>[
        () => throw StateError('secret-identity-detail'),
        () =>
            const PluginOfflineIdentity(uid: 'other-user', label: 'Fixture 用户'),
        () => const PluginOfflineIdentity(
          uid: 'fixture-user-1',
          label: 'bad\u0001label',
        ),
        () => const PluginOfflineIdentity(uid: 'fixture-user-1', label: '   '),
      ];
      for (final handler in identityCases) {
        error = await expectIdentityFailure(_FakeResponder(identity: handler));
        expect(error.toString(), isNot(contains('secret')));
      }
    });

    test(
      'rejects extra request fields including URL, headers and redirect',
      () async {
        final extraVariants = <Map<String, Object?>>[
          <String, Object?>{'url': 'https://example.invalid/secret-path'},
          <String, Object?>{
            'headers': <String, Object?>{'authorization': 'secret-header'},
          },
          <String, Object?>{'redirect': 'follow'},
          <String, Object?>{'site': 'qoder-cn'},
          <String, Object?>{'method': 'POST'},
          <String, Object?>{'params': <String, Object?>{}},
        ];
        for (final extra in extraVariants) {
          final process = _fake();
          final responder = _FakeResponder();
          final channel = _channel(process, responder);
          final opened = await _open(process, channel);
          _sendRequest(process, opened.hello, 1, 'auth.poll', extra: extra);
          await _expectProtocolFailure(opened.future, process, frames: 1);
          expect(responder.calls, isEmpty);
        }
      },
    );

    test(
      'rejects unknown ops, wrong ids, sequence violations and cross-purpose '
      'requests',
      () async {
        Future<void> expectAuthRequestFailure(
          String op, {
          Map<String, Object?> overrides = const {},
        }) async {
          final process = _fake();
          final responder = _FakeResponder();
          final channel = _channel(process, responder);
          final opened = await _open(process, channel);
          _sendRequest(process, opened.hello, 1, op, overrides: overrides);
          await _expectProtocolFailure(opened.future, process, frames: 1);
        }

        for (final op in <String>[
          'auth.refresh',
          'refresh',
          'chat',
          'catalog',
          'models',
        ]) {
          await expectAuthRequestFailure(op);
        }
        await expectAuthRequestFailure(
          'auth.poll',
          overrides: <String, Object?>{'id': 'other-id'},
        );
        await expectAuthRequestFailure(
          'auth.poll',
          overrides: <String, Object?>{'seq': 0},
        );
        await expectAuthRequestFailure(
          'auth.poll',
          overrides: <String, Object?>{'seq': 2},
        );
        await expectAuthRequestFailure(
          'auth.poll',
          overrides: <String, Object?>{'seq': true},
        );
        await expectAuthRequestFailure(
          'auth.poll',
          overrides: <String, Object?>{'seq': 1.0},
        );
        await expectAuthRequestFailure(
          'auth.poll',
          overrides: <String, Object?>{'op': 1},
        );

        final catalogProcess = _fake();
        final catalogResponder = _FakeResponder();
        final catalogChannel = _channel(
          catalogProcess,
          catalogResponder,
          purpose: PluginOfflinePurpose.simulatedCatalog,
        );
        final catalogOpened = await _open(catalogProcess, catalogChannel);
        _sendRequest(catalogProcess, catalogOpened.hello, 1, 'auth.poll');
        await _expectProtocolFailure(
          catalogOpened.future,
          catalogProcess,
          frames: 1,
        );

        final replayProcess = _fake();
        final replayResponder = _FakeResponder(
          poll: (_) => PluginOfflinePollStatus.pending,
        );
        final replayChannel = _channel(
          replayProcess,
          replayResponder,
          pollInterval: const Duration(milliseconds: 1),
          maxPolls: 5,
        );
        final replayOpened = await _open(replayProcess, replayChannel);
        _sendRequest(replayProcess, replayOpened.hello, 1, 'auth.poll');
        await _waitFrame(replayProcess, 2);
        _sendRequest(replayProcess, replayOpened.hello, 1, 'auth.poll');
        await _expectProtocolFailure(
          replayOpened.future,
          replayProcess,
          frames: 2,
        );
        expect(replayResponder.pollIndexes, <int>[1]);
      },
    );

    test('rejects out-of-order operation stages', () async {
      Future<void> expectStageFailure(
        Future<void> Function(_FakeProcess, Map<String, Object?>) drive, {
        PluginOfflinePurpose purpose = PluginOfflinePurpose.simulatedAuth,
        _FakeResponder? responder,
        int expectedFrames = 1,
      }) async {
        final process = _fake();
        final channel = _channel(
          process,
          responder ?? _FakeResponder(),
          purpose: purpose,
          pollInterval: const Duration(milliseconds: 1),
        );
        final opened = await _open(process, channel);
        await drive(process, opened.hello);
        await _expectProtocolFailure(
          opened.future,
          process,
          frames: expectedFrames,
        );
      }

      await expectStageFailure((process, hello) {
        _sendRequest(process, hello, 1, 'auth.exchange');
        return Future<void>.value();
      });

      await expectStageFailure((process, hello) async {
        _sendRequest(process, hello, 1, 'auth.poll');
        await _waitFrame(process, 2);
        _sendRequest(process, hello, 2, 'auth.identity');
      }, expectedFrames: 2);

      await expectStageFailure((process, hello) async {
        _sendRequest(process, hello, 1, 'auth.poll');
        await _waitFrame(process, 2);
        _sendComplete(process, hello, 2, _sessionData());
      }, expectedFrames: 2);

      await expectStageFailure((process, hello) async {
        _sendRequest(process, hello, 1, 'auth.poll');
        await _waitFrame(process, 2);
        _sendRequest(process, hello, 2, 'auth.poll');
      }, expectedFrames: 2);

      await expectStageFailure((process, hello) async {
        _sendRequest(process, hello, 1, 'auth.poll');
        await _waitFrame(process, 2);
        _sendRequest(process, hello, 2, 'auth.exchange');
        await _waitFrame(process, 3);
        _sendRequest(process, hello, 3, 'auth.exchange');
      }, expectedFrames: 3);

      await expectStageFailure((process, hello) async {
        _sendRequest(process, hello, 1, 'auth.poll');
        await _waitFrame(process, 2);
        _sendRequest(process, hello, 2, 'auth.exchange');
        await _waitFrame(process, 3);
        _sendRequest(process, hello, 3, 'auth.identity');
        await _waitFrame(process, 4);
        _sendRequest(process, hello, 4, 'auth.identity');
      }, expectedFrames: 4);

      await expectStageFailure(
        (process, hello) async {
          _sendRequest(process, hello, 1, 'catalog');
          await _waitFrame(process, 2);
          _sendRequest(process, hello, 2, 'catalog');
        },
        purpose: PluginOfflinePurpose.simulatedCatalog,
        expectedFrames: 2,
      );

      await expectStageFailure((process, hello) {
        _sendComplete(process, hello, 1, _catalogData());
        return Future<void>.value();
      }, purpose: PluginOfflinePurpose.simulatedCatalog);
    });

    test('enforces max poll count and minimum poll interval', () async {
      final limitProcess = _fake();
      final limitResponder = _FakeResponder(
        poll: (_) => PluginOfflinePollStatus.pending,
      );
      final limitChannel = _channel(
        limitProcess,
        limitResponder,
        pollInterval: const Duration(milliseconds: 5),
        maxPolls: 2,
      );
      final limitOpened = await _open(limitProcess, limitChannel);
      _sendRequest(limitProcess, limitOpened.hello, 1, 'auth.poll');
      await _waitFrame(limitProcess, 2);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      _sendRequest(limitProcess, limitOpened.hello, 2, 'auth.poll');
      await _waitFrame(limitProcess, 3);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      _sendRequest(limitProcess, limitOpened.hello, 3, 'auth.poll');
      await _expectProtocolFailure(limitOpened.future, limitProcess, frames: 3);
      expect(limitResponder.pollIndexes, <int>[1, 2]);

      final intervalProcess = _fake();
      final intervalResponder = _FakeResponder(
        poll: (_) => PluginOfflinePollStatus.pending,
      );
      final intervalChannel = _channel(
        intervalProcess,
        intervalResponder,
        pollInterval: const Duration(milliseconds: 200),
        maxPolls: 3,
      );
      final intervalOpened = await _open(intervalProcess, intervalChannel);
      _sendRequest(intervalProcess, intervalOpened.hello, 1, 'auth.poll');
      await _waitFrame(intervalProcess, 2);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      _sendRequest(intervalProcess, intervalOpened.hello, 2, 'auth.poll');
      await _expectProtocolFailure(
        intervalOpened.future,
        intervalProcess,
        frames: 2,
      );
      expect(intervalResponder.pollIndexes, <int>[1]);
    });

    test('rejects concurrent frames while a response is pending and drops late '
        'callbacks', () async {
      for (final followUp in <String>['request', 'complete']) {
        final process = _fake();
        final gate = Completer<PluginOfflinePollStatus>();
        final pollStarted = Completer<void>();
        final responder = _FakeResponder(
          poll: (_) {
            if (!pollStarted.isCompleted) pollStarted.complete();
            return gate.future;
          },
        );
        final channel = _channel(process, responder);
        final opened = await _open(process, channel);
        _sendRequest(process, opened.hello, 1, 'auth.poll');
        await pollStarted.future.timeout(const Duration(seconds: 1));
        if (followUp == 'request') {
          _sendRequest(process, opened.hello, 2, 'auth.exchange');
        } else {
          _sendComplete(process, opened.hello, 2, _sessionData());
        }
        await _expectProtocolFailure(opened.future, process, frames: 1);
        gate.complete(PluginOfflinePollStatus.approved);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
      }
    });

    test('rejects forged or mismatched completion payloads', () async {
      Future<void> expectAuthCompleteFailure(
        Map<String, Object?> result, {
        bool withIdentity = false,
        Map<String, Object?> overrides = const {},
      }) async {
        final process = _fake();
        final channel = _channel(process, _FakeResponder());
        final opened = withIdentity
            ? await _openAuthIdentity(process, channel)
            : await _openAuthExchanged(process, channel);
        final seq = withIdentity ? 4 : 3;
        _sendComplete(process, opened.hello, seq, result, overrides: overrides);
        await _expectProtocolFailure(
          opened.future,
          process,
          frames: withIdentity ? 4 : 3,
        );
      }

      final authCases = <Map<String, Object?>>[
        <String, Object?>{..._sessionData(), 'uid': 'other-user'},
        <String, Object?>{..._sessionData(), 'expiresAtMillis': 1},
        <String, Object?>{..._sessionData(), 'syntheticToken': 'synthetic-x'},
        <String, Object?>{..._sessionData(), 'site': 'qoder'},
        <String, Object?>{
          'uid': _defaultSession.uid,
          'expiresAtMillis': _defaultSession.expiresAtMillis,
        },
        <String, Object?>{..._sessionData(), 'identity': _identityData()},
      ];
      for (final result in authCases) {
        await expectAuthCompleteFailure(result);
      }
      await expectAuthCompleteFailure(
        _sessionData(),
        overrides: <String, Object?>{'seq': 2},
      );

      final identityCases = <Map<String, Object?>>[
        _sessionData(),
        <String, Object?>{
          ..._sessionData(),
          'identity': <String, Object?>{
            'uid': _defaultIdentity.uid,
            'label': 'x',
          },
        },
        <String, Object?>{
          ..._sessionData(),
          'identity': <String, Object?>{
            'uid': _defaultIdentity.uid,
            'label': _defaultIdentity.label,
            'extra': true,
          },
        },
        <String, Object?>{
          ..._sessionData(),
          'identity': <String, Object?>{'uid': 'other', 'label': 'label'},
        },
      ];
      for (final result in identityCases) {
        await expectAuthCompleteFailure(result, withIdentity: true);
      }
    });
  });

  group('simulated pat', () {
    test('runs exchange, identity and complete for both sites', () async {
      for (final site in ModelPluginSite.values) {
        final process = _fake();
        final responder = _FakeResponder();
        final channel = _channel(
          process,
          responder,
          site: site,
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final future = channel.run();
        final hello = await _waitHello(process);
        expect(hello.keys.toSet(), _patHelloKeys);
        expect(hello['purpose'], 'simulated-pat');
        expect(hello.containsKey('maxPolls'), isFalse);
        expect(hello.containsKey('pollIntervalMillis'), isFalse);
        _sendReady(process, hello);

        _sendRequest(process, hello, 1, 'auth.exchange');
        var response = await _waitFrame(process, 2);
        expect(response, <String, Object?>{
          'type': 'response',
          'id': hello['id'],
          'seq': 1,
          'data': _sessionData(),
        });
        _sendRequest(process, hello, 2, 'auth.identity');
        response = await _waitFrame(process, 3);
        expect(response['seq'], 2);
        expect(response['data'], _identityData());
        _sendComplete(process, hello, 3, <String, Object?>{
          ..._sessionData(),
          'identity': _identityData(),
        });
        final result = await future as PluginOfflineAuthResult;
        expect(result.site, site);
        expect(result.uid, _defaultSession.uid);
        expect(result.expiresAtMillis, _defaultSession.expiresAtMillis);
        expect(result.syntheticToken, _defaultSession.syntheticToken);
        expect(result.identity?.uid, _defaultIdentity.uid);
        expect(result.identity?.label, _defaultIdentity.label);
        expect(responder.calls, <String>['exchange', 'identity']);
        expect(responder.sites, everyElement(site));
        expect(responder.operationIds.toSet(), <String>{hello['id'] as String});
        expect(responder.generations.toSet(), <String>{
          hello['generation'] as String,
        });
        expect(process.frames, hasLength(3));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
        final wire = jsonEncode(process.frames);
        expect(wire, isNot(contains('"pat"')));
        expect(wire, isNot(contains('pt-fixture')));
      }
    });

    test(
      'rejects poll, catalog, skipped identity, duplicates and reordering',
      () async {
        Future<void> expectPatFailure(
          Future<void> Function(
            _FakeProcess process,
            Map<String, Object?> hello,
          )
          drive, {
          required int frames,
          required List<String> calls,
        }) async {
          final process = _fake();
          final responder = _FakeResponder();
          final channel = _channel(
            process,
            responder,
            purpose: PluginOfflinePurpose.simulatedPat,
          );
          final opened = await _open(process, channel);
          await drive(process, opened.hello);
          await _expectProtocolFailure(opened.future, process, frames: frames);
          expect(responder.calls, calls);
        }

        await expectPatFailure(
          (process, hello) {
            _sendRequest(process, hello, 1, 'auth.poll');
            return Future<void>.value();
          },
          frames: 1,
          calls: const <String>[],
        );

        await expectPatFailure(
          (process, hello) {
            _sendRequest(process, hello, 1, 'catalog');
            return Future<void>.value();
          },
          frames: 1,
          calls: const <String>[],
        );

        await expectPatFailure(
          (process, hello) {
            _sendRequest(process, hello, 1, 'auth.identity');
            return Future<void>.value();
          },
          frames: 1,
          calls: const <String>[],
        );

        await expectPatFailure(
          (process, hello) async {
            _sendRequest(process, hello, 1, 'auth.exchange');
            await _waitFrame(process, 2);
            _sendComplete(process, hello, 2, _sessionData());
          },
          frames: 2,
          calls: const <String>['exchange'],
        );

        await expectPatFailure(
          (process, hello) async {
            _sendRequest(process, hello, 1, 'auth.exchange');
            await _waitFrame(process, 2);
            _sendComplete(process, hello, 2, <String, Object?>{
              ..._sessionData(),
              'identity': _identityData(),
            });
          },
          frames: 2,
          calls: const <String>['exchange'],
        );

        await expectPatFailure(
          (process, hello) async {
            _sendRequest(process, hello, 1, 'auth.exchange');
            await _waitFrame(process, 2);
            _sendRequest(process, hello, 2, 'auth.exchange');
          },
          frames: 2,
          calls: const <String>['exchange'],
        );

        await expectPatFailure(
          (process, hello) async {
            _sendRequest(process, hello, 1, 'auth.exchange');
            await _waitFrame(process, 2);
            _sendRequest(process, hello, 2, 'auth.identity');
            await _waitFrame(process, 3);
            _sendRequest(process, hello, 3, 'auth.identity');
          },
          frames: 3,
          calls: const <String>['exchange', 'identity'],
        );
      },
    );

    test(
      'rejects raw pat fields, missing identity and forged completion',
      () async {
        const secretPat = 'pt-fixture-secret-1';

        final requestProcess = _fake();
        final requestResponder = _FakeResponder();
        final requestChannel = _channel(
          requestProcess,
          requestResponder,
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final requestOpened = await _open(requestProcess, requestChannel);
        _sendRequest(
          requestProcess,
          requestOpened.hello,
          1,
          'auth.exchange',
          extra: const <String, Object?>{'pat': secretPat},
        );
        await _expectProtocolFailure(
          requestOpened.future,
          requestProcess,
          frames: 1,
        );
        expect(requestResponder.calls, isEmpty);

        final completeProcess = _fake();
        final completeChannel = _channel(
          completeProcess,
          _FakeResponder(),
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final completeOpened = await _openPatIdentity(
          completeProcess,
          completeChannel,
        );
        _sendComplete(
          completeProcess,
          completeOpened.hello,
          3,
          <String, Object?>{
            ..._sessionData(),
            'identity': _identityData(),
            'pat': secretPat,
          },
        );
        final completeError = await _expectFailure(
          completeOpened.future,
          PluginOfflineFailure.protocolFailed,
        );
        expect(completeError.toString(), isNot(contains(secretPat)));
        expect(completeProcess.frames, hasLength(3));
        expect(completeProcess.killCalled, isTrue);
        expect(completeProcess.inputClosed, isTrue);

        final missingProcess = _fake();
        final missingChannel = _channel(
          missingProcess,
          _FakeResponder(),
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final missingOpened = await _openPatIdentity(
          missingProcess,
          missingChannel,
        );
        _sendComplete(missingProcess, missingOpened.hello, 3, _sessionData());
        await _expectProtocolFailure(
          missingOpened.future,
          missingProcess,
          frames: 3,
        );

        final readyProcess = _fake();
        final readyChannel = _channel(
          readyProcess,
          _FakeResponder(),
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final readyFuture = readyChannel.run();
        final readyHello = await _waitHello(readyProcess);
        readyProcess.send(<String, Object?>{
          ..._readyFromHello(readyHello),
          'pat': secretPat,
        });
        final readyError = await _expectFailure(
          readyFuture,
          PluginOfflineFailure.handshakeFailed,
        );
        expect(readyError.toString(), isNot(contains(secretPat)));
        expect(readyProcess.frames, hasLength(1));
        expect(readyProcess.killCalled, isTrue);
      },
    );

    test(
      'sanitizes pat responder failures and invalid synthetic data',
      () async {
        final exchangeProcess = _fake();
        final exchangeChannel = _channel(
          exchangeProcess,
          _FakeResponder(
            exchange: () => throw StateError('secret-pat-exchange'),
          ),
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final exchangeOpened = await _open(exchangeProcess, exchangeChannel);
        _sendRequest(exchangeProcess, exchangeOpened.hello, 1, 'auth.exchange');
        var error = await _expectFailure(
          exchangeOpened.future,
          PluginOfflineFailure.responderFailed,
        );
        expect(error.message, 'The simulated offline responder failed.');
        expect(error.toString(), isNot(contains('secret')));
        expect(exchangeProcess.frames, hasLength(1));
        expect(exchangeProcess.killCalled, isTrue);

        final tokenProcess = _fake();
        final tokenChannel = _channel(
          tokenProcess,
          _FakeResponder(
            exchange: () => const PluginOfflineSyntheticSession(
              uid: 'fixture-user-1',
              expiresAtMillis: 123,
              syntheticToken: 'pt-fixture-token-1',
            ),
          ),
          purpose: PluginOfflinePurpose.simulatedPat,
        );
        final tokenOpened = await _open(tokenProcess, tokenChannel);
        _sendRequest(tokenProcess, tokenOpened.hello, 1, 'auth.exchange');
        error = await _expectFailure(
          tokenOpened.future,
          PluginOfflineFailure.responderFailed,
        );
        expect(error.toString(), isNot(contains('pt-fixture')));
        expect(tokenProcess.frames, hasLength(1));
        expect(tokenProcess.killCalled, isTrue);

        for (final identity in <PluginOfflineIdentity Function()>[
          () => throw StateError('secret-pat-identity'),
          () => const PluginOfflineIdentity(
            uid: 'other-user',
            label: 'Fixture 用户',
          ),
        ]) {
          final process = _fake();
          final channel = _channel(
            process,
            _FakeResponder(identity: identity),
            purpose: PluginOfflinePurpose.simulatedPat,
          );
          final opened = await _openPatExchanged(process, channel);
          _sendRequest(process, opened.hello, 2, 'auth.identity');
          error = await _expectFailure(
            opened.future,
            PluginOfflineFailure.responderFailed,
          );
          expect(error.toString(), isNot(contains('secret')));
          expect(process.frames, hasLength(2));
          expect(process.killCalled, isTrue);
        }
      },
    );

    test('cancels an active pat operation and drops late frames', () async {
      final process = _fake();
      final gate = Completer<PluginOfflineSyntheticSession>();
      final started = Completer<void>();
      final responder = _FakeResponder(
        exchange: () {
          if (!started.isCompleted) started.complete();
          return gate.future;
        },
      );
      final channel = _channel(
        process,
        responder,
        purpose: PluginOfflinePurpose.simulatedPat,
      );
      final opened = await _open(process, channel);
      _sendRequest(process, opened.hello, 1, 'auth.exchange');
      await started.future.timeout(const Duration(seconds: 1));
      channel.cancel();
      final error = await _expectFailure(
        opened.future,
        PluginOfflineFailure.cancelled,
      );
      expect(error.message, 'The offline plugin operation was cancelled.');
      expect(process.frames, hasLength(1));
      expect(process.killCalled, isTrue);
      expect(process.inputClosed, isTrue);
      gate.complete(_defaultSession);
      _sendRequest(process, opened.hello, 2, 'auth.identity');
      _sendComplete(process, opened.hello, 3, <String, Object?>{
        ..._sessionData(),
        'identity': _identityData(),
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(process.frames, hasLength(1));
    });
  });

  group('simulated catalog', () {
    test('runs one catalog request and accepts only the exact completed '
        'catalog', () async {
      final process = _fake();
      final responder = _FakeResponder();
      final channel = _channel(
        process,
        responder,
        purpose: PluginOfflinePurpose.simulatedCatalog,
        site: ModelPluginSite.qoderCn,
      );
      final opened = await _openCatalog(process, channel);
      _sendComplete(process, opened.hello, 2, _catalogData());
      final catalog = await opened.future as PluginOfflineCatalogResult;
      expect(catalog.site, ModelPluginSite.qoderCn);
      expect(
        catalog.models.map((model) => '${model.id}:${model.name}').toList(),
        <String>['fixture-model-1:Fixture 模型一', 'fixture-model-2:Fixture 模型二'],
      );
      expect(responder.calls, <String>['catalog']);
      expect(responder.sites, <ModelPluginSite>[ModelPluginSite.qoderCn]);
      expect(process.frames, hasLength(2));
      expect(process.killCalled, isTrue);
      expect(process.inputClosed, isTrue);
    });

    test(
      'sanitizes catalog responder failures and oversized responses',
      () async {
        Future<PluginOfflineException> expectCatalogFailure(
          _FakeResponder responder, {
          PluginOfflineFailure failure = PluginOfflineFailure.responderFailed,
          int maxFrameBytes = pluginOfflineDefaultMaxFrameBytes,
        }) async {
          final process = _fake();
          final channel = _channel(
            process,
            responder,
            purpose: PluginOfflinePurpose.simulatedCatalog,
            maxFrameBytes: maxFrameBytes,
          );
          final opened = await _open(process, channel);
          _sendRequest(process, opened.hello, 1, 'catalog');
          final error = await _expectFailure(opened.future, failure);
          expect(process.frames, hasLength(1));
          expect(process.killCalled, isTrue);
          expect(process.inputClosed, isTrue);
          return error;
        }

        var error = await expectCatalogFailure(
          _FakeResponder(
            catalog: () => throw StateError('secret-catalog-detail'),
          ),
        );
        expect(error.toString(), isNot(contains('secret')));

        final tooMany = List<PluginOfflineCatalogModel>.generate(
          pluginOfflineMaxCatalogModels + 1,
          (index) => PluginOfflineCatalogModel(
            id: 'model-$index',
            name: 'Model $index',
          ),
        );
        final invalidCatalogs = <PluginOfflineCatalog>[
          PluginOfflineCatalog(models: tooMany),
          const PluginOfflineCatalog(
            models: <PluginOfflineCatalogModel>[
              PluginOfflineCatalogModel(id: 'dup', name: 'One'),
              PluginOfflineCatalogModel(id: 'dup', name: 'Two'),
            ],
          ),
          const PluginOfflineCatalog(
            models: <PluginOfflineCatalogModel>[
              PluginOfflineCatalogModel(id: 'bad id', name: 'Bad'),
            ],
          ),
          const PluginOfflineCatalog(
            models: <PluginOfflineCatalogModel>[
              PluginOfflineCatalogModel(id: 'ok', name: ''),
            ],
          ),
          const PluginOfflineCatalog(
            models: <PluginOfflineCatalogModel>[
              PluginOfflineCatalogModel(id: 'ok', name: 'bad\u0001name'),
            ],
          ),
        ];
        for (final catalog in invalidCatalogs) {
          error = await expectCatalogFailure(
            _FakeResponder(catalog: () => catalog),
          );
          expect(error.message, 'The simulated offline responder failed.');
        }

        final bigModels = List<PluginOfflineCatalogModel>.generate(
          10,
          (index) => PluginOfflineCatalogModel(
            id: 'model-${index.toString().padLeft(4, '0')}-${'i' * 48}',
            name: '模型${index.toString().padLeft(4, '0')}-${'名' * 40}',
          ),
        );
        error = await expectCatalogFailure(
          _FakeResponder(
            catalog: () => PluginOfflineCatalog(models: bigModels),
          ),
          failure: PluginOfflineFailure.frameTooLarge,
          maxFrameBytes: pluginOfflineMinFrameBytes,
        );
        expect(
          error.message,
          'The offline plugin frame exceeded the size limit.',
        );
        expect(error.toString(), isNot(contains('模型')));
      },
    );

    test('reports a distinguishable catalog unavailable error code', () async {
      final process = _fake();
      final channel = _channel(
        process,
        _FakeResponder(),
        purpose: PluginOfflinePurpose.simulatedCatalog,
      );
      final opened = await _openCatalog(process, channel);
      process.send(<String, Object?>{
        'type': 'error',
        'id': opened.hello['id'],
        'code': 'catalog_unavailable',
      });
      final error = await _expectFailure(
        opened.future,
        PluginOfflineFailure.responderFailed,
        code: 'catalog_unavailable',
      );
      expect(error.message, 'The simulated offline responder failed.');
      expect(process.frames, hasLength(2));
      expect(process.killCalled, isTrue);
      expect(process.inputClosed, isTrue);
    });

    test(
      'rejects forged, extra, reordered or malformed catalog completions',
      () async {
        Future<void> expectCatalogCompleteFailure(
          Map<String, Object?> result, {
          Map<String, Object?> overrides = const {},
        }) async {
          final process = _fake();
          final channel = _channel(
            process,
            _FakeResponder(),
            purpose: PluginOfflinePurpose.simulatedCatalog,
          );
          final opened = await _openCatalog(process, channel);
          _sendComplete(process, opened.hello, 2, result, overrides: overrides);
          await _expectProtocolFailure(opened.future, process, frames: 2);
        }

        final defaultModels = _catalogData()['models'] as List<Object?>;
        final cases = <Map<String, Object?>>[
          <String, Object?>{
            'models': <Object?>[
              ...defaultModels,
              <String, Object?>{'id': 'extra', 'name': 'Extra'},
            ],
          },
          <String, Object?>{
            'models': <Object?>[...defaultModels.reversed],
          },
          <String, Object?>{
            'models': <Object?>[
              <String, Object?>{'id': 'fixture-model-1', 'name': '改名'},
              defaultModels[1],
            ],
          },
          <String, Object?>{
            'models': <Object?>[
              <String, Object?>{
                'id': 'fixture-model-1',
                'name': 'Fixture 模型一',
                'extra': true,
              },
              defaultModels[1],
            ],
          },
          <String, Object?>{'models': defaultModels, 'site': 'qoder'},
          <String, Object?>{'models': 'not-a-list'},
          <String, Object?>{},
        ];
        for (final result in cases) {
          await expectCatalogCompleteFailure(result);
        }
        await expectCatalogCompleteFailure(
          _catalogData(),
          overrides: <String, Object?>{'seq': 1},
        );
      },
    );

    test('rejects catalog frames with extra fields or arbitrary ops', () async {
      for (final extra in <Map<String, Object?>>[
        <String, Object?>{'url': 'https://example.invalid/'},
        <String, Object?>{
          'headers': <String, Object?>{'x': 'y'},
        },
        <String, Object?>{'redirect': 'manual'},
      ]) {
        final process = _fake();
        final responder = _FakeResponder();
        final channel = _channel(
          process,
          responder,
          purpose: PluginOfflinePurpose.simulatedCatalog,
        );
        final opened = await _open(process, channel);
        _sendRequest(process, opened.hello, 1, 'catalog', extra: extra);
        await _expectProtocolFailure(opened.future, process, frames: 1);
        expect(responder.calls, isEmpty);
      }
    });
  });

  group('framing, timeout, cancellation and cleanup', () {
    test('reassembles fragmented UTF-8 frames and CRLF line endings', () async {
      final process = _fake();
      final responder = _FakeResponder();
      final channel = _channel(
        process,
        responder,
        purpose: PluginOfflinePurpose.simulatedCatalog,
      );
      final future = channel.run();
      final hello = await _waitHello(process);
      _sendChunked(process, _frameLine(_readyFromHello(hello), crlf: true), 2);
      _sendRequest(process, hello, 1, 'catalog');
      final response = await _waitFrame(process, 2);
      expect(response['data'], _catalogData());
      _sendChunked(
        process,
        _frameLine(_completeFrame(hello, 2, _catalogData()), crlf: true),
        3,
      );
      final result = await future as PluginOfflineCatalogResult;
      expect(result.models, hasLength(2));
      expect(result.models.first.name, 'Fixture 模型一');
      expect(result.models.last.name, 'Fixture 模型二');
      expect(process.killCalled, isTrue);
    });

    test('rejects invalid UTF-8, malformed JSON, empty lines and unknown '
        'frames', () async {
      Future<void> expectInvalidFrame(
        List<int> bytes, {
        bool handshake = false,
        PluginOfflineFailure failure = PluginOfflineFailure.protocolFailed,
        int frames = 1,
      }) async {
        final process = _fake();
        final channel = _channel(process, _FakeResponder());
        final future = channel.run();
        final hello = await _waitHello(process);
        if (!handshake) _sendReady(process, hello);
        process.sendRaw(bytes);
        final error = await _expectFailure(future, failure);
        expect(error.message, isNot(contains('secret')));
        expect(process.frames, hasLength(frames));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
      }

      await expectInvalidFrame(utf8.encode('not json\n'));
      await expectInvalidFrame(<int>[0xff, 0xfe, 0x0a]);
      await expectInvalidFrame(utf8.encode('[1,2,3]\n'));
      await expectInvalidFrame(utf8.encode('\n'));
      final process = _fake();
      final channel = _channel(process, _FakeResponder());
      final future = channel.run();
      final hello = await _waitHello(process);
      _sendReady(process, hello);
      process.send(_readyFromHello(hello));
      await _expectProtocolFailure(future, process, frames: 1);
      await expectInvalidFrame(
        utf8.encode('secret malformed\n'),
        handshake: true,
        failure: PluginOfflineFailure.handshakeFailed,
      );
    });

    test(
      'rejects oversized frames before decoding and kills the process',
      () async {
        final lineProcess = _fake();
        final lineChannel = _channel(
          lineProcess,
          _FakeResponder(),
          maxFrameBytes: pluginOfflineMinFrameBytes,
        );
        final lineFuture = lineChannel.run();
        final lineHello = await _waitHello(lineProcess);
        _sendReady(lineProcess, lineHello);
        lineProcess.sendRaw(<int>[
          ...List<int>.filled(pluginOfflineMinFrameBytes + 1, 0x61),
          0x0a,
        ]);
        final lineError = await _expectFailure(
          lineFuture,
          PluginOfflineFailure.frameTooLarge,
        );
        expect(lineError.message, contains('size limit'));
        expect(lineProcess.frames, hasLength(1));
        expect(lineProcess.killCalled, isTrue);

        final partialProcess = _fake();
        final partialChannel = _channel(
          partialProcess,
          _FakeResponder(),
          maxFrameBytes: pluginOfflineMinFrameBytes,
        );
        final partialFuture = partialChannel.run();
        final partialHello = await _waitHello(partialProcess);
        _sendReady(partialProcess, partialHello);
        partialProcess.sendRaw(
          List<int>.filled(pluginOfflineMinFrameBytes + 1, 0x61),
        );
        await _expectFailure(partialFuture, PluginOfflineFailure.frameTooLarge);
        expect(partialProcess.frames, hasLength(1));
        expect(partialProcess.killCalled, isTrue);
      },
    );

    test(
      'times out the total operation and drops late responder callbacks',
      () async {
        final silentProcess = _fake();
        final silentChannel = _channel(
          silentProcess,
          _FakeResponder(),
          timeout: const Duration(milliseconds: 60),
        );
        final silentFuture = silentChannel.run();
        await _waitHello(silentProcess);
        final silentError = await _expectFailure(
          silentFuture,
          PluginOfflineFailure.timeout,
        );
        expect(silentError.message, 'The offline plugin operation timed out.');
        expect(silentProcess.frames, hasLength(1));
        expect(silentProcess.killCalled, isTrue);
        expect(silentProcess.inputClosed, isTrue);

        final process = _fake();
        final gate = Completer<PluginOfflinePollStatus>();
        final pollStarted = Completer<void>();
        final responder = _FakeResponder(
          poll: (_) {
            if (!pollStarted.isCompleted) pollStarted.complete();
            return gate.future;
          },
        );
        final channel = _channel(
          process,
          responder,
          timeout: const Duration(milliseconds: 80),
        );
        final opened = await _open(process, channel);
        _sendRequest(process, opened.hello, 1, 'auth.poll');
        await pollStarted.future.timeout(const Duration(seconds: 1));
        final error = await _expectFailure(
          opened.future,
          PluginOfflineFailure.timeout,
        );
        expect(error.message, 'The offline plugin operation timed out.');
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
        gate.complete(PluginOfflinePollStatus.approved);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(process.frames, hasLength(1));
      },
    );

    test(
      'cancels active work, reclaims the process and ignores late frames',
      () async {
        final process = _fake();
        final gate = Completer<PluginOfflinePollStatus>();
        final pollStarted = Completer<void>();
        final responder = _FakeResponder(
          poll: (_) {
            if (!pollStarted.isCompleted) pollStarted.complete();
            return gate.future;
          },
        );
        final channel = _channel(process, responder);
        final opened = await _open(process, channel);
        _sendRequest(process, opened.hello, 1, 'auth.poll');
        await pollStarted.future.timeout(const Duration(seconds: 1));
        channel.cancel();
        final error = await _expectFailure(
          opened.future,
          PluginOfflineFailure.cancelled,
        );
        expect(error.message, 'The offline plugin operation was cancelled.');
        expect(process.frames, hasLength(1));
        expect(process.killCalled, isTrue);
        expect(process.inputClosed, isTrue);
        gate.complete(PluginOfflinePollStatus.approved);
        _sendRequest(process, opened.hello, 2, 'auth.exchange');
        _sendComplete(process, opened.hello, 3, _sessionData());
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(process.frames, hasLength(1));
      },
    );

    test(
      'fails on process exit, drains stderr and never forwards it',
      () async {
        final exitProcess = _fake();
        final exitChannel = _channel(exitProcess, _FakeResponder());
        final opened = await _open(exitProcess, exitChannel);
        exitProcess.sendStderr('SECRET STACK fixture-user-text');
        exitProcess.crash(3);
        final error = await _expectFailure(
          opened.future,
          PluginOfflineFailure.processExited,
        );
        expect(error.message, 'The offline plugin host exited unexpectedly.');
        expect(error.toString(), isNot(contains('SECRET')));
        expect(error.toString(), isNot(contains('fixture-user-text')));
        expect(exitProcess.frames, hasLength(1));
        expect(exitProcess.killCalled, isTrue);
        expect(exitProcess.inputClosed, isTrue);

        final noisyProcess = _fake();
        final noisyChannel = _channel(
          noisyProcess,
          _FakeResponder(),
          purpose: PluginOfflinePurpose.simulatedCatalog,
        );
        final noisyOpened = await _open(noisyProcess, noisyChannel);
        noisyProcess.sendStderr('secret-stderr-line\n' * 4000);
        noisyProcess.sendStderr('final-secret\n');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        _sendRequest(noisyProcess, noisyOpened.hello, 1, 'catalog');
        await _waitFrame(noisyProcess, 2);
        _sendComplete(noisyProcess, noisyOpened.hello, 2, _catalogData());
        final result = await noisyOpened.future as PluginOfflineCatalogResult;
        expect(result.models, hasLength(2));
        expect(noisyProcess.stderrBytes, greaterThan(60 * 1024));
        expect(noisyProcess.killCalled, isTrue);
      },
    );

    test(
      'cleans up and sanitizes synchronous initialization failures',
      () async {
        for (final mode in <String>['stdout', 'stderr', 'exitCode']) {
          final process = _fake();
          if (mode == 'stdout') process.throwOnStdout = true;
          if (mode == 'stderr') process.throwOnStderr = true;
          if (mode == 'exitCode') process.throwOnExitCode = true;
          final channel = _channel(process, _FakeResponder());
          final error = await _expectFailure(
            channel.run(),
            PluginOfflineFailure.initializationFailed,
          );
          expect(
            error.message,
            'The offline plugin channel could not be initialized.',
          );
          expect(error.toString(), isNot(contains('SECRET')));
          expect(process.frames, isEmpty);
          expect(process.writes, isEmpty);
          expect(process.killCalls, 1);
          expect(process.closeInputCalls, 1);
          if (mode != 'stdout') {
            await _waitUntil(() => process.stdoutCancelled);
          }
          if (mode == 'exitCode') {
            await _waitUntil(() => process.stderrCancelled);
          }
        }
      },
    );

    test(
      'cancel before run reclaims once immediately and run returns cancelled',
      () async {
        final process = _fake();
        final channel = _channel(process, _FakeResponder());
        channel.cancel();
        expect(process.killCalls, 1);
        expect(process.closeInputCalls, 1);
        channel.cancel();
        expect(process.killCalls, 1);
        expect(process.closeInputCalls, 1);

        final error = await _expectFailure(
          channel.run(),
          PluginOfflineFailure.cancelled,
        );
        expect(error.message, 'The offline plugin operation was cancelled.');
        await _expectFailure(channel.run(), PluginOfflineFailure.cancelled);
        channel.cancel();
        expect(process.killCalls, 1);
        expect(process.closeInputCalls, 1);
        expect(process.frames, isEmpty);
        expect(process.writes, isEmpty);
      },
    );
  });

  group('real Node fixture process', () {
    final rawNode = Platform.environment['BAOCODE_TEST_NODE']?.trim();
    final testNode = rawNode == null || rawNode.isEmpty ? null : rawNode;
    final repoRoot = Directory.current.path;
    final fixtureScript = p.normalize(
      p.join(
        repoRoot,
        'test',
        'models',
        'plugins',
        'fixtures',
        'offline-host.mjs',
      ),
    );

    setUpAll(() {
      if (testNode == null) return;
      expect(
        p.isAbsolute(testNode),
        isTrue,
        reason: 'BAOCODE_TEST_NODE must be an absolute executable path.',
      );
      expect(File(testNode).existsSync(), isTrue);
      expect(File(fixtureScript).existsSync(), isTrue);
    });

    Future<({_SpawnedProcess process, Directory workDirectory})>
    launchFixture() async {
      final workDirectory = await Directory.systemTemp.createTemp(
        'baocode-offline-channel-test-',
      );
      final process = await _spawnFixture(
        testNode!,
        fixtureScript,
        workDirectory,
      );
      final wrapped = _SpawnedProcess(process);
      addTearDown(() async {
        try {
          process.kill();
        } on Object {
          // Already gone.
        }
        try {
          await wrapped.exitCode.timeout(const Duration(seconds: 5));
        } on Object {
          // Best effort reap.
        }
        try {
          await workDirectory.delete(recursive: true);
        } on FileSystemException {
          // Best effort cleanup.
        }
      });
      return (process: wrapped, workDirectory: workDirectory);
    }

    test(
      'authenticates with pending then approved polls over the real fixture',
      () async {
        final launched = await launchFixture();
        final responder = _FakeResponder(
          poll: (pollIndex) => pollIndex == 1
              ? PluginOfflinePollStatus.pending
              : PluginOfflinePollStatus.approved,
        );
        final channel = PluginOfflineChannel(
          process: launched.process,
          site: ModelPluginSite.qoder,
          package: _defaultPackage,
          purpose: PluginOfflinePurpose.simulatedAuth,
          responder: responder,
          timeout: const Duration(seconds: 10),
          pollInterval: const Duration(milliseconds: 10),
          maxPolls: 3,
        );
        final result = await channel.run() as PluginOfflineAuthResult;
        expect(result.site, ModelPluginSite.qoder);
        expect(result.uid, _defaultSession.uid);
        expect(result.syntheticToken, _defaultSession.syntheticToken);
        expect(result.identity?.uid, _defaultIdentity.uid);
        expect(result.identity?.label, _defaultIdentity.label);
        expect(responder.calls, <String>[
          'poll',
          'poll',
          'exchange',
          'identity',
        ]);
        expect(responder.pollIndexes, <int>[1, 2]);
        expect(launched.process.killed, isTrue);
        await launched.process.exitCode.timeout(const Duration(seconds: 5));
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'lists models with the catalog purpose over the real fixture',
      () async {
        final launched = await launchFixture();
        final responder = _FakeResponder();
        final channel = PluginOfflineChannel(
          process: launched.process,
          site: ModelPluginSite.qoderCn,
          package: _defaultPackage,
          purpose: PluginOfflinePurpose.simulatedCatalog,
          responder: responder,
          timeout: const Duration(seconds: 10),
        );
        final result = await channel.run() as PluginOfflineCatalogResult;
        expect(result.site, ModelPluginSite.qoderCn);
        expect(
          result.models.map((model) => '${model.id}:${model.name}').toList(),
          <String>[
            'fixture-model-1:Fixture 模型一',
            'fixture-model-2:Fixture 模型二',
          ],
        );
        expect(responder.calls, <String>['catalog']);
        expect(launched.process.killed, isTrue);
        await launched.process.exitCode.timeout(const Duration(seconds: 5));
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'fixture rejects the v1 handshake with version_mismatch',
      () async {
        final workDirectory = await Directory.systemTemp.createTemp(
          'baocode-offline-channel-v1-test-',
        );
        final process = await _spawnFixture(
          testNode!,
          fixtureScript,
          workDirectory,
        );
        addTearDown(() async {
          try {
            process.kill();
          } on Object {
            // Already gone.
          }
          try {
            await process.exitCode.timeout(const Duration(seconds: 5));
          } on Object {
            // Best effort reap.
          }
          try {
            await workDirectory.delete(recursive: true);
          } on FileSystemException {
            // Best effort cleanup.
          }
        });
        unawaited(process.stderr.drain<void>());
        final line = process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 5));
        process.stdin.write(
          '${jsonEncode(<String, Object?>{'type': 'hello', 'id': 'legacy-id', 'protocol': pluginOfflineProtocol, 'protocolVersion': 1})}\n',
        );
        await process.stdin.flush();
        final frame = (jsonDecode(await line) as Map).cast<String, Object?>();
        expect(frame, <String, Object?>{
          'type': 'error',
          'id': 'legacy-id',
          'code': 'version_mismatch',
        });
        await process.stdin.close();
        expect(await process.exitCode.timeout(const Duration(seconds: 5)), 0);
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );
  });
}
