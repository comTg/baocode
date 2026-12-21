import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/plugins/plugin_preview_host.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _fixtureVersion = '0.0.1';
const _nodeSkip =
    'Set BAOCODE_TEST_NODE to an absolute Node executable to run the self-written fixture.';

Matcher _failure(ModelPluginFailure failure) => isA<ModelPluginException>()
    .having((error) => error.failure, 'failure', failure);

Map<String, Object?> _asMap(Object? value) =>
    (value as Map).cast<String, Object?>();

class _TempHostPaths {
  _TempHostPaths(this.root);

  final Directory root;

  String get hostScript => p.join(root.path, 'host.mjs');
  String get packageDirectory => p.join(root.path, 'plugin');

  static Future<_TempHostPaths> create() async {
    final root = await Directory.systemTemp.createTemp(
      'baocode-preview-host-test-',
    );
    final paths = _TempHostPaths(root);
    await File(paths.hostScript).writeAsString('// fake bundled host\n');
    await Directory(paths.packageDirectory).create();
    return paths;
  }

  Future<void> dispose() async {
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup.
    }
  }
}

class _FakeSession implements ModelPluginProcess {
  _FakeSession(this.spec, this.onFrame);

  final ModelPluginProcessSpec spec;
  final void Function(_FakeSession session, Map<String, Object?> frame) onFrame;
  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final Completer<int> _exit = Completer<int>();
  final List<int> _input = <int>[];
  final List<Map<String, Object?>> frames = <Map<String, Object?>>[];
  bool inputClosed = false;
  bool killed = false;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  Future<void> write(List<int> bytes) async {
    for (final byte in bytes) {
      if (byte != 0x0a) {
        _input.add(byte);
        continue;
      }
      final line = utf8.decode(_input);
      _input.clear();
      if (line.trim().isEmpty) continue;
      final frame = _asMap(jsonDecode(line));
      frames.add(frame);
      onFrame(this, frame);
    }
  }

  @override
  Future<void> closeInput() async {
    if (inputClosed) return;
    inputClosed = true;
    if (!_exit.isCompleted) _exit.complete(0);
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void kill() {
    killed = true;
    if (!_exit.isCompleted) _exit.complete(-9);
  }

  void send(Map<String, Object?> frame) {
    if (_stdout.isClosed) return;
    _stdout.add(utf8.encode('${jsonEncode(frame)}\n'));
  }
}

class _FakeLauncher implements ModelPluginLauncher {
  _FakeLauncher(this.onFrame);

  final void Function(_FakeSession session, Map<String, Object?> frame) onFrame;
  final List<_FakeSession> sessions = <_FakeSession>[];

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    final session = _FakeSession(spec, onFrame);
    sessions.add(session);
    return session;
  }
}

class _SpawnLauncher implements ModelPluginLauncher {
  final List<ModelPluginProcessSpec> specs = <ModelPluginProcessSpec>[];

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    specs.add(spec);
    final process = await Process.start(
      spec.nodeExecutable,
      spec.arguments,
      workingDirectory: spec.workingDirectory,
      environment: spec.environment,
      includeParentEnvironment: false,
      runInShell: false,
    );
    return ModelPluginProcess.fromProcess(process);
  }
}

void _sendReady(_FakeSession session, Map<String, Object?> hello) {
  session.send({
    'type': 'ready',
    'id': hello['id'],
    'protocol': modelPluginProtocol,
    'protocolVersion': modelPluginProtocolVersion,
    'site': session.spec.site.wireName,
    'package': modelPluginPackageName,
    'packageVersion': session.spec.packageVersion,
  });
}

void _readyAndEnd(_FakeSession session, Map<String, Object?> frame) {
  if (frame['type'] == 'hello') _sendReady(session, frame);
  if (frame['type'] == 'chat') {
    session.send({'type': 'end', 'id': frame['id']});
  }
}

ModelPluginHost _fakeHost(
  _TempHostPaths paths, {
  required ModelPluginSite site,
  ModelPluginLauncher? launcher,
}) => ModelPluginHost(
  nodeExecutable: p.join(
    paths.root.path,
    Platform.isWindows ? 'node.exe' : 'node',
  ),
  hostScriptPath: paths.hostScript,
  packageDirectory: paths.packageDirectory,
  packageVersion: _fixtureVersion,
  site: site,
  launcher: launcher,
  handshakeTimeout: const Duration(seconds: 2),
  requestTimeout: const Duration(seconds: 2),
  idleTimeout: const Duration(seconds: 60),
  closeGrace: const Duration(milliseconds: 100),
);

ModelPluginHost _fixtureHost({
  required String nodeExecutable,
  required String hostScript,
  required String packageDirectory,
  required ModelPluginSite site,
  required ModelPluginLauncher launcher,
}) => ModelPluginHost(
  nodeExecutable: nodeExecutable,
  hostScriptPath: hostScript,
  packageDirectory: packageDirectory,
  packageVersion: _fixtureVersion,
  site: site,
  launcher: launcher,
  accountId: '',
  handshakeTimeout: const Duration(seconds: 15),
  requestTimeout: const Duration(seconds: 15),
  idleTimeout: const Duration(seconds: 60),
  closeGrace: const Duration(milliseconds: 500),
);

PluginPreviewRequest _request(
  ModelPluginSite site,
  String model, {
  Map<String, Object?>? body,
}) => PluginPreviewRequest(
  site: site,
  model: model,
  body:
      body ??
      <String, Object?>{
        'model': model,
        'stream': true,
        'messages': <Map<String, Object?>>[
          {'role': 'user', 'content': '你好'},
        ],
      },
);

Future<void> _waitUntil(bool Function() condition, {int tries = 300}) async {
  for (var i = 0; i < tries; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

List<Map<String, Object?>> _parseSse(List<int> bytes) {
  final text = utf8.decode(bytes);
  final events = <Map<String, Object?>>[];
  for (final line in const LineSplitter().convert(text)) {
    if (line.isEmpty) continue;
    expect(line.startsWith('data: '), isTrue, reason: line);
    final payload = line.substring(6);
    if (payload == '[DONE]') continue;
    events.add(_asMap(jsonDecode(payload)));
  }
  return events;
}

List<String> _contentDeltas(List<Map<String, Object?>> events) => [
  for (final event in events)
    for (final rawChoice in event['choices'] as List? ?? const [])
      if (_asMap(
            _asMap(rawChoice)['delta'] ?? const <String, Object?>{},
          )['content']
          case final String text)
        text,
];

String _contentText(List<Map<String, Object?>> events) =>
    _contentDeltas(events).join();

List<String> _finishReasons(List<Map<String, Object?>> events) => [
  for (final event in events)
    for (final rawChoice in event['choices'] as List? ?? const [])
      if (_asMap(rawChoice)['finish_reason'] case final String reason) reason,
];

List<Map<String, Object?>> _toolCalls(List<Map<String, Object?>> events) => [
  for (final event in events)
    for (final rawChoice in event['choices'] as List? ?? const [])
      for (final rawCall
          in _asMap(rawChoice)['delta'] is Map
              ? (_asMap(_asMap(rawChoice)['delta'])['tool_calls'] as List? ??
                    const [])
              : const [])
        _asMap(rawCall),
];

Map<String, Object?>? _usage(List<Map<String, Object?>> events) {
  for (final event in events) {
    final usage = event['usage'];
    if (usage != null) return _asMap(usage);
  }
  return null;
}

int _indexOfBytes(List<int> bytes, List<int> needle) {
  for (var i = 0; i + needle.length <= bytes.length; i++) {
    var matches = true;
    for (var j = 0; j < needle.length; j++) {
      if (bytes[i + j] != needle[j]) {
        matches = false;
        break;
      }
    }
    if (matches) return i;
  }
  return -1;
}

Future<List<int>> _readBytes(Stream<List<int>> stream) async {
  final chunks = await stream.toList().timeout(const Duration(seconds: 15));
  return <int>[for (final chunk in chunks) ...chunk];
}

typedef _SegmentedStream = ({
  List<List<int>> chunks,
  List<int> bytes,
  int firstContentChunk,
  int tailContentChunk,
});

Future<_SegmentedStream> _readSegmented(Stream<List<int>> stream) async {
  final chunks = <List<int>>[];
  final bytes = <int>[];
  final done = Completer<void>();
  int? firstContentChunk;
  int? tailContentChunk;
  var tailVisibleAtFirst = false;
  final subscription = stream.listen(
    (chunk) {
      chunks.add(chunk);
      bytes.addAll(chunk);
      final text = utf8.decode(bytes, allowMalformed: true);
      if (firstContentChunk == null && text.contains('模拟首段')) {
        firstContentChunk = chunks.length - 1;
        tailVisibleAtFirst = text.contains('，模拟结束。');
      }
      if (tailContentChunk == null && text.contains('，模拟结束。')) {
        tailContentChunk = chunks.length - 1;
      }
    },
    onError: (Object error, StackTrace stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: () {
      if (!done.isCompleted) done.complete();
    },
  );
  await done.future.timeout(const Duration(seconds: 15));
  await subscription.cancel();
  final firstChunk = firstContentChunk;
  final tailChunk = tailContentChunk;
  if (firstChunk == null || tailChunk == null) {
    throw StateError('Expected the fixture to stream both text segments.');
  }
  if (tailVisibleAtFirst || tailChunk <= firstChunk) {
    throw StateError('Expected the tail segment after the first segment.');
  }
  return (
    chunks: chunks,
    bytes: bytes,
    firstContentChunk: firstChunk,
    tailContentChunk: tailChunk,
  );
}

class _LoopbackHttp extends HttpOverrides {}

Future<({int status, String text, List<Map<String, Object?>> data})> _post(
  Uri url,
  Map<String, Object?> body,
) async {
  expect(url.scheme, 'http');
  expect(url.host, InternetAddress.loopbackIPv4.address);
  final client = _LoopbackHttp().createHttpClient(null)
    ..findProxy = (_) => 'DIRECT';
  try {
    final request = await client.postUrl(url);
    request.followRedirects = false;
    request.headers
      ..set('authorization', 'Bearer tok')
      ..set('x-claude-code-request-class', 'main')
      ..contentType = ContentType.json;
    request.write(jsonEncode(body));
    final response = await request.close();
    final text = await utf8.decodeStream(response);
    return (
      status: response.statusCode,
      text: text,
      data: [
        for (final line in const LineSplitter().convert(text))
          if (line.startsWith('data: ') && line.trim() != 'data: [DONE]')
            _asMap(jsonDecode(line.substring(6))),
      ],
    );
  } finally {
    client.close(force: true);
  }
}

void main() {
  final rawNode = Platform.environment['BAOCODE_TEST_NODE']?.trim();
  final testNode = rawNode == null || rawNode.isEmpty ? null : rawNode;
  final repoRoot = Directory.current.path;
  final hostScript = p.normalize(
    p.join(repoRoot, 'assets', 'model_plugins', 'host.mjs'),
  );
  final fixtureDirectory = p.normalize(
    p.join(
      repoRoot,
      'test',
      'models',
      'plugins',
      'fixtures',
      'preview-chat-plugin',
    ),
  );

  group('响应器边界与生命周期', () {
    test('拒绝站点不匹配或跨站共用的 host，缺失站点或无 launcher 时 fail closed', () async {
      final paths = await _TempHostPaths.create();
      addTearDown(paths.dispose);
      final qoder = _fakeHost(paths, site: ModelPluginSite.qoder);
      final cn = _fakeHost(paths, site: ModelPluginSite.qoderCn);
      addTearDown(qoder.close);
      addTearDown(cn.close);

      expect(
        () => PluginPreviewHostResponder(hosts: {ModelPluginSite.qoder: cn}),
        throwsArgumentError,
      );
      expect(
        () => PluginPreviewHostResponder(
          hosts: {ModelPluginSite.qoder: qoder, ModelPluginSite.qoderCn: qoder},
        ),
        throwsArgumentError,
      );

      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: qoder},
      );
      addTearDown(responder.close);
      await expectLater(
        responder
            .respond(_request(ModelPluginSite.qoderCn, 'fixture-cn-chat'))
            .toList(),
        throwsA(_failure(ModelPluginFailure.isolationUnavailable)),
      );
      expect(qoder.isRunning, isFalse);
      await expectLater(
        responder
            .respond(_request(ModelPluginSite.qoder, 'fixture-chat'))
            .toList(),
        throwsA(_failure(ModelPluginFailure.isolationUnavailable)),
      );
      expect(qoder.isRunning, isFalse);
    });

    test('拒绝模型不一致或非流式请求，且不启动宿主', () async {
      final paths = await _TempHostPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher(_readyAndEnd);
      final host = _fakeHost(
        paths,
        site: ModelPluginSite.qoder,
        launcher: launcher,
      );
      addTearDown(host.close);
      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: host},
      );
      addTearDown(responder.close);

      await expectLater(
        responder
            .respond(
              _request(
                ModelPluginSite.qoder,
                'fixture-chat',
                body: {
                  'model': 'fixture-cn-chat',
                  'stream': true,
                  'messages': const [],
                },
              ),
            )
            .toList(),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      await expectLater(
        responder
            .respond(
              _request(
                ModelPluginSite.qoder,
                'fixture-chat',
                body: {
                  'model': 'fixture-chat',
                  'stream': false,
                  'messages': const [],
                },
              ),
            )
            .toList(),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      await expectLater(
        responder
            .respond(
              _request(
                ModelPluginSite.qoder,
                'fixture-chat',
                body: {'model': 'fixture-chat', 'messages': const []},
              ),
            )
            .toList(),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(launcher.sessions, isEmpty);
      expect(host.isRunning, isFalse);
    });

    test('只转发白名单 Chat 字段，未监听不启动，监听后才启动', () async {
      final paths = await _TempHostPaths.create();
      addTearDown(paths.dispose);
      Map<String, Object?>? forwarded;
      final launcher = _FakeLauncher((session, frame) {
        if (frame['type'] == 'hello') _sendReady(session, frame);
        if (frame['type'] == 'chat') {
          forwarded = _asMap(frame['body']);
          session.send({'type': 'end', 'id': frame['id']});
        }
      });
      final host = _fakeHost(
        paths,
        site: ModelPluginSite.qoder,
        launcher: launcher,
      );
      addTearDown(host.close);
      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: host},
      );
      addTearDown(responder.close);

      final body = <String, Object?>{
        'model': 'fixture-chat',
        'stream': true,
        'messages': <Map<String, Object?>>[
          {'role': 'user', 'content': '你好'},
        ],
        'max_tokens': 64,
        'temperature': 0.3,
        'top_p': 0.9,
        'tools': <Map<String, Object?>>[
          {
            'type': 'function',
            'function': {'name': 'preview_echo'},
          },
        ],
        'tool_choice': 'auto',
        'stream_options': {'include_usage': true},
        'reasoning_effort': 'high',
        'user': 'fixture-user',
        'url': 'http://127.0.0.1:9/v1',
        'base_url': 'http://127.0.0.1:9/v1',
        'baseUrl': 'http://127.0.0.1:9/v1',
        'endpoint': 'http://127.0.0.1:9/v1',
        'headers': {'authorization': 'Bearer secret'},
        'authorization': 'Bearer secret',
        'api_key': 'sk-secret',
        'apiKey': 'sk-secret',
        'credentials': {'token': 'secret'},
        'site': 'qoder-cn',
        'metadata': {'user_id': 'secret-session'},
      };
      final stream = responder.respond(
        _request(ModelPluginSite.qoder, 'fixture-chat', body: body),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(launcher.sessions, isEmpty);
      expect(host.isRunning, isFalse);

      expect(await stream.toList(), isEmpty);
      expect(launcher.sessions, hasLength(1));
      expect(host.isRunning, isTrue);
      final sent = forwarded!;
      expect(
        sent.keys,
        unorderedEquals({
          'model',
          'stream',
          'messages',
          'max_tokens',
          'temperature',
          'top_p',
          'tools',
          'tool_choice',
          'stream_options',
          'reasoning_effort',
        }),
      );
      expect(sent['model'], 'fixture-chat');
      expect(sent['stream'], isTrue);
      for (final control in [
        'user',
        'url',
        'base_url',
        'baseUrl',
        'endpoint',
        'headers',
        'authorization',
        'api_key',
        'apiKey',
        'credentials',
        'site',
        'metadata',
      ]) {
        expect(sent.containsKey(control), isFalse, reason: control);
      }
    });

    test('插件错误脱敏透传且不重发', () async {
      final paths = await _TempHostPaths.create();
      addTearDown(paths.dispose);
      var chats = 0;
      final launcher = _FakeLauncher((session, frame) {
        if (frame['type'] == 'hello') _sendReady(session, frame);
        if (frame['type'] == 'chat') {
          chats++;
          session.send({
            'type': 'error',
            'id': frame['id'],
            'code': 'upstream_error',
            'message': 'secret stack fixture-user-text',
          });
        }
      });
      final host = _fakeHost(
        paths,
        site: ModelPluginSite.qoder,
        launcher: launcher,
      );
      addTearDown(host.close);
      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: host},
      );
      addTearDown(responder.close);

      await expectLater(
        responder
            .respond(_request(ModelPluginSite.qoder, 'fixture-chat'))
            .toList(),
        throwsA(
          isA<ModelPluginException>()
              .having(
                (error) => error.failure,
                'failure',
                ModelPluginFailure.requestFailed,
              )
              .having((error) => error.code, 'code', 'upstream_error')
              .having(
                (error) => error.message,
                'message',
                isNot(contains('secret')),
              )
              .having(
                (error) => error.message,
                'message',
                isNot(contains('fixture-user-text')),
              ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(chats, 1);
      expect(host.isRunning, isTrue);
    });

    test('背压暂停 ack、取消后不重发', () async {
      final paths = await _TempHostPaths.create();
      addTearDown(paths.dispose);
      var chatId = '';
      final acknowledged = <int>[];
      final cancelled = <String>[];
      final launcher = _FakeLauncher((session, frame) {
        switch (frame['type']) {
          case 'hello':
            _sendReady(session, frame);
          case 'chat':
            chatId = frame['id'] as String;
            session.send({
              'type': 'chunk',
              'id': chatId,
              'seq': 1,
              'b64': base64.encode(utf8.encode('one')),
            });
          case 'ack':
            final seq = frame['seq'] as int;
            acknowledged.add(seq);
            if (seq == 1) {
              session.send({
                'type': 'chunk',
                'id': chatId,
                'seq': 2,
                'b64': base64.encode(utf8.encode('two')),
              });
            } else {
              session.send({'type': 'end', 'id': chatId});
            }
          case 'cancel':
            cancelled.add(frame['id'] as String);
        }
      });
      final host = _fakeHost(
        paths,
        site: ModelPluginSite.qoder,
        launcher: launcher,
      );
      addTearDown(host.close);
      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: host},
      );
      addTearDown(responder.close);

      final received = <int>[];
      final first = Completer<void>();
      final errors = <Object>[];
      late final StreamSubscription<List<int>> subscription;
      subscription = responder
          .respond(_request(ModelPluginSite.qoder, 'fixture-chat'))
          .listen((chunk) {
            final wasEmpty = received.isEmpty;
            received.addAll(chunk);
            if (wasEmpty) {
              first.complete();
              subscription.pause();
            } else if (utf8.decode(received) == 'onetwo') {
              unawaited(subscription.cancel());
            }
          }, onError: (Object error, StackTrace stack) => errors.add(error));
      await first.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(acknowledged, isEmpty);
      expect(
        launcher.sessions.single.frames.where((f) => f['type'] == 'ack'),
        isEmpty,
      );
      subscription.resume();
      await _waitUntil(() => cancelled.isNotEmpty);
      expect(cancelled, [chatId]);
      expect(utf8.decode(received), 'onetwo');
      expect(errors, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        launcher.sessions.single.frames.where((f) => f['type'] == 'chat'),
        hasLength(1),
      );
    });

    test('关闭幂等并回收所有持有的 host，关闭后拒绝请求', () async {
      final paths = await _TempHostPaths.create();
      addTearDown(paths.dispose);
      final qoderLauncher = _FakeLauncher(_readyAndEnd);
      final cnLauncher = _FakeLauncher(_readyAndEnd);
      final qoderHost = _fakeHost(
        paths,
        site: ModelPluginSite.qoder,
        launcher: qoderLauncher,
      );
      final cnHost = _fakeHost(
        paths,
        site: ModelPluginSite.qoderCn,
        launcher: cnLauncher,
      );
      addTearDown(qoderHost.close);
      addTearDown(cnHost.close);
      final responder = PluginPreviewHostResponder(
        hosts: {
          ModelPluginSite.qoder: qoderHost,
          ModelPluginSite.qoderCn: cnHost,
        },
      );
      addTearDown(responder.close);

      expect(
        await responder
            .respond(_request(ModelPluginSite.qoder, 'fixture-chat'))
            .toList(),
        isEmpty,
      );
      expect(
        await responder
            .respond(_request(ModelPluginSite.qoderCn, 'fixture-cn-chat'))
            .toList(),
        isEmpty,
      );
      expect(qoderHost.isRunning, isTrue);
      expect(cnHost.isRunning, isTrue);
      expect(qoderLauncher.sessions, hasLength(1));
      expect(cnLauncher.sessions, hasLength(1));

      final firstClose = responder.close();
      final secondClose = responder.close();
      expect(identical(firstClose, secondClose), isTrue);
      await firstClose;
      expect(qoderHost.isRunning, isFalse);
      expect(cnHost.isRunning, isFalse);
      for (final session in [
        qoderLauncher.sessions.single,
        cnLauncher.sessions.single,
      ]) {
        expect(session.inputClosed, isTrue);
        expect(
          session.frames.any((frame) => frame['type'] == 'shutdown'),
          isTrue,
        );
      }
      await expectLater(
        responder
            .respond(_request(ModelPluginSite.qoder, 'fixture-chat'))
            .toList(),
        throwsA(_failure(ModelPluginFailure.closed)),
      );
      expect(qoderLauncher.sessions, hasLength(1));
      expect(cnLauncher.sessions, hasLength(1));
    });
  });

  group('真实 Node 自写夹具', () {
    setUpAll(() {
      if (testNode == null) return;
      expect(p.isAbsolute(testNode), isTrue);
      expect(File(testNode).existsSync(), isTrue);
      expect(File(hostScript).existsSync(), isTrue);
      for (final name in ['package.json', 'opencode.mjs', 'index.mjs']) {
        expect(
          File(p.join(fixtureDirectory, name)).existsSync(),
          isTrue,
          reason: name,
        );
      }
    });

    test('双站目录、流式两段中文 UTF-8 跨字节分片与用量通过真实夹具', () async {
      final qoderLauncher = _SpawnLauncher();
      final cnLauncher = _SpawnLauncher();
      final qoderHost = _fixtureHost(
        nodeExecutable: testNode!,
        hostScript: hostScript,
        packageDirectory: fixtureDirectory,
        site: ModelPluginSite.qoder,
        launcher: qoderLauncher,
      );
      final cnHost = _fixtureHost(
        nodeExecutable: testNode,
        hostScript: hostScript,
        packageDirectory: fixtureDirectory,
        site: ModelPluginSite.qoderCn,
        launcher: cnLauncher,
      );
      addTearDown(qoderHost.close);
      addTearDown(cnHost.close);
      final responder = PluginPreviewHostResponder(
        hosts: {
          ModelPluginSite.qoder: qoderHost,
          ModelPluginSite.qoderCn: cnHost,
        },
      );
      addTearDown(responder.close);

      final manifest = _asMap(
        jsonDecode(
          await File(p.join(fixtureDirectory, 'package.json')).readAsString(),
        ),
      );
      expect(manifest['name'], modelPluginPackageName);
      expect(manifest['version'], _fixtureVersion);

      final qoderModels = (await qoderHost.listModels() as List)
          .cast<Map<String, Object?>>();
      final cnModels = (await cnHost.listModels() as List)
          .cast<Map<String, Object?>>();
      expect(qoderModels.single['id'], 'fixture-chat');
      expect(qoderModels.single['owned_by'], 'qoder');
      expect(cnModels.single['id'], 'fixture-cn-chat');
      expect(cnModels.single['owned_by'], 'qoder-cn');

      for (final (site, modelId) in [
        (ModelPluginSite.qoder, 'fixture-chat'),
        (ModelPluginSite.qoderCn, 'fixture-cn-chat'),
      ]) {
        final result = await _readSegmented(
          responder.respond(_request(site, modelId)),
        );
        final text = utf8.decode(result.bytes);
        expect(text.trimRight(), endsWith('data: [DONE]'));
        final events = _parseSse(result.bytes);
        expect(events, isNotEmpty);
        expect(events.every((event) => event['model'] == modelId), isTrue);
        expect(_contentDeltas(events), ['模拟首段', '，模拟结束。']);
        expect(_contentText(events), '模拟首段，模拟结束。');
        expect(_finishReasons(events), ['stop']);
        expect(_usage(events), {
          'prompt_tokens': 20,
          'completion_tokens': 8,
          'total_tokens': 28,
        });
        expect(result.firstContentChunk, lessThan(result.tailContentChunk));

        final markerAt = _indexOfBytes(result.bytes, utf8.encode('模拟首段'));
        expect(markerAt, greaterThanOrEqualTo(0));
        var boundary = 0;
        var splitInside = false;
        for (var i = 0; i < result.chunks.length - 1; i++) {
          boundary += result.chunks[i].length;
          if (boundary == markerAt + 1 || boundary == markerAt + 2) {
            splitInside = true;
          }
        }
        expect(splitInside, isTrue, reason: 'expected split inside 模');
      }
    }, skip: testNode == null ? _nodeSkip : false);

    test('工具提议分多段参数，只有匹配 tool_result 才成功且不执行工具', () async {
      final launcher = _SpawnLauncher();
      final host = _fixtureHost(
        nodeExecutable: testNode!,
        hostScript: hostScript,
        packageDirectory: fixtureDirectory,
        site: ModelPluginSite.qoder,
        launcher: launcher,
      );
      addTearDown(host.close);
      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: host},
      );
      addTearDown(responder.close);

      final proposalEvents = _parseSse(
        await _readBytes(
          responder.respond(
            _request(
              ModelPluginSite.qoder,
              'fixture-chat',
              body: {
                'model': 'fixture-chat',
                'stream': true,
                'tools': [
                  {
                    'type': 'function',
                    'function': {
                      'name': 'Read',
                      'parameters': {'type': 'object'},
                    },
                  },
                ],
                'messages': [
                  {'role': 'user', 'content': '__preview_tool__'},
                ],
              },
            ),
          ),
        ),
      );
      final calls = _toolCalls(proposalEvents);
      expect(calls.length, greaterThanOrEqualTo(2));
      final argumentParts = <String>[];
      String? callId;
      String? toolName;
      for (final call in calls) {
        if (call['id'] case final String id) callId = id;
        final function = call['function'];
        if (function is Map) {
          final fn = _asMap(function);
          if (fn['name'] case final String name) toolName = name;
          if (fn['arguments'] case final String part) argumentParts.add(part);
        }
      }
      expect(callId, 'call_preview_1');
      expect(toolName, 'Read');
      expect(argumentParts.length, greaterThanOrEqualTo(2));
      expect(argumentParts.join(), '{"input":"模拟工具参数"}');
      expect(jsonDecode(argumentParts.join()), {'input': '模拟工具参数'});
      expect(_finishReasons(proposalEvents), ['tool_calls']);
      expect(_usage(proposalEvents), {
        'prompt_tokens': 24,
        'completion_tokens': 10,
        'total_tokens': 34,
      });

      Map<String, Object?> toolTurn(String resultId) => {
        'model': 'fixture-chat',
        'stream': true,
        'tools': [
          {
            'type': 'function',
            'function': {
              'name': 'Read',
              'parameters': {'type': 'object'},
            },
          },
        ],
        'messages': [
          {'role': 'user', 'content': '__preview_tool__'},
          {
            'role': 'assistant',
            'content': '',
            'tool_calls': [
              {
                'id': 'call_preview_1',
                'type': 'function',
                'function': {'name': 'Read', 'arguments': '{"input":"模拟工具参数"}'},
              },
            ],
          },
          {'role': 'tool', 'tool_call_id': resultId, 'content': '模拟工具结果'},
        ],
      };

      final mismatchedEvents = _parseSse(
        await _readBytes(
          responder.respond(
            _request(
              ModelPluginSite.qoder,
              'fixture-chat',
              body: toolTurn('call_other'),
            ),
          ),
        ),
      );
      expect(_toolCalls(mismatchedEvents), isNotEmpty);
      expect(_toolCalls(mismatchedEvents).first['id'], 'call_preview_1');
      expect(_finishReasons(mismatchedEvents), ['tool_calls']);

      final matchedEvents = _parseSse(
        await _readBytes(
          responder.respond(
            _request(
              ModelPluginSite.qoder,
              'fixture-chat',
              body: toolTurn('call_preview_1'),
            ),
          ),
        ),
      );
      expect(_toolCalls(matchedEvents), isEmpty);
      expect(_contentText(matchedEvents), '模拟工具成功');
      expect(_finishReasons(matchedEvents), ['stop']);
      expect(_usage(matchedEvents), {
        'prompt_tokens': 32,
        'completion_tokens': 6,
        'total_tokens': 38,
      });
    }, skip: testNode == null ? _nodeSkip : false);

    test('工具结果只认本轮最近配对，历史匹配不冒充本轮成功', () async {
      final launcher = _SpawnLauncher();
      final host = _fixtureHost(
        nodeExecutable: testNode!,
        hostScript: hostScript,
        packageDirectory: fixtureDirectory,
        site: ModelPluginSite.qoder,
        launcher: launcher,
      );
      addTearDown(host.close);
      final responder = PluginPreviewHostResponder(
        hosts: {ModelPluginSite.qoder: host},
      );
      addTearDown(responder.close);

      const tools = [
        {
          'type': 'function',
          'function': {
            'name': 'Read',
            'parameters': {'type': 'object'},
          },
        },
      ];
      Map<String, Object?> assistantCall(String id) => {
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          {
            'id': id,
            'type': 'function',
            'function': {'name': 'Read', 'arguments': '{"input":"模拟工具参数"}'},
          },
        ],
      };
      Map<String, Object?> toolResult(String id) => {
        'role': 'tool',
        'tool_call_id': id,
        'content': '模拟工具结果',
      };
      Future<List<Map<String, Object?>>> ask(
        List<Map<String, Object?>> messages,
      ) async => _parseSse(
        await _readBytes(
          responder.respond(
            _request(
              ModelPluginSite.qoder,
              'fixture-chat',
              body: {
                'model': 'fixture-chat',
                'stream': true,
                'tools': tools,
                'messages': messages,
              },
            ),
          ),
        ),
      );

      final nextTurn = await ask([
        {'role': 'user', 'content': '__preview_tool__'},
        assistantCall('call_preview_1'),
        toolResult('call_preview_1'),
        {'role': 'user', 'content': '__preview_tool__'},
      ]);
      expect(_toolCalls(nextTurn), isNotEmpty);
      expect(_toolCalls(nextTurn).first['id'], 'call_preview_1');
      expect(_finishReasons(nextTurn), ['tool_calls']);
      expect(_contentText(nextTurn), isEmpty);

      final normalTurn = await ask([
        {'role': 'user', 'content': '__preview_tool__'},
        assistantCall('call_preview_1'),
        toolResult('call_preview_1'),
        {'role': 'user', 'content': '普通文本'},
      ]);
      expect(_toolCalls(normalTurn), isEmpty);
      expect(_contentText(normalTurn), '模拟首段，模拟结束。');
      expect(_finishReasons(normalTurn), ['stop']);

      final unpaired = await ask([
        {'role': 'user', 'content': '__preview_tool__'},
        assistantCall('call_other'),
        toolResult('call_preview_1'),
      ]);
      expect(_toolCalls(unpaired), isNotEmpty);
      expect(_toolCalls(unpaired).first['id'], 'call_preview_1');
      expect(_finishReasons(unpaired), ['tool_calls']);
    }, skip: testNode == null ? _nodeSkip : false);

    test('模型选择经实际 loopback ModelProxy、Host 与自写夹具完成流式工具两轮', () async {
      final qoderLauncher = _SpawnLauncher();
      final cnLauncher = _SpawnLauncher();
      final qoderHost = _fixtureHost(
        nodeExecutable: testNode!,
        hostScript: hostScript,
        packageDirectory: fixtureDirectory,
        site: ModelPluginSite.qoder,
        launcher: qoderLauncher,
      );
      final cnHost = _fixtureHost(
        nodeExecutable: testNode,
        hostScript: hostScript,
        packageDirectory: fixtureDirectory,
        site: ModelPluginSite.qoderCn,
        launcher: cnLauncher,
      );
      addTearDown(qoderHost.close);
      addTearDown(cnHost.close);
      final responder = PluginPreviewHostResponder(
        hosts: {
          ModelPluginSite.qoder: qoderHost,
          ModelPluginSite.qoderCn: cnHost,
        },
      );
      addTearDown(responder.close);
      final registry = PluginPreviewRegistry(
        responder: responder,
        catalogs: const {
          ModelPluginSite.qoder: PluginPreviewCatalog(
            synced: true,
            models: [
              PluginPreviewModel(id: 'fixture-chat', label: 'Fixture Chat'),
            ],
          ),
          ModelPluginSite.qoderCn: PluginPreviewCatalog(
            synced: true,
            models: [
              PluginPreviewModel(
                id: 'fixture-cn-chat',
                label: 'Fixture CN Chat',
              ),
            ],
          ),
        },
      );
      final providers = registry.memorySelection();
      addTearDown(providers.dispose);
      final proxy = ModelProxy(
        provider: providers.provider,
        key: (_) async => 'sk-unused',
        findProxy: (_) => 'DIRECT',
        pluginPreview: registry,
        token: 'tok',
      );
      addTearDown(proxy.close);

      expect(
        providers.proxyModelRefs,
        containsAll([
          '@$pluginPreviewQoderId/fixture-chat',
          '@$pluginPreviewQoderCnId/fixture-cn-chat',
        ]),
      );
      final endpoint = await proxy.endpoint(pluginPreviewQoderId);
      expect(endpoint.token, 'tok');
      expect(Uri.parse(endpoint.baseUrl).host, '127.0.0.1');
      final url = Uri.parse('${endpoint.baseUrl}/v1/messages');
      const toolDefinition = {
        'name': 'Read',
        'description': 'Reads a fixture file',
        'input_schema': {
          'type': 'object',
          'properties': {
            'input': {'type': 'string'},
          },
        },
      };
      const modelRef = '@$pluginPreviewQoderId/fixture-chat';

      final first = await _post(url, {
        'model': modelRef,
        'stream': true,
        'max_tokens': 128,
        'tools': [toolDefinition],
        'messages': [
          {'role': 'user', 'content': '__preview_tool__'},
        ],
      });
      expect(first.status, 200);
      final starts = [
        for (final event in first.data)
          if (event['type'] == 'content_block_start')
            _asMap(event['content_block']),
      ];
      final toolStart = starts.singleWhere(
        (block) => block['type'] == 'tool_use',
      );
      expect(toolStart['id'], 'call_preview_1');
      expect(toolStart['name'], 'Read');
      final partialJson = [
        for (final event in first.data)
          if (event['type'] == 'content_block_delta' &&
              _asMap(event['delta'])['type'] == 'input_json_delta')
            _asMap(event['delta'])['partial_json'] as String,
      ].join();
      expect(jsonDecode(partialJson), {'input': '模拟工具参数'});
      final firstDelta = first.data.singleWhere(
        (event) => event['type'] == 'message_delta',
      );
      expect(_asMap(firstDelta['delta'])['stop_reason'], 'tool_use');
      expect(_asMap(firstDelta['usage']), {
        'input_tokens': 24,
        'output_tokens': 10,
      });

      final second = await _post(url, {
        'model': modelRef,
        'stream': true,
        'max_tokens': 128,
        'tools': [toolDefinition],
        'messages': [
          {'role': 'user', 'content': '__preview_tool__'},
          {
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': 'call_preview_1',
                'name': 'Read',
                'input': {'input': '模拟工具参数'},
              },
            ],
          },
          {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'call_preview_1',
                'content': '模拟工具结果',
              },
            ],
          },
        ],
      });
      expect(second.status, 200);
      final secondText = [
        for (final event in second.data)
          if (event['type'] == 'content_block_delta' &&
              _asMap(event['delta'])['type'] == 'text_delta')
            _asMap(event['delta'])['text'] as String,
      ].join();
      expect(secondText, '模拟工具成功');
      final secondDelta = second.data.singleWhere(
        (event) => event['type'] == 'message_delta',
      );
      expect(_asMap(secondDelta['delta'])['stop_reason'], 'end_turn');
      expect(_asMap(secondDelta['usage']), {
        'input_tokens': 32,
        'output_tokens': 6,
      });
      expect(
        second.data.any((event) => event['type'] == 'message_stop'),
        isTrue,
      );
      expect(qoderLauncher.specs, hasLength(1));
      expect(qoderLauncher.specs.single.packageVersion, _fixtureVersion);
      expect(qoderLauncher.specs.single.packageDirectory, fixtureDirectory);
      expect(qoderHost.isRunning, isTrue);
      expect(cnHost.isRunning, isFalse);
    }, skip: testNode == null ? _nodeSkip : false);
  });
}
