import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const String _fixturePackage = '@baocode-fixture/offline-adapter-plugin';
const String _fixtureVersion = '0.2.109';
const String _fixtureDigest =
    '8b0b9e4e97aee345d8d2473d829fb3108a6884fc885d1fb72de0af5cae1f2505';
const String _fixtureEntryDigest =
    'd0a8235fcc40e7381d042b340c1be79d2b53b1bde97c1c7f2ea58c871793eafe';
const String _fixtureId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const String _generation = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const String _realPackage = '@magpie-community/opencode-qoder-auth';
const String _realDigest109 =
    '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164';
const String _skipNode =
    'Set BAOCODE_TEST_NODE to an absolute Node executable to run the fixture process.';

const Map<String, Object?> _exchangeData = <String, Object?>{
  'uid': 'fixture-user-1',
  'expiresAtMillis': 4102444800000,
  'syntheticToken': 'synthetic-token-1',
};
const Map<String, Object?> _identityData = <String, Object?>{
  'uid': 'fixture-user-1',
  'label': 'Fixture 用户',
};
const List<Map<String, Object?>> _catalogModels = <Map<String, Object?>>[
  <String, Object?>{'id': 'fixture-model-1', 'name': 'Fixture 模型一'},
  <String, Object?>{'id': 'fixture-model-2', 'name': 'Fixture 模型二'},
];

final Directory _fixtureDir = Directory(
  p.normalize(
    p.join(
      Directory.current.path,
      'test',
      'models',
      'plugins',
      'fixtures',
      'offline-adapter-plugin',
    ),
  ),
);
final File _adapterScript = File(
  p.normalize(
    p.join(
      Directory.current.path,
      'test',
      'models',
      'plugins',
      'fixtures',
      'offline-adapter.mjs',
    ),
  ),
);

class _Waiter {
  _Waiter(this.completer);

  final Completer<Map<String, Object?>> completer;
}

class _Adapter {
  _Adapter(this.process, this.workDirectory) {
    _stdout = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _onLine,
          onError: (Object error, StackTrace stack) {
            _failWaiters(error);
          },
        );
    _stderr = process.stderr.transform(utf8.decoder).listen((chunk) {
      stderr.write(chunk);
    });
    unawaited(
      process.exitCode.then((code) {
        _exitCode = code;
        _failWaiters(StateError('adapter exited with $code'));
      }),
    );
  }

  final Process process;
  final Directory workDirectory;
  final List<Map<String, Object?>> received = <Map<String, Object?>>[];
  final StringBuffer stderr = StringBuffer();
  final List<Map<String, Object?>> _queue = <Map<String, Object?>>[];
  final List<_Waiter> _waiters = <_Waiter>[];
  late final StreamSubscription<String> _stdout;
  late final StreamSubscription<String> _stderr;
  int? _exitCode;
  bool _cleaned = false;

  void _onLine(String line) {
    final Map<String, Object?> frame;
    try {
      frame = (jsonDecode(line) as Map<dynamic, dynamic>)
          .cast<String, Object?>();
    } on Object catch (error) {
      _failWaiters(FormatException('Invalid adapter frame: $line', error));
      return;
    }
    received.add(frame);
    if (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      waiter.completer.complete(frame);
    } else {
      _queue.add(frame);
    }
  }

  void _failWaiters(Object error) {
    for (final waiter in _waiters) {
      if (!waiter.completer.isCompleted) {
        waiter.completer.completeError(error);
      }
    }
    _waiters.clear();
  }

  Future<Map<String, Object?>> nextFrame({
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (_queue.isNotEmpty) {
      return Future<Map<String, Object?>>.value(_queue.removeAt(0));
    }
    final waiter = _Waiter(Completer<Map<String, Object?>>());
    _waiters.add(waiter);
    return waiter.completer.future.timeout(
      timeout,
      onTimeout: () {
        _waiters.remove(waiter);
        throw TimeoutException('Timed out waiting for adapter frame.');
      },
    );
  }

  Future<void> send(Map<String, Object?> frame) async {
    process.stdin.add(utf8.encode('${jsonEncode(frame)}\n'));
    await process.stdin.flush();
  }

  Future<void> closeInput() async {
    try {
      await process.stdin.flush();
    } on Object {
      // Already closed.
    }
    try {
      await process.stdin.close();
    } on Object {
      // Already closed.
    }
  }

  Future<int> waitExit() =>
      process.exitCode.timeout(const Duration(seconds: 10));

  Future<void> cleanup() async {
    if (_cleaned) return;
    _cleaned = true;
    try {
      await process.stdin.close();
    } on Object {
      // Already closed.
    }
    if (_exitCode == null) {
      try {
        process.kill();
      } on Object {
        // Already gone.
      }
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } on Object {
      // Best effort reap.
    }
    await _stdout.cancel();
    await _stderr.cancel();
    try {
      await workDirectory.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup.
    }
  }
}

void main() {
  final rawNode = Platform.environment['BAOCODE_TEST_NODE']?.trim();
  final testNode = rawNode == null || rawNode.isEmpty ? null : rawNode;

  setUpAll(() async {
    if (testNode == null) return;
    expect(p.isAbsolute(testNode), isTrue);
    expect(File(testNode).existsSync(), isTrue);
    expect(_adapterScript.existsSync(), isTrue);
    expect(File(p.join(_fixtureDir.path, 'package.json')).existsSync(), isTrue);
    final attributes = File(p.join(_fixtureDir.path, '.gitattributes'));
    expect(attributes.existsSync(), isTrue);
    expect(attributes.readAsStringSync().trim(), '*.mjs text eol=lf');
    final indexBytes = await File(p.join(_fixtureDir.path, 'index.mjs'))
        .readAsBytes();
    final entryBytes = await File(p.join(_fixtureDir.path, 'opencode.mjs'))
        .readAsBytes();
    expect(
      sha256.convert(indexBytes).toString(),
      _fixtureDigest,
      reason: 'Update the adapter and test when the fixture changes.',
    );
    expect(
      sha256.convert(entryBytes).toString(),
      _fixtureEntryDigest,
      reason: 'Update the adapter and test when the fixture entry changes.',
    );
    expect(indexBytes.contains(13), isFalse);
    expect(entryBytes.contains(13), isFalse);
  });

  Future<_Adapter> launch({
    String site = 'qoder',
    String version = _fixtureVersion,
    Directory? packageDir,
    String? mode,
  }) async {
    final workDirectory = await Directory.systemTemp.createTemp(
      'baocode-offline-adapter-test-',
    );
    final environment = Platform.isWindows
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
          };
    if (mode != null) environment['BAOCODE_OFFLINE_FIXTURE_MODE'] = mode;
    final process = await Process.start(
      testNode!,
      <String>[
        _adapterScript.path,
        (packageDir ?? _fixtureDir).path,
        version,
        site,
      ],
      workingDirectory: workDirectory.path,
      environment: environment,
      includeParentEnvironment: false,
      runInShell: false,
    );
    final adapter = _Adapter(process, workDirectory);
    addTearDown(adapter.cleanup);
    return adapter;
  }

  Future<Directory> copyFixturePackage({
    String? version,
    String? mainOverride,
    String? opencode,
  }) async {
    final directory = await Directory.systemTemp.createTemp(
      'baocode-offline-adapter-pkg-',
    );
    addTearDown(() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Best effort cleanup.
      }
    });
    for (final name in <String>['opencode.mjs', 'index.mjs']) {
      await File(p.join(_fixtureDir.path, name))
          .copy(p.join(directory.path, name));
    }
    final manifest = jsonDecode(
      await File(p.join(_fixtureDir.path, 'package.json')).readAsString(),
    ) as Map<String, Object?>;
    if (version != null) manifest['version'] = version;
    if (mainOverride != null) manifest['main'] = mainOverride;
    await File(p.join(directory.path, 'package.json'))
        .writeAsString(jsonEncode(manifest));
    if (opencode != null) {
      await File(p.join(directory.path, 'opencode.mjs'))
          .writeAsString(opencode);
    }
    return directory;
  }

  Map<String, Object?> hello({
    required String purpose,
    String site = 'qoder',
    String package = _fixturePackage,
    String version = _fixtureVersion,
    String digest = _fixtureDigest,
    int maxPolls = 3,
    int pollIntervalMillis = 10,
  }) => <String, Object?>{
    'type': 'hello',
    'id': _fixtureId,
    'protocol': pluginOfflineProtocol,
    'protocolVersion': pluginOfflineProtocolVersion,
    'site': site,
    'package': package,
    'packageVersion': version,
    'packageDigest': digest,
    'purpose': purpose,
    'generation': _generation,
    'maxFrameBytes': 64 * 1024,
    if (purpose == 'simulated-auth') 'maxPolls': maxPolls,
    if (purpose == 'simulated-auth') 'pollIntervalMillis': pollIntervalMillis,
  };

  Future<void> expectReady(
    _Adapter adapter,
    Map<String, Object?> handshake,
  ) async {
    final frame = await adapter.nextFrame();
    expect(frame, <String, Object?>{
      'type': 'ready',
      'id': handshake['id'],
      'protocol': pluginOfflineProtocol,
      'protocolVersion': pluginOfflineProtocolVersion,
      'site': handshake['site'],
      'package': handshake['package'],
      'packageVersion': handshake['packageVersion'],
      'packageDigest': handshake['packageDigest'],
      'purpose': handshake['purpose'],
      'generation': handshake['generation'],
    });
  }

  Future<void> expectRequest(
    _Adapter adapter,
    Map<String, Object?> handshake,
    int seq,
    String op,
  ) async {
    final frame = await adapter.nextFrame();
    expect(frame, <String, Object?>{
      'type': 'request',
      'id': handshake['id'],
      'seq': seq,
      'op': op,
    });
  }

  Map<String, Object?> response(
    Map<String, Object?> handshake,
    int seq,
    Map<String, Object?> data,
  ) => <String, Object?>{
    'type': 'response',
    'id': handshake['id'],
    'seq': seq,
    'data': data,
  };

  Future<void> expectError(_Adapter adapter, String id, String code) async {
    final frame = await adapter.nextFrame();
    expect(frame, <String, Object?>{'type': 'error', 'id': id, 'code': code});
    expect(await adapter.waitExit(), 1);
    expect(adapter.stderr.toString(), isEmpty);
  }

  Future<void> expectHandshakeFailure({
    required Map<String, Object?> handshake,
    required String code,
    String site = 'qoder',
    String version = _fixtureVersion,
    Directory? packageDir,
  }) async {
    final adapter = await launch(
      site: site,
      version: version,
      packageDir: packageDir,
    );
    await adapter.send(handshake);
    await expectError(adapter, handshake['id'] as String, code);
  }

  Future<void> runAuthSuccess(
    _Adapter adapter, {
    String site = 'qoder',
    String version = _fixtureVersion,
    int pendingPolls = 1,
    int maxPolls = 3,
  }) async {
    final handshake = hello(
      purpose: 'simulated-auth',
      site: site,
      version: version,
      maxPolls: maxPolls,
    );
    await adapter.send(handshake);
    await expectReady(adapter, handshake);
    var seq = 0;
    for (var index = 0; index < pendingPolls; index += 1) {
      seq += 1;
      await expectRequest(adapter, handshake, seq, 'auth.poll');
      await adapter.send(
        response(handshake, seq, <String, Object?>{'status': 'pending'}),
      );
    }
    seq += 1;
    await expectRequest(adapter, handshake, seq, 'auth.poll');
    await adapter.send(
      response(handshake, seq, <String, Object?>{'status': 'approved'}),
    );
    seq += 1;
    await expectRequest(adapter, handshake, seq, 'auth.exchange');
    await adapter.send(response(handshake, seq, _exchangeData));
    seq += 1;
    await expectRequest(adapter, handshake, seq, 'auth.identity');
    await adapter.send(response(handshake, seq, _identityData));
    final complete = await adapter.nextFrame();
    expect(complete, <String, Object?>{
      'type': 'complete',
      'id': handshake['id'],
      'seq': seq + 1,
      'result': <String, Object?>{
        'uid': _exchangeData['uid'],
        'expiresAtMillis': _exchangeData['expiresAtMillis'],
        'syntheticToken': _exchangeData['syntheticToken'],
        'identity': _identityData,
      },
    });
    await adapter.closeInput();
    expect(await adapter.waitExit(), 0);
    expect(adapter.stderr.toString(), isEmpty);
  }

  Future<void> drivePatExchangeAndIdentity(
    _Adapter adapter,
    Map<String, Object?> handshake,
  ) async {
    await expectRequest(adapter, handshake, 1, 'auth.exchange');
    await adapter.send(response(handshake, 1, _exchangeData));
    await expectRequest(adapter, handshake, 2, 'auth.identity');
    await adapter.send(response(handshake, 2, _identityData));
  }

  Future<void> runPatSuccess(
    _Adapter adapter, {
    String site = 'qoder',
    String version = _fixtureVersion,
  }) async {
    final handshake = hello(
      purpose: 'simulated-pat',
      site: site,
      version: version,
    );
    await adapter.send(handshake);
    await expectReady(adapter, handshake);
    await drivePatExchangeAndIdentity(adapter, handshake);
    final complete = await adapter.nextFrame();
    expect(complete, <String, Object?>{
      'type': 'complete',
      'id': handshake['id'],
      'seq': 3,
      'result': <String, Object?>{
        'uid': _exchangeData['uid'],
        'expiresAtMillis': _exchangeData['expiresAtMillis'],
        'syntheticToken': _exchangeData['syntheticToken'],
        'identity': _identityData,
      },
    });
    await adapter.closeInput();
    expect(await adapter.waitExit(), 0);
    expect(adapter.stderr.toString(), isEmpty);
  }

  void expectNoPatLeak(_Adapter adapter) {
    expect(adapter.received.toString(), isNot(contains('pt-fixture')));
    expect(adapter.stderr.toString(), isNot(contains('pt-fixture')));
  }

  Future<Map<String, Object?>> openCatalog(
    _Adapter adapter, {
    String site = 'qoder',
    String version = _fixtureVersion,
  }) async {
    final handshake = hello(
      purpose: 'simulated-catalog',
      site: site,
      version: version,
    );
    await adapter.send(handshake);
    await expectReady(adapter, handshake);
    await expectRequest(adapter, handshake, 1, 'catalog');
    await adapter.send(
      response(handshake, 1, <String, Object?>{'models': _catalogModels}),
    );
    return handshake;
  }

  group('offline v2 adapter handshake and package policy', () {
    test('rejects protocol, site, package and version mismatches', () async {
      await expectHandshakeFailure(
        handshake: hello(purpose: 'simulated-auth')..['protocolVersion'] = 1,
        code: 'version_mismatch',
      );
      await expectHandshakeFailure(
        handshake: hello(purpose: 'simulated-auth', site: 'qoder-cn'),
        code: 'site_mismatch',
      );
      await expectHandshakeFailure(
        handshake: hello(purpose: 'simulated-catalog', digest: '0' * 64),
        code: 'invalid_handshake',
      );
      await expectHandshakeFailure(
        handshake: hello(
          purpose: 'simulated-catalog',
          package: _realPackage,
          digest: _realDigest109,
        ),
        code: 'invalid_handshake',
      );
      await expectHandshakeFailure(
        handshake: hello(
          purpose: 'simulated-catalog',
          package: _realPackage,
          digest: _fixtureDigest,
        ),
        code: 'invalid_handshake',
      );
      await expectHandshakeFailure(
        handshake: hello(purpose: 'simulated-catalog', version: '0.2.108'),
        code: 'invalid_handshake',
        version: '0.2.108',
      );
      final adapter = await launch(version: '0.2.107');
      await expectError(adapter, '', 'invalid_handshake');
    }, skip: testNode == null ? _skipNode : false);

    test(
      'rejects wrong entries, tampered and oversized opencode before import',
      () async {
        final wrongMain = await copyFixturePackage(mainOverride: './index.mjs');
        await expectHandshakeFailure(
          handshake: hello(purpose: 'simulated-auth'),
          code: 'invalid_handshake',
          packageDir: wrongMain,
        );
        const tamperedEntry =
            'import { writeFileSync } from "node:fs";\n'
            'writeFileSync(new URL("./entry-imported.marker", import.meta.url), "imported");\n'
            'export const NotAFactory = 1;\n';
        final tampered = await copyFixturePackage(opencode: tamperedEntry);
        await expectHandshakeFailure(
          handshake: hello(purpose: 'simulated-catalog'),
          code: 'invalid_handshake',
          packageDir: tampered,
        );
        final markerFile = File(p.join(tampered.path, 'entry-imported.marker'));
        expect(markerFile.existsSync(), isFalse);

        final padding = List<String>.filled(64 * 1024, 'x').join();
        final oversized = await copyFixturePackage(
          opencode: '$tamperedEntry// $padding\n',
        );
        await expectHandshakeFailure(
          handshake: hello(purpose: 'simulated-catalog'),
          code: 'invalid_handshake',
          packageDir: oversized,
        );
        expect(
          File(p.join(oversized.path, 'entry-imported.marker')).existsSync(),
          isFalse,
        );
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'rejects symlinked package directories and files on POSIX',
      () async {
        final temp = await Directory.systemTemp.createTemp(
          'baocode-offline-adapter-link-',
        );
        addTearDown(() async {
          try {
            await temp.delete(recursive: true);
          } on FileSystemException {
            // Best effort cleanup.
          }
        });
        final source = File(p.join(_fixtureDir.path, 'index.mjs'));
        final linkedFileDir = Directory(p.join(temp.path, 'linked-file'));
        await linkedFileDir.create();
        for (final name in <String>['package.json', 'opencode.mjs']) {
          await File(p.join(_fixtureDir.path, name))
              .copy(p.join(linkedFileDir.path, name));
        }
        await Link(p.join(linkedFileDir.path, 'index.mjs')).create(source.path);
        await expectHandshakeFailure(
          handshake: hello(purpose: 'simulated-auth'),
          code: 'invalid_handshake',
          packageDir: linkedFileDir,
        );

        final linkedDir = Link(p.join(temp.path, 'linked-dir'));
        await linkedDir.create(_fixtureDir.path);
        await expectHandshakeFailure(
          handshake: hello(purpose: 'simulated-auth'),
          code: 'invalid_handshake',
          packageDir: Directory(linkedDir.path),
        );
      },
      skip: testNode == null
          ? _skipNode
          : Platform.isWindows
          ? 'Symlink creation is not guaranteed on Windows test hosts.'
          : false,
    );
  });

  group('offline v2 adapter simulated auth', () {
    test(
      'maps pending, poll, exchange and identity for both sites and versions',
      () async {
        final older = await copyFixturePackage(version: '0.2.108');
        final cases = <({String site, String version, Directory? dir})>[
          (site: 'qoder', version: '0.2.109', dir: null),
          (site: 'qoder-cn', version: '0.2.109', dir: null),
          (site: 'qoder', version: '0.2.108', dir: older),
        ];
        for (final entry in cases) {
          final adapter = await launch(
            site: entry.site,
            version: entry.version,
            packageDir: entry.dir,
          );
          await runAuthSuccess(
            adapter,
            site: entry.site,
            version: entry.version,
          );
        }
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'cancels cleanly, expires after max polls and rejects bad hooks',
      () async {
        final cancelled = await launch();
        final cancelHello = hello(purpose: 'simulated-auth');
        await cancelled.send(cancelHello);
        await expectReady(cancelled, cancelHello);
        await expectRequest(cancelled, cancelHello, 1, 'auth.poll');
        await cancelled.send(
          response(cancelHello, 1, <String, Object?>{'status': 'pending'}),
        );
        await cancelled.closeInput();
        expect(await cancelled.waitExit(), 0);
        expect(cancelled.stderr.toString(), isEmpty);

        final expiring = await launch();
        final expireHello = hello(purpose: 'simulated-auth', maxPolls: 2);
        await expiring.send(expireHello);
        await expectReady(expiring, expireHello);
        for (var seq = 1; seq <= 2; seq += 1) {
          await expectRequest(expiring, expireHello, seq, 'auth.poll');
          await expiring.send(
            response(expireHello, seq, <String, Object?>{'status': 'pending'}),
          );
        }
        await expectError(expiring, _fixtureId, 'expired');

        for (final mode in <String>['auth-bad-url', 'auth-bad-method']) {
          final adapter = await launch(mode: mode);
          final handshake = hello(purpose: 'simulated-auth');
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await expectError(adapter, _fixtureId, 'invalid_message');
          expect(adapter.received.toString(), isNot(contains('evil.invalid')));
        }

        for (final entry in <({String mode, String raw})>[
          (mode: 'auth-bad-result', raw: 'pt-real-credential'),
          (
            mode: 'auth-bad-machine',
            raw: '00000000-0000-4000-8000-000000000000',
          ),
        ]) {
          final adapter = await launch(mode: entry.mode);
          final handshake = hello(purpose: 'simulated-auth');
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await expectRequest(adapter, handshake, 1, 'auth.poll');
          await adapter.send(
            response(handshake, 1, <String, Object?>{'status': 'approved'}),
          );
          await expectRequest(adapter, handshake, 2, 'auth.exchange');
          await adapter.send(response(handshake, 2, _exchangeData));
          await expectRequest(adapter, handshake, 3, 'auth.identity');
          await adapter.send(response(handshake, 3, _identityData));
          await expectError(adapter, _fixtureId, 'invalid_message');
          expect(adapter.received.toString(), isNot(contains(entry.raw)));
        }
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'accepts a matching machineId without exposing it on the pipe',
      () async {
        final adapter = await launch(mode: 'auth-fixed-machine');
        await runAuthSuccess(adapter);
        expect(
          adapter.received.toString(),
          isNot(contains('11111111-1111-4111-8111-111111111111')),
        );
        expect(
          adapter.stderr.toString(),
          isNot(contains('11111111-1111-4111-8111-111111111111')),
        );
      },
      skip: testNode == null ? _skipNode : false,
    );
  });

  group('offline v2 adapter simulated PAT', () {
    test('maps exchange, identity and complete for both sites and versions '
        'without exposing pat', () async {
      final older = await copyFixturePackage(version: '0.2.108');
      final cases = <({String site, String version, Directory? dir})>[
        (site: 'qoder', version: '0.2.109', dir: null),
        (site: 'qoder-cn', version: '0.2.109', dir: null),
        (site: 'qoder', version: '0.2.108', dir: older),
        (site: 'qoder-cn', version: '0.2.108', dir: older),
      ];
      for (final entry in cases) {
        final adapter = await launch(
          site: entry.site,
          version: entry.version,
          packageDir: entry.dir,
        );
        await runPatSuccess(adapter, site: entry.site, version: entry.version);
        expectNoPatLeak(adapter);
      }
    }, skip: testNode == null ? _skipNode : false);

    test('selects unique oauth hooks independent of order and label', () async {
      final browser = await launch(mode: 'auth-reordered');
      await runAuthSuccess(browser);
      expectNoPatLeak(browser);

      final pat = await launch(mode: 'auth-reordered');
      await runPatSuccess(pat);
      expectNoPatLeak(pat);
    }, skip: testNode == null ? _skipNode : false);

    test('rejects ambiguous or unavailable oauth hooks', () async {
      for (final entry in <({String mode, String purpose})>[
        (mode: 'pat-dup', purpose: 'simulated-pat'),
        (mode: 'auth-dup-browser', purpose: 'simulated-auth'),
      ]) {
        final adapter = await launch(mode: entry.mode);
        final handshake = hello(purpose: entry.purpose);
        await adapter.send(handshake);
        await expectReady(adapter, handshake);
        await expectError(adapter, _fixtureId, 'unavailable');
        expectNoPatLeak(adapter);
      }
    }, skip: testNode == null ? _skipNode : false);

    test(
      'rejects invalid pat authorize results and cross-site fetches',
      () async {
        for (final mode in <String>['pat-bad-url', 'pat-bad-method']) {
          final adapter = await launch(mode: mode);
          final handshake = hello(purpose: 'simulated-pat');
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await expectError(adapter, _fixtureId, 'invalid_message');
          expect(adapter.received.toString(), isNot(contains('evil.invalid')));
          expectNoPatLeak(adapter);
        }
        for (final site in <String>['qoder', 'qoder-cn']) {
          final adapter = await launch(site: site, mode: 'pat-cross-site');
          final handshake = hello(purpose: 'simulated-pat', site: site);
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await expectError(adapter, _fixtureId, 'invalid_message');
          expectNoPatLeak(adapter);
        }
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'rejects callback failures, ordering violations and duplicates',
      () async {
        for (final entry in <({String mode, String code})>[
          (mode: 'pat-callback-throw', code: 'unavailable'),
          (mode: 'pat-userinfo-first', code: 'invalid_message'),
        ]) {
          final adapter = await launch(mode: entry.mode);
          final handshake = hello(purpose: 'simulated-pat');
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await expectError(adapter, _fixtureId, entry.code);
          expectNoPatLeak(adapter);
        }

        final duplicate = await launch(mode: 'pat-double-exchange');
        final handshake = hello(purpose: 'simulated-pat');
        await duplicate.send(handshake);
        await expectReady(duplicate, handshake);
        await expectRequest(duplicate, handshake, 1, 'auth.exchange');
        await duplicate.send(response(handshake, 1, _exchangeData));
        await expectError(duplicate, _fixtureId, 'invalid_message');
        expectNoPatLeak(duplicate);
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'rejects incomplete or altered pat callback results without leaking pat',
      () async {
        for (final mode in <String>[
          'pat-bad-result',
          'pat-missing-field',
          'pat-missing-pat',
          'pat-device-token',
          'pat-bad-auth-flag',
          'pat-bad-machine',
        ]) {
          final adapter = await launch(mode: mode);
          final handshake = hello(purpose: 'simulated-pat');
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await drivePatExchangeAndIdentity(adapter, handshake);
          await expectError(adapter, _fixtureId, 'invalid_message');
          expectNoPatLeak(adapter);
        }
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'cancels pat callbacks cleanly and rejects poll-style handshakes',
      () async {
        for (final phase in <String>['exchange', 'identity']) {
          final adapter = await launch();
          final handshake = hello(purpose: 'simulated-pat');
          await adapter.send(handshake);
          await expectReady(adapter, handshake);
          await expectRequest(adapter, handshake, 1, 'auth.exchange');
          if (phase == 'identity') {
            await adapter.send(response(handshake, 1, _exchangeData));
            await expectRequest(adapter, handshake, 2, 'auth.identity');
          }
          await adapter.closeInput();
          expect(await adapter.waitExit(), 0);
          expect(adapter.stderr.toString(), isEmpty);
          expect(
            adapter.received.any((frame) => frame['type'] == 'complete'),
            isFalse,
          );
          expectNoPatLeak(adapter);
        }
        await expectHandshakeFailure(
          handshake: hello(purpose: 'simulated-pat')
            ..['maxPolls'] = 3
            ..['pollIntervalMillis'] = 10,
          code: 'invalid_handshake',
        );
      },
      skip: testNode == null ? _skipNode : false,
    );
  });

  group('offline v2 adapter catalog', () {
    test(
      'publishes only a plugin catalog matching the simulated service',
      () async {
        final adapter = await launch(site: 'qoder-cn');
        final handshake = await openCatalog(adapter, site: 'qoder-cn');
        final complete = await adapter.nextFrame();
        expect(complete, <String, Object?>{
          'type': 'complete',
          'id': handshake['id'],
          'seq': 2,
          'result': <String, Object?>{'models': _catalogModels},
        });
        await adapter.closeInput();
        expect(await adapter.waitExit(), 0);
        expect(adapter.stderr.toString(), isEmpty);
      },
      skip: testNode == null ? _skipNode : false,
    );

    test(
      'reports catalog_unavailable for input and symbol fallbacks',
      () async {
        for (final mode in <String>['catalog-input', 'catalog-symbol']) {
          final adapter = await launch(mode: mode);
          final handshake = await openCatalog(adapter);
          await expectError(
            adapter,
            handshake['id'] as String,
            'catalog_unavailable',
          );
        }
      },
      skip: testNode == null ? _skipNode : false,
    );

    test('rejects a plugin catalog that differs from the service', () async {
      final adapter = await launch(mode: 'catalog-mismatch');
      final handshake = await openCatalog(adapter);
      await expectError(adapter, handshake['id'] as String, 'invalid_message');
    }, skip: testNode == null ? _skipNode : false);
  });
}
