import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _TempPaths {
  _TempPaths(this.root);

  final Directory root;

  String get hostScript => p.join(root.path, 'host.mjs');
  String get packageDirectory => p.join(root.path, 'plugin');

  static Future<_TempPaths> create() async {
    final root = await Directory.systemTemp.createTemp(
      'baocode-plugin-host-test-',
    );
    final paths = _TempPaths(root);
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

ModelPluginHost _host(
  _TempPaths paths, {
  ModelPluginLauncher? launcher,
  String version = '0.2.109',
  ModelPluginSite site = ModelPluginSite.qoder,
  Duration handshakeTimeout = const Duration(seconds: 2),
  Duration requestTimeout = const Duration(seconds: 2),
  Duration idleTimeout = const Duration(seconds: 60),
  Duration closeGrace = const Duration(milliseconds: 100),
  int maxFrameBytes = modelPluginDefaultMaxFrameBytes,
  int maxBacklog = 1,
  String accountId = 'acct-fixture-1',
}) => ModelPluginHost(
  nodeExecutable: p.join(
    paths.root.path,
    Platform.isWindows ? 'node.exe' : 'node',
  ),
  hostScriptPath: paths.hostScript,
  packageDirectory: paths.packageDirectory,
  packageVersion: version,
  site: site,
  launcher: launcher,
  accountId: accountId,
  handshakeTimeout: handshakeTimeout,
  requestTimeout: requestTimeout,
  idleTimeout: idleTimeout,
  closeGrace: closeGrace,
  maxFrameBytes: maxFrameBytes,
  maxBacklog: maxBacklog,
);

class _FakeSession implements ModelPluginProcess {
  _FakeSession(this.spec);

  final ModelPluginProcessSpec spec;
  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final Completer<int> _exit = Completer<int>();
  final List<int> _input = <int>[];
  final List<Map<String, Object?>> frames = <Map<String, Object?>>[];
  void Function(_FakeSession session, Map<String, Object?> frame)? onFrame;
  bool Function(Map<String, Object?> frame)? hangWrite;
  Future<void> Function(Map<String, Object?> frame)? writeHook;
  bool hangCloseInput = false;
  bool delayKill = false;
  bool killCalled = false;
  bool inputClosed = false;
  bool exited = false;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  Future<void> write(List<int> bytes) async {
    for (final byte in bytes) {
      if (byte == 0x0a) {
        final line = utf8.decode(_input);
        _input.clear();
        if (line.trim().isEmpty) continue;
        final frame = (jsonDecode(line) as Map).cast<String, Object?>();
        final hook = writeHook;
        if (hook != null) await hook(frame);
        if (hangWrite?.call(frame) ?? false) return Completer<void>().future;
        frames.add(frame);
        onFrame?.call(this, frame);
      } else {
        _input.add(byte);
      }
    }
  }

  @override
  Future<void> closeInput() async {
    if (hangCloseInput) return Completer<void>().future;
    if (inputClosed) return;
    inputClosed = true;
    if (!_exit.isCompleted) _exit.complete(0);
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void kill() {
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

  void crash([int code = 2]) {
    exited = true;
    if (!_exit.isCompleted) _exit.complete(code);
  }

  void sendStderr(String text) {
    if (_stderr.isClosed) return;
    _stderr.add(utf8.encode(text));
  }
}

class _FakeLauncher implements ModelPluginLauncher {
  _FakeLauncher(this.onFrame, {this.onLaunch});

  final void Function(_FakeSession session, Map<String, Object?> frame) onFrame;
  final void Function(_FakeSession session)? onLaunch;
  final List<_FakeSession> sessions = <_FakeSession>[];

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    final session = _FakeSession(spec);
    session.onFrame = (s, frame) => onFrame(s, frame);
    sessions.add(session);
    onLaunch?.call(session);
    return session;
  }
}

void _sendReady(
  _FakeSession session,
  Map<String, Object?> hello, {
  Map<String, Object?> overrides = const {},
}) {
  session.send({
    'type': 'ready',
    'id': hello['id'],
    'protocol': modelPluginProtocol,
    'protocolVersion': modelPluginProtocolVersion,
    'site': session.spec.site.wireName,
    'package': modelPluginPackageName,
    'packageVersion': session.spec.packageVersion,
    ...overrides,
  });
}

Matcher _failure(ModelPluginFailure failure) => isA<ModelPluginException>()
    .having((error) => error.failure, 'failure', failure);

Future<void> _waitUntil(bool Function() condition, {int tries = 300}) async {
  for (var i = 0; i < tries; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _SpawnedProcess implements ModelPluginProcess {
  _SpawnedProcess(Process process)
    : process = process,
      _adapter = ModelPluginProcess.fromProcess(process);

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

/// Test-only launcher: a bare Process.start is used only with the trusted Node
/// executable named by BAOCODE_TEST_NODE and the self-written fixture.
class _SpawnLauncher implements ModelPluginLauncher {
  final List<ModelPluginProcessSpec> specs = <ModelPluginProcessSpec>[];
  final List<_SpawnedProcess> processes = <_SpawnedProcess>[];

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
    final wrapped = _SpawnedProcess(process);
    processes.add(wrapped);
    return wrapped;
  }
}

String _ssePayload(String model) {
  Map<String, Object?> event(
    Map<String, Object?> delta, [
    Object? finishReason,
  ]) => {
    'id': 'chatcmpl-fixture',
    'object': 'chat.completion.chunk',
    'created': 1,
    'model': model,
    'choices': [
      {'index': 0, 'delta': delta, 'finish_reason': finishReason},
    ],
  };
  final events = <Map<String, Object?>>[
    event({'role': 'assistant', 'content': '你好，'}),
    event({'content': '世界！'}),
    event({
      'tool_calls': [
        {
          'index': 0,
          'id': 'call_fixture',
          'type': 'function',
          'function': {
            'name': 'read_file',
            'arguments': '{"path":"notes.txt"}',
          },
        },
      ],
    }),
    event({}, 'tool_calls'),
  ];
  final buffer = StringBuffer();
  for (final item in events) {
    buffer.write('data: ${jsonEncode(item)}\n\n');
  }
  buffer.write('data: [DONE]\n\n');
  return buffer.toString();
}

void main() {
  group('startup boundary', () {
    test('refuses to start without an isolation launcher', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final host = _host(paths);
      addTearDown(host.close);
      await expectLater(
        host.chat({
          'messages': [
            {'role': 'user', 'content': 'hello'},
          ],
        }).toList(),
        throwsA(_failure(ModelPluginFailure.isolationUnavailable)),
      );
      await expectLater(
        host.listModels(),
        throwsA(_failure(ModelPluginFailure.isolationUnavailable)),
      );
      expect(host.isRunning, isFalse);
    });

    test('rejects invalid configuration before any launch', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((_, _) {});
      expect(
        () => ModelPluginHost(
          nodeExecutable: 'node',
          hostScriptPath: paths.hostScript,
          packageDirectory: paths.packageDirectory,
          packageVersion: '0.2.109',
          site: ModelPluginSite.qoder,
          launcher: launcher,
        ),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      expect(
        () => ModelPluginHost(
          nodeExecutable: p.join(paths.root.path, 'node'),
          hostScriptPath: p.join(paths.root.path, 'missing.mjs'),
          packageDirectory: paths.packageDirectory,
          packageVersion: '0.2.109',
          site: ModelPluginSite.qoder,
          launcher: launcher,
        ),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      expect(
        () => ModelPluginHost(
          nodeExecutable: p.join(paths.root.path, 'node'),
          hostScriptPath: paths.hostScript,
          packageDirectory: paths.packageDirectory,
          packageVersion: '../0.2.109',
          site: ModelPluginSite.qoder,
          launcher: launcher,
        ),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      expect(
        () => ModelPluginHost(
          nodeExecutable: p.join(paths.root.path, 'node'),
          hostScriptPath: paths.hostScript,
          packageDirectory: paths.packageDirectory,
          packageVersion: '0.2.109',
          site: ModelPluginSite.qoder,
          launcher: launcher,
          maxFrameBytes: 12,
        ),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      expect(
        () => ModelPluginHost(
          nodeExecutable: p.join(paths.root.path, 'node'),
          hostScriptPath: paths.hostScript,
          packageDirectory: paths.packageDirectory,
          packageVersion: '0.2.109-beta.1',
          site: ModelPluginSite.qoder,
          launcher: launcher,
        ),
        throwsA(_failure(ModelPluginFailure.invalidConfiguration)),
      );
      expect(launcher.sessions, isEmpty);
    });

    test('launches lazily with fixed arguments, clean environment and hello '
        'fields', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      late _FakeSession session;
      final launcher = _FakeLauncher((s, frame) {
        session = s;
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'models') {
          s.send({'type': 'result', 'id': frame['id'], 'value': <Object?>[]});
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      expect(host.isRunning, isFalse);
      expect(launcher.sessions, isEmpty);

      final models = await host.listModels();
      expect(models, isEmpty);
      expect(launcher.sessions, hasLength(1));
      expect(host.isRunning, isTrue);

      final spec = session.spec;
      expect(spec.arguments, [
        '--permission',
        '--allow-fs-read=${paths.hostScript}',
        '--allow-fs-read=${paths.packageDirectory}',
        paths.hostScript,
        paths.packageDirectory,
        '0.2.109',
        'qoder',
      ]);
      expect(
        spec.nodeExecutable,
        p.join(paths.root.path, Platform.isWindows ? 'node.exe' : 'node'),
      );
      expect(spec.environment.containsKey('NODE_OPTIONS'), isFalse);
      expect(spec.environment.containsKey('NODE_PATH'), isFalse);
      expect(spec.environment.containsKey('PATH'), isFalse);
      expect(spec.workingDirectory, isNot(paths.root.path));
      expect(Directory(spec.workingDirectory).existsSync(), isTrue);

      final hello = session.frames.first;
      expect(hello['type'], 'hello');
      expect(hello['protocol'], modelPluginProtocol);
      expect(hello['protocolVersion'], modelPluginProtocolVersion);
      expect(hello['site'], 'qoder');
      expect(hello['account'], 'acct-fixture-1');
      expect(hello['maxFrameBytes'], modelPluginDefaultMaxFrameBytes);

      await host.close();
      expect(Directory(spec.workingDirectory).existsSync(), isFalse);
    });

    test('rejects handshakes with mismatched protocol, version, site or '
        'package', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final variants = <Map<String, Object?>>[
        {'site': 'qoder-cn'},
        {'protocol': 'other-protocol'},
        {'protocolVersion': 2},
        {'package': 'other-package'},
        {'packageVersion': '0.2.108'},
      ];
      for (final variant in variants) {
        final launcher = _FakeLauncher((s, frame) {
          if (frame['type'] == 'hello') {
            _sendReady(s, frame, overrides: variant);
          }
        });
        final host = _host(paths, launcher: launcher);
        await expectLater(
          host.listModels(),
          throwsA(_failure(ModelPluginFailure.handshakeFailed)),
          reason: '$variant',
        );
        expect(launcher.sessions.single.killCalled, isTrue);
        expect(host.isRunning, isFalse);
        await host.close();
      }
    });

    test('maps a host handshake error without echoing its message', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((s, frame) {
        if (frame['type'] == 'hello') {
          s.send({
            'type': 'error',
            'id': frame['id'],
            'code': 'version_mismatch',
            'message': 'secret stack and fixture-user-text',
          });
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      await expectLater(
        host.listModels(),
        throwsA(
          isA<ModelPluginException>()
              .having(
                (error) => error.failure,
                'failure',
                ModelPluginFailure.handshakeFailed,
              )
              .having((error) => error.code, 'code', 'version_mismatch')
              .having(
                (error) => error.message,
                'message',
                isNot(contains('secret')),
              ),
        ),
      );
      expect(launcher.sessions.single.killCalled, isTrue);
    });

    test('times out a silent handshake and kills the process', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((_, _) {});
      final host = _host(
        paths,
        launcher: launcher,
        handshakeTimeout: const Duration(milliseconds: 60),
      );
      addTearDown(host.close);
      await expectLater(
        host.listModels(),
        throwsA(_failure(ModelPluginFailure.timeout)),
      );
      expect(launcher.sessions.single.killCalled, isTrue);
      expect(host.isRunning, isFalse);
    });

    test('includes a hung hello write in the handshake timeout', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher(
        (_, _) {},
        onLaunch: (session) {
          session.hangWrite = (frame) => frame['type'] == 'hello';
        },
      );
      final host = _host(
        paths,
        launcher: launcher,
        handshakeTimeout: const Duration(milliseconds: 60),
      );
      addTearDown(host.close);
      await expectLater(
        host.listModels().timeout(const Duration(seconds: 1)),
        throwsA(_failure(ModelPluginFailure.timeout)),
      );
      expect(launcher.sessions.single.killCalled, isTrue);
      expect(host.isRunning, isFalse);
    });

    test(
      'schedules an idle shutdown after cancelling during startup',
      () async {
        final paths = await _TempPaths.create();
        addTearDown(paths.dispose);
        late _FakeSession session;
        Map<String, Object?>? hello;
        final launcher = _FakeLauncher((s, frame) {
          session = s;
          if (frame['type'] == 'hello') hello = frame;
        });
        final host = _host(
          paths,
          launcher: launcher,
          idleTimeout: const Duration(milliseconds: 40),
        );
        addTearDown(host.close);
        final subscription = host
            .chat({
              'messages': [
                {'role': 'user', 'content': 'cancel during startup'},
              ],
            })
            .listen((_) {});
        await _waitUntil(() => hello != null);
        await subscription.cancel();
        expect(host.isRunning, isTrue);
        _sendReady(session, hello!);
        await _waitUntil(() => !host.isRunning);
        expect(host.isRunning, isFalse);
        await _waitUntil(() => session.inputClosed);
        expect(session.inputClosed, isTrue);
        expect(
          session.frames.any((frame) => frame['type'] == 'shutdown'),
          isTrue,
        );
        expect(session.frames.any((frame) => frame['type'] == 'chat'), isFalse);
      },
    );

    test('reports a failed launcher as a handshake failure', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _ThrowingLauncher();
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      await expectLater(
        host.listModels(),
        throwsA(_failure(ModelPluginFailure.handshakeFailed)),
      );
      expect(host.isRunning, isFalse);
    });
  });

  group('protocol', () {
    test('sanitizes error frames and maps unknown codes', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((s, frame) {
        switch (frame['type']) {
          case 'hello':
            _sendReady(s, frame);
          case 'chat':
            s.send({
              'type': 'error',
              'id': frame['id'],
              'code': 'not_logged_in',
              'message': 'stack: fixture-user-text',
            });
          case 'models':
            s.send({
              'type': 'error',
              'id': frame['id'],
              'code': 'mystery',
              'message': 'raw plugin failure',
            });
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      await expectLater(
        host.chat({
          'messages': [
            {'role': 'user', 'content': 'fixture-user-text'},
          ],
        }).toList(),
        throwsA(
          isA<ModelPluginException>()
              .having(
                (error) => error.failure,
                'failure',
                ModelPluginFailure.requestFailed,
              )
              .having((error) => error.code, 'code', 'not_logged_in')
              .having(
                (error) => error.message,
                'message',
                'The plugin account is not signed in.',
              ),
        ),
      );
      await expectLater(
        host.listModels(),
        throwsA(
          isA<ModelPluginException>()
              .having(
                (error) => error.failure,
                'failure',
                ModelPluginFailure.requestFailed,
              )
              .having((error) => error.code, 'code', 'error')
              .having(
                (error) => error.message,
                'message',
                isNot(contains('mystery')),
              ),
        ),
      );
    });

    test('streams split Chinese text and tool calls and waits for acks', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      const sse =
          'data: {"choices":[{"delta":{"content":"你好，世界"}}]}\n\n'
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1",'
          '"function":{"name":"read_file","arguments":"{\\"path\\":\\"notes.txt\\"}"}}]}}]}\n\n'
          'data: [DONE]\n\n';
      final raw = utf8.encode(sse);
      final chineseOffset = utf8
          .encode(sse.substring(0, sse.indexOf('你')))
          .length;
      final boundaries = <int>[
        0,
        chineseOffset + 1,
        chineseOffset + 4,
        raw.length ~/ 2,
        raw.length,
      ];
      final pieces = <Uint8List>[];
      for (var i = 0; i + 1 < boundaries.length; i++) {
        final start = boundaries[i];
        final end = boundaries[i + 1];
        if (end > start) {
          pieces.add(Uint8List.fromList(raw.sublist(start, end)));
        }
      }
      final ackSeqs = <int>[];
      final launcher = _FakeLauncher((s, frame) {
        switch (frame['type']) {
          case 'hello':
            _sendReady(s, frame);
          case 'chat':
            s.send({
              'type': 'chunk',
              'id': frame['id'],
              'seq': 1,
              'b64': base64.encode(pieces.first),
            });
          case 'ack':
            final seq = frame['seq'] as int;
            ackSeqs.add(seq);
            if (seq < pieces.length) {
              s.send({
                'type': 'chunk',
                'id': frame['id'],
                'seq': seq + 1,
                'b64': base64.encode(pieces[seq]),
              });
            } else {
              s.send({'type': 'end', 'id': frame['id']});
            }
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      final chunks = await host.chat({
        'model': 'fixture-model',
        'stream': true,
        'messages': [
          {'role': 'user', 'content': '你好'},
        ],
      }).toList();
      final received = <int>[for (final chunk in chunks) ...chunk];
      expect(received, raw);
      expect(ackSeqs, [1, 2, 3, 4]);
      expect(
        launcher.sessions.single.frames
            .where((f) => f['type'] == 'ack')
            .map((f) => f['seq']),
        [1, 2, 3, 4],
      );
    });

    test('delays acks while the consumer is paused', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final ackSeqs = <int>[];
      final launcher = _FakeLauncher((s, frame) {
        switch (frame['type']) {
          case 'hello':
            _sendReady(s, frame);
          case 'chat':
            s.send({
              'type': 'chunk',
              'id': frame['id'],
              'seq': 1,
              'b64': base64.encode(utf8.encode('one')),
            });
          case 'ack':
            final seq = frame['seq'] as int;
            ackSeqs.add(seq);
            if (seq == 1) {
              s.send({
                'type': 'chunk',
                'id': frame['id'],
                'seq': 2,
                'b64': base64.encode(utf8.encode('two')),
              });
            } else {
              s.send({'type': 'end', 'id': frame['id']});
            }
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      final received = <int>[];
      final done = Completer<void>();
      late final StreamSubscription<List<int>> subscription;
      subscription = host
          .chat({
            'messages': [
              {'role': 'user', 'content': 'pause'},
            ],
          })
          .listen(
            (chunk) {
              received.addAll(chunk);
              if (received.length == 3) subscription.pause();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!done.isCompleted) done.completeError(error, stackTrace);
            },
          );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(ackSeqs, isEmpty);
      subscription.resume();
      await done.future;
      expect(ackSeqs, [1, 2]);
      expect(utf8.decode(received), 'onetwo');
    });

    test('rejects chunk or end frames while an ack is pending', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final hosts = <ModelPluginHost>[];
      addTearDown(() async {
        for (final host in hosts) {
          await host.close();
        }
      });
      for (final violation in ['chunk', 'end']) {
        String? chatId;
        late _FakeSession session;
        final launcher = _FakeLauncher((s, frame) {
          session = s;
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'chat') chatId = frame['id'] as String;
        });
        final host = _host(paths, launcher: launcher);
        hosts.add(host);
        final received = <int>[];
        final done = Completer<void>();
        final subscription = host
            .chat({'messages': <Object?>[]})
            .listen(
              (chunk) => received.addAll(chunk),
              onError: (Object error, StackTrace stackTrace) {
                if (!done.isCompleted) done.completeError(error, stackTrace);
              },
              onDone: () {
                if (!done.isCompleted) done.complete();
              },
            );
        subscription.pause();
        await _waitUntil(() => chatId != null);
        session.send({
          'type': 'chunk',
          'id': chatId,
          'seq': 1,
          'b64': base64.encode(utf8.encode('one')),
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (violation == 'chunk') {
          session.send({
            'type': 'chunk',
            'id': chatId,
            'seq': 2,
            'b64': base64.encode(utf8.encode('two')),
          });
        } else {
          session.send({'type': 'end', 'id': chatId});
        }
        await _waitUntil(() => session.killCalled);
        expect(session.killCalled, isTrue, reason: violation);
        expect(host.isRunning, isFalse, reason: violation);
        subscription.resume();
        await expectLater(
          done.future,
          throwsA(_failure(ModelPluginFailure.protocolFailed)),
          reason: violation,
        );
        expect(utf8.decode(received), 'one', reason: violation);
        await host.close();
      }
    });

    test(
      'does not submit a chat request before the stream is listened to',
      () async {
        final paths = await _TempPaths.create();
        addTearDown(paths.dispose);
        final launcher = _FakeLauncher((s, frame) {
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'chat') {
            s.send({'type': 'end', 'id': frame['id']});
          }
        });
        final host = _host(paths, launcher: launcher);
        addTearDown(host.close);
        final stream = host.chat({'messages': <Object?>[]});
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(launcher.sessions, isEmpty);
        expect(host.isRunning, isFalse);
        expect(await stream.toList(), isEmpty);
        expect(launcher.sessions, hasLength(1));
      },
    );

    test(
      'serializes requests and rejects a backlog beyond the limit',
      () async {
        final paths = await _TempPaths.create();
        addTearDown(paths.dispose);
        final receivedChats = <String>[];
        late _FakeSession session;
        final launcher = _FakeLauncher((s, frame) {
          session = s;
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'chat') {
            receivedChats.add(frame['id'] as String);
          }
        });
        final host = _host(paths, launcher: launcher, maxBacklog: 1);
        addTearDown(host.close);
        final first = host.chat({'messages': <Object?>[]}).toList();
        final second = host.chat({'messages': <Object?>[]}).toList();
        final third = host.chat({'messages': <Object?>[]}).toList();
        await expectLater(third, throwsA(_failure(ModelPluginFailure.busy)));
        await _waitUntil(() => receivedChats.length == 1);
        expect(receivedChats, hasLength(1));
        session.send({'type': 'end', 'id': receivedChats.first});
        await first;
        await _waitUntil(() => receivedChats.length == 2);
        expect(receivedChats, hasLength(2));
        session.send({'type': 'end', 'id': receivedChats[1]});
        await second;
      },
    );

    test(
      'cancels the upstream request and frees the slot without retrying',
      () async {
        final paths = await _TempPaths.create();
        addTearDown(paths.dispose);
        final canceledIds = <String>[];
        var chatCount = 0;
        final launcher = _FakeLauncher((s, frame) {
          switch (frame['type']) {
            case 'hello':
              _sendReady(s, frame);
            case 'chat':
              chatCount++;
              if (chatCount == 1) {
                s.send({
                  'type': 'chunk',
                  'id': frame['id'],
                  'seq': 1,
                  'b64': base64.encode(utf8.encode('first')),
                });
              } else {
                s.send({'type': 'end', 'id': frame['id']});
              }
            case 'cancel':
              canceledIds.add(frame['id'] as String);
          }
        });
        final host = _host(paths, launcher: launcher);
        addTearDown(host.close);
        final firstReceived = Completer<List<int>>();
        final firstDone = Completer<void>();
        late final StreamSubscription<List<int>> subscription;
        subscription = host
            .chat({
              'messages': [
                {'role': 'user', 'content': 'first'},
              ],
            })
            .listen(
              (chunk) {
                if (!firstReceived.isCompleted) firstReceived.complete(chunk);
                unawaited(subscription.cancel());
              },
              onDone: () {
                if (!firstDone.isCompleted) firstDone.complete();
              },
              onError: (Object error, StackTrace stackTrace) {
                if (!firstDone.isCompleted) {
                  firstDone.completeError(error, stackTrace);
                }
              },
            );
        expect(utf8.decode(await firstReceived.future), 'first');
        await _waitUntil(() => canceledIds.isNotEmpty);
        expect(canceledIds, hasLength(1));
        expect(chatCount, 1);

        final second = await host.chat({
          'messages': [
            {'role': 'user', 'content': 'second'},
          ],
        }).toList();
        expect(second, isEmpty);
        expect(chatCount, 2);
      },
    );

    test('times out a hung request, kills the process and clears pending '
        'work', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      var chatCount = 0;
      late _FakeSession session;
      final launcher = _FakeLauncher((s, frame) {
        session = s;
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'chat') chatCount++;
      });
      final host = _host(
        paths,
        launcher: launcher,
        requestTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(host.close);
      final active = host.chat({'messages': <Object?>[]}).toList();
      final queued = host.chat({'messages': <Object?>[]}).toList();
      await expectLater(active, throwsA(_failure(ModelPluginFailure.timeout)));
      await expectLater(queued, throwsA(_failure(ModelPluginFailure.timeout)));
      expect(session.killCalled, isTrue);
      expect(chatCount, 1);
      expect(host.isRunning, isFalse);
    });

    test('fails pending requests on process exit and hides stderr', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((s, frame) {
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'chat') {
          s.sendStderr('SECRET STACK TRACE fixture-user-text');
          s.crash(3);
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      await expectLater(
        host.chat({
          'messages': [
            {'role': 'user', 'content': 'fixture-user-text'},
          ],
        }).toList(),
        throwsA(
          isA<ModelPluginException>()
              .having(
                (error) => error.failure,
                'failure',
                ModelPluginFailure.processExited,
              )
              .having(
                (error) => error.message,
                'message',
                isNot(contains('SECRET')),
              )
              .having(
                (error) => error.message,
                'message',
                isNot(contains('fixture-user-text')),
              ),
        ),
      );
      expect(host.isRunning, isFalse);
    });

    test(
      'rejects an oversized frame before decoding and kills the process',
      () async {
        final paths = await _TempPaths.create();
        addTearDown(paths.dispose);
        final launcher = _FakeLauncher((s, frame) {
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'chat') {
            s.sendRaw(List<int>.filled(2048, 0x61));
          }
        });
        final host = _host(paths, launcher: launcher, maxFrameBytes: 1024);
        addTearDown(host.close);
        await expectLater(
          host.chat({'messages': <Object?>[]}).toList(),
          throwsA(_failure(ModelPluginFailure.frameTooLarge)),
        );
        expect(launcher.sessions.single.killCalled, isTrue);
        expect(host.isRunning, isFalse);
      },
    );

    test('rejects invalid JSON and wrong chunk sequence', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((s, frame) {
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'chat') {
          s.sendRaw(utf8.encode('not json\n'));
        }
      });
      final host = _host(paths, launcher: launcher);
      addTearDown(host.close);
      await expectLater(
        host.chat({'messages': <Object?>[]}).toList(),
        throwsA(_failure(ModelPluginFailure.protocolFailed)),
      );
      expect(launcher.sessions.single.killCalled, isTrue);

      final sequenceLauncher = _FakeLauncher((s, frame) {
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'chat') {
          s.send({
            'type': 'chunk',
            'id': frame['id'],
            'seq': 2,
            'b64': base64.encode(utf8.encode('out of order')),
          });
        }
      });
      final sequenceHost = _host(paths, launcher: sequenceLauncher);
      addTearDown(sequenceHost.close);
      await expectLater(
        sequenceHost.chat({'messages': <Object?>[]}).toList(),
        throwsA(_failure(ModelPluginFailure.protocolFailed)),
      );
      expect(sequenceLauncher.sessions.single.killCalled, isTrue);
    });

    test('rejects an outgoing chat body above the frame limit', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((s, frame) {
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'chat') {
          s.send({'type': 'end', 'id': frame['id']});
        }
      });
      final host = _host(paths, launcher: launcher, maxFrameBytes: 1024);
      addTearDown(host.close);
      await expectLater(
        host.chat({
          'messages': [
            {'role': 'user', 'content': 'a' * 2048},
          ],
        }).toList(),
        throwsA(_failure(ModelPluginFailure.frameTooLarge)),
      );
      // The process stays usable for a later request.
      await expectLater(
        host.chat({'messages': <Object?>[]}).toList(),
        completes,
      );
    });

    test('bounds a hung shutdown write and closeInput when closing', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      late _FakeSession session;
      final launcher = _FakeLauncher(
        (s, frame) {
          session = s;
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'models') {
            s.send({'type': 'result', 'id': frame['id'], 'value': <Object?>[]});
          }
        },
        onLaunch: (session) {
          session.hangWrite = (frame) => frame['type'] == 'shutdown';
          session.hangCloseInput = true;
        },
      );
      final host = _host(
        paths,
        launcher: launcher,
        closeGrace: const Duration(milliseconds: 40),
      );
      addTearDown(host.close);
      expect(await host.listModels(), isEmpty);
      await host.close().timeout(const Duration(seconds: 1));
      expect(session.killCalled, isTrue);
      expect(host.isRunning, isFalse);
    });

    test('ignores a late write failure from a previous process', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final gate = Completer<void>();
      late _FakeSession first;
      var launched = 0;
      final launcher = _FakeLauncher(
        (s, frame) {
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'chat') {
            s.send({'type': 'end', 'id': frame['id']});
          }
        },
        onLaunch: (session) {
          launched++;
          if (launched == 1) {
            first = session;
            session.writeHook = (frame) {
              if (frame['type'] == 'chat') return gate.future;
              return Future<void>.value();
            };
          }
        },
      );
      final host = _host(
        paths,
        launcher: launcher,
        requestTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(host.close);
      await expectLater(
        host.chat({'messages': <Object?>[]}).toList(),
        throwsA(_failure(ModelPluginFailure.timeout)),
      );
      expect(first.killCalled, isTrue);
      expect(host.isRunning, isFalse);
      expect(await host.chat({'messages': <Object?>[]}).toList(), isEmpty);
      expect(host.isRunning, isTrue);
      expect(launcher.sessions, hasLength(2));
      gate.completeError(StateError('late write failure'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(host.isRunning, isTrue);
      expect(await host.chat({'messages': <Object?>[]}).toList(), isEmpty);
      expect(launcher.sessions, hasLength(2));
    });

    test('ignores a late exit from a previous process', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      late _FakeSession first;
      late _FakeSession second;
      var launched = 0;
      String? pendingChatId;
      final launcher = _FakeLauncher(
        (s, frame) {
          if (frame['type'] == 'hello') _sendReady(s, frame);
          if (frame['type'] == 'chat') {
            if (identical(s, first)) {
              s.send({'type': 'end', 'id': frame['id']});
            } else {
              pendingChatId = frame['id'] as String;
            }
          }
        },
        onLaunch: (session) {
          launched++;
          if (launched == 1) {
            first = session;
            session.delayKill = true;
            session.hangCloseInput = true;
          } else {
            second = session;
          }
        },
      );
      final host = _host(
        paths,
        launcher: launcher,
        idleTimeout: const Duration(milliseconds: 80),
        closeGrace: const Duration(milliseconds: 15),
      );
      addTearDown(host.close);
      expect(await host.chat({'messages': <Object?>[]}).toList(), isEmpty);
      await _waitUntil(
        () => first.frames.any((frame) => frame['type'] == 'shutdown'),
      );
      expect(host.isRunning, isFalse);
      final pending = host.chat({'messages': <Object?>[]}).toList();
      await _waitUntil(() => pendingChatId != null);
      expect(launcher.sessions, hasLength(2));
      expect(host.isRunning, isTrue);
      first.crash(9);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(host.isRunning, isTrue);
      second.send({'type': 'end', 'id': pendingChatId});
      expect(await pending, isEmpty);
      expect(host.isRunning, isTrue);
      await _waitUntil(
        () => !Directory(first.spec.workingDirectory).existsSync(),
      );
    });

    test('reclaims an idle process and starts fresh on demand; close is '
        'terminal', () async {
      final paths = await _TempPaths.create();
      addTearDown(paths.dispose);
      final launcher = _FakeLauncher((s, frame) {
        if (frame['type'] == 'hello') _sendReady(s, frame);
        if (frame['type'] == 'chat') {
          s.send({'type': 'end', 'id': frame['id']});
        }
      });
      final host = _host(
        paths,
        launcher: launcher,
        idleTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(host.close);
      await host.chat({'messages': <Object?>[]}).toList();
      expect(host.isRunning, isTrue);
      expect(launcher.sessions, hasLength(1));
      final first = launcher.sessions.single;
      await _waitUntil(() => !host.isRunning);
      expect(host.isRunning, isFalse);
      expect(first.inputClosed, isTrue);
      expect(first.frames.any((frame) => frame['type'] == 'shutdown'), isTrue);

      await host.chat({'messages': <Object?>[]}).toList();
      expect(launcher.sessions, hasLength(2));
      expect(host.isRunning, isTrue);
      final second = launcher.sessions[1];
      await host.close();
      expect(host.isRunning, isFalse);
      expect(second.inputClosed, isTrue);
      await expectLater(
        host.chat({'messages': <Object?>[]}).toList(),
        throwsA(_failure(ModelPluginFailure.closed)),
      );
    });
  });

  group('real Node fixture process', () {
    final rawNode = Platform.environment['BAOCODE_TEST_NODE']?.trim();
    final testNode = rawNode == null || rawNode.isEmpty ? null : rawNode;
    final repoRoot = Directory.current.path;
    final hostScript = p.normalize(
      p.join(repoRoot, 'assets', 'model_plugins', 'host.mjs'),
    );
    final fixtureDirectory = p.normalize(
      p.join(repoRoot, 'test', 'models', 'plugins', 'fixtures', 'qoder-plugin'),
    );
    final invalidDirectory = p.normalize(
      p.join(
        repoRoot,
        'test',
        'models',
        'plugins',
        'fixtures',
        'invalid-plugin',
      ),
    );

    ModelPluginHost realHost(
      _SpawnLauncher launcher, {
      ModelPluginSite site = ModelPluginSite.qoder,
      String version = '0.2.109',
      String? packageDirectory,
      Duration requestTimeout = const Duration(seconds: 5),
      Duration idleTimeout = const Duration(seconds: 60),
    }) => ModelPluginHost(
      nodeExecutable: testNode!,
      hostScriptPath: hostScript,
      packageDirectory: packageDirectory ?? fixtureDirectory,
      packageVersion: version,
      site: site,
      launcher: launcher,
      accountId: 'fixture-account',
      handshakeTimeout: const Duration(seconds: 15),
      requestTimeout: requestTimeout,
      idleTimeout: idleTimeout,
      closeGrace: const Duration(milliseconds: 500),
    );

    setUpAll(() {
      if (testNode == null) return;
      expect(
        p.isAbsolute(testNode),
        isTrue,
        reason: 'BAOCODE_TEST_NODE must be an absolute executable path.',
      );
      expect(File(testNode).existsSync(), isTrue);
      expect(File(hostScript).existsSync(), isTrue);
      expect(
        File(p.join(fixtureDirectory, 'opencode.mjs')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(invalidDirectory, 'package.json')).existsSync(),
        isTrue,
      );
    });

    test(
      'starts on demand, serves both sites, lists models and streams split '
      'Chinese and tool SSE intact',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(launcher);
        addTearDown(host.close);
        expect(host.isRunning, isFalse);

        final models = await host.listModels();
        expect(models, [
          {
            'id': 'qoder-fixture-model',
            'object': 'model',
            'owned_by': 'qoder',
            'configName': 'qoder',
          },
        ]);
        expect(launcher.processes, hasLength(1));
        final spec = launcher.specs.single;
        expect(spec.arguments.first, '--permission');
        expect(spec.arguments, contains('--allow-fs-read=$hostScript'));
        expect(spec.arguments, contains('--allow-fs-read=$fixtureDirectory'));
        expect(spec.environment.containsKey('NODE_OPTIONS'), isFalse);
        expect(spec.environment.containsKey('NODE_PATH'), isFalse);

        final chunks = await host.chat({
          'model': 'fixture-model',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': '中文测试'},
          ],
        }).toList();
        final bytes = <int>[for (final chunk in chunks) ...chunk];
        expect(utf8.decode(bytes), _ssePayload('fixture-model'));

        final cnLauncher = _SpawnLauncher();
        final cnHost = realHost(cnLauncher, site: ModelPluginSite.qoderCn);
        addTearDown(cnHost.close);
        final cnModels = await cnHost.listModels();
        expect((cnModels as List).single['id'], 'qoder-cn-fixture-model');
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'sanitizes upstream HTTP errors and plugin output',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(launcher);
        addTearDown(host.close);
        await expectLater(
          host.chat({
            'messages': [
              {'role': 'user', 'content': '__error_401__ fixture-user-text'},
            ],
          }).toList(),
          throwsA(
            isA<ModelPluginException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ModelPluginFailure.requestFailed,
                )
                .having((error) => error.code, 'code', 'not_logged_in')
                .having(
                  (error) => error.message,
                  'message',
                  'The plugin account is not signed in.',
                ),
          ),
        );
        await expectLater(
          host.chat({
            'messages': [
              {'role': 'user', 'content': '__rate_429__'},
            ],
          }).toList(),
          throwsA(
            isA<ModelPluginException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ModelPluginFailure.requestFailed,
                )
                .having((error) => error.code, 'code', 'rate_limited'),
          ),
        );
        expect(host.isRunning, isTrue);
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'propagates cancellation to the fixture and serves the next request',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(launcher);
        addTearDown(host.close);
        final chunk = await host
            .chat({
              'messages': [
                {'role': 'user', 'content': '__slow__'},
              ],
            })
            .first
            .timeout(const Duration(seconds: 5));
        expect(utf8.decode(chunk), contains('"content":"first"'));

        // The next chat starts immediately while the cancel frame may still
        // be flushing, exercising serialized Process.stdin access.
        final chunks = await host
            .chat({
              'messages': [
                {'role': 'user', 'content': 'after cancel'},
              ],
            })
            .toList()
            .timeout(const Duration(seconds: 5));
        final bytes = <int>[for (final chunk in chunks) ...chunk];
        expect(utf8.decode(bytes), _ssePayload('fixture'));
        expect(launcher.processes, hasLength(1));
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'cancels a reader waiting for the next chunk without waiting for timeout',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(
          launcher,
          requestTimeout: const Duration(seconds: 3),
        );
        addTearDown(host.close);
        final firstChunk = Completer<List<int>>();
        late final StreamSubscription<List<int>> subscription;
        subscription = host
            .chat({
              'messages': [
                {'role': 'user', 'content': '__stall_ignore_abort__'},
              ],
            })
            .listen((chunk) {
              if (!firstChunk.isCompleted) firstChunk.complete(chunk);
            });
        final first = await firstChunk.future.timeout(
          const Duration(seconds: 5),
        );
        expect(utf8.decode(first), contains('"content":"first"'));
        // Let the ack arrive so the host waits on the next reader.read().
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await subscription.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final status = await host
            .chat({
              'messages': [
                {'role': 'user', 'content': '__cancel_status__'},
              ],
            })
            .toList()
            .timeout(const Duration(seconds: 2));
        final bytes = <int>[for (final chunk in status) ...chunk];
        expect(utf8.decode(bytes), contains('"content":"true:2"'));
        expect(launcher.processes, hasLength(1));
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'cancels a reader while a chunk is still unacknowledged',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(launcher);
        addTearDown(host.close);
        final firstChunk = Completer<List<int>>();
        late final StreamSubscription<List<int>> subscription;
        subscription = host
            .chat({
              'messages': [
                {'role': 'user', 'content': '__stall_ignore_abort__'},
              ],
            })
            .listen((chunk) {
              if (!firstChunk.isCompleted) {
                firstChunk.complete(chunk);
                subscription.pause();
              }
            });
        final first = await firstChunk.future.timeout(
          const Duration(seconds: 5),
        );
        expect(utf8.decode(first), contains('"content":"first"'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await subscription.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final status = await host
            .chat({
              'messages': [
                {'role': 'user', 'content': '__cancel_status__'},
              ],
            })
            .toList()
            .timeout(const Duration(seconds: 2));
        final bytes = <int>[for (final chunk in status) ...chunk];
        expect(utf8.decode(bytes), contains('"content":"true:1"'));
        expect(launcher.processes, hasLength(1));
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'surfaces a mid-stream reader error without waiting for timeout',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(
          launcher,
          requestTimeout: const Duration(seconds: 5),
        );
        addTearDown(host.close);
        await expectLater(
          host
              .chat({
                'messages': [
                  {'role': 'user', 'content': '__stream_error__ secret-text'},
                ],
              })
              .toList()
              .timeout(const Duration(seconds: 2)),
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
                  isNot(contains('exploded')),
                ),
          ),
        );
        expect(launcher.processes, hasLength(1));
        expect(host.isRunning, isTrue);
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'times out a hung request and reaps an exiting process',
      () async {
        final timeoutLauncher = _SpawnLauncher();
        final timeoutHost = realHost(
          timeoutLauncher,
          requestTimeout: const Duration(milliseconds: 250),
        );
        addTearDown(timeoutHost.close);
        await expectLater(
          timeoutHost.chat({
            'messages': [
              {'role': 'user', 'content': '__hang__'},
            ],
          }).toList(),
          throwsA(_failure(ModelPluginFailure.timeout)),
        );
        expect(timeoutHost.isRunning, isFalse);
        expect(timeoutLauncher.processes.single.killed, isTrue);

        final crashLauncher = _SpawnLauncher();
        final crashHost = realHost(crashLauncher);
        addTearDown(crashHost.close);
        await expectLater(
          crashHost.chat({
            'messages': [
              {'role': 'user', 'content': '__exit__ fixture-user-text'},
            ],
          }).toList(),
          throwsA(
            isA<ModelPluginException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ModelPluginFailure.processExited,
                )
                .having(
                  (error) => error.message,
                  'message',
                  isNot(contains('fixture-user-text')),
                ),
          ),
        );
        expect(crashHost.isRunning, isFalse);
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'rejects a mismatched package version and a non-approved entry',
      () async {
        final versionLauncher = _SpawnLauncher();
        final versionHost = realHost(versionLauncher, version: '9.9.9');
        addTearDown(versionHost.close);
        await expectLater(
          versionHost.listModels(),
          throwsA(
            isA<ModelPluginException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ModelPluginFailure.handshakeFailed,
                )
                .having((error) => error.code, 'code', 'invalid_package'),
          ),
        );
        expect(versionHost.isRunning, isFalse);

        final entryLauncher = _SpawnLauncher();
        final entryHost = realHost(
          entryLauncher,
          packageDirectory: invalidDirectory,
        );
        addTearDown(entryHost.close);
        await expectLater(
          entryHost.listModels(),
          throwsA(
            isA<ModelPluginException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ModelPluginFailure.handshakeFailed,
                )
                .having((error) => error.code, 'code', 'invalid_package'),
          ),
        );
        expect(entryHost.isRunning, isFalse);
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );

    test(
      'reclaims an idle Node process and starts a fresh one later',
      () async {
        final launcher = _SpawnLauncher();
        final host = realHost(
          launcher,
          idleTimeout: const Duration(milliseconds: 150),
        );
        addTearDown(host.close);
        final first = await host.chat({
          'messages': [
            {'role': 'user', 'content': 'idle'},
          ],
        }).toList();
        expect(first, isNotEmpty);
        expect(launcher.processes, hasLength(1));
        await _waitUntil(() => !host.isRunning);
        expect(host.isRunning, isFalse);
        final exitCode = await launcher.processes.single.exitCode.timeout(
          const Duration(seconds: 5),
        );
        expect(exitCode, 0);

        final second = await host.chat({
          'messages': [
            {'role': 'user', 'content': 'idle again'},
          ],
        }).toList();
        expect(second, isNotEmpty);
        expect(launcher.processes, hasLength(2));
      },
      skip: testNode == null
          ? 'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.'
          : false,
    );
  });
}

class _ThrowingLauncher implements ModelPluginLauncher {
  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    throw StateError('launch refused');
  }
}
