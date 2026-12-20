import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/models/plugins/linux_plugin_preflight.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/plugins/plugin_packages.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

String _sha256Hex(List<int> bytes) => crypto.sha256.convert(bytes).toString();
String _sha512Hex(List<int> bytes) => crypto.sha512.convert(bytes).toString();

Map<String, List<int>> _validFiles(String version) => {
  'package.json': utf8.encode(
    '${jsonEncode({'name': pluginPackageName, 'version': version, 'main': './opencode.mjs', 'type': 'module'})}\n',
  ),
  'index.mjs': utf8.encode('// index $version\n'),
  'opencode.mjs': utf8.encode('// opencode shared\n'),
  'LICENSE-CLIProxyAPI': utf8.encode('// license\n'),
};

Uint8List _tarGz(Map<String, List<int>> files) {
  final out = BytesBuilder(copy: false);
  for (final entry in files.entries) {
    final content = entry.value;
    final header = Uint8List(512);
    void put(int offset, int length, String value) {
      final bytes = ascii.encode(value);
      final count = bytes.length < length ? bytes.length : length;
      header.setRange(offset, offset + count, bytes);
    }

    put(0, 100, entry.key);
    put(100, 8, '0000644\x00');
    put(108, 8, '0000000\x00');
    put(116, 8, '0000000\x00');
    put(124, 12, '${content.length.toRadixString(8).padLeft(11, '0')}\x00');
    put(136, 12, '00000000000\x00');
    for (var i = 148; i < 156; i++) {
      header[i] = 0x20;
    }
    header[156] = 0x30;
    put(257, 6, 'ustar\x00');
    put(263, 2, '00');
    var checksum = 0;
    for (final byte in header) {
      checksum += byte;
    }
    put(148, 8, '${checksum.toRadixString(8).padLeft(6, '0')}\x00 ');
    out.add(header);
    out.add(content);
    final padding = (512 - content.length % 512) % 512;
    if (padding > 0) out.add(Uint8List(padding));
  }
  out.add(Uint8List(1024));
  return Uint8List.fromList(gzip.encode(out.takeBytes()));
}

class _Sample {
  _Sample(this.version, {Map<String, List<int>>? files})
    : files = files ?? _validFiles(version) {
    archive = _tarGz({
      for (final entry in this.files.entries)
        'package/${entry.key}': entry.value,
    });
  }

  final String version;
  final Map<String, List<int>> files;
  late final List<int> archive;

  PluginPackageRelease release({
    String? archiveSha512,
    String? licenseSha256,
  }) => PluginPackageRelease(
    version: version,
    archiveSha512: archiveSha512 ?? _sha512Hex(archive),
    packageJsonSha256: _sha256Hex(files['package.json']!),
    indexMjsSha256: _sha256Hex(files['index.mjs']!),
    opencodeMjsSha256: _sha256Hex(files['opencode.mjs']!),
    licenseSha256: licenseSha256 ?? _sha256Hex(files['LICENSE-CLIProxyAPI']!),
  );
}

class _ArchiveDownloader {
  _ArchiveDownloader(this.archives);

  final Map<String, List<int>> archives;
  int calls = 0;
  final List<String> versions = [];
  Object? error;
  Completer<void>? gate;
  Completer<void>? started;

  Future<void> call(
    PluginPackageRelease release,
    File destination, {
    void Function(int received, int total)? onProgress,
    Future<void>? cancel,
  }) async {
    calls++;
    versions.add(release.version);
    final startedCompleter = started;
    if (startedCompleter != null && !startedCompleter.isCompleted) {
      startedCompleter.complete();
    }
    final gateCompleter = gate;
    if (gateCompleter != null) await gateCompleter.future;
    final failure = error;
    if (failure != null) throw failure;
    final bytes = archives[release.version];
    if (bytes == null) throw StateError('No archive for ${release.version}');
    await destination.parent.create(recursive: true);
    final sink = destination.openWrite();
    try {
      for (var offset = 0; offset < bytes.length; offset += 7) {
        final end = offset + 7 > bytes.length ? bytes.length : offset + 7;
        sink.add(bytes.sublist(offset, end));
        onProgress?.call(end, bytes.length);
      }
    } finally {
      await sink.close();
    }
  }
}

class _RecordingPreflight {
  final List<PluginPreflightRequest> requests = [];
  final List<bool> fileExistedAtCall = [];
  Completer<void>? gate;
  Object? error;

  int get calls => requests.length;

  Future<void> call(PluginPreflightRequest request) async {
    requests.add(request);
    fileExistedAtCall.add(
      File(p.join(request.packageDirectory, 'package.json')).existsSync(),
    );
    final gateCompleter = gate;
    if (gateCompleter != null) await gateCompleter.future;
    final failure = error;
    if (failure != null) throw failure;
  }
}

class _CatalogLauncher implements ModelPluginLauncher {
  _CatalogLauncher(this.catalogFor);

  final Object? Function(ModelPluginSite site) catalogFor;
  final List<ModelPluginProcessSpec> specs = [];
  final List<_CatalogSession> sessions = [];

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    specs.add(spec);
    final session = _CatalogSession(spec, catalogFor(spec.site));
    sessions.add(session);
    return session;
  }
}

class _CatalogSession implements ModelPluginProcess {
  _CatalogSession(this.spec, this.catalog);

  final ModelPluginProcessSpec spec;
  final Object? catalog;
  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final Completer<int> _exit = Completer<int>();
  final List<int> _input = [];
  final List<Map<String, Object?>> frames = [];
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
      if (_input.isEmpty) continue;
      final frame = (jsonDecode(utf8.decode(_input)) as Map)
          .cast<String, Object?>();
      _input.clear();
      frames.add(frame);
      if (frame['type'] == 'hello') {
        _send({
          'type': 'ready',
          'id': frame['id'],
          'protocol': modelPluginProtocol,
          'protocolVersion': modelPluginProtocolVersion,
          'site': spec.site.wireName,
          'package': modelPluginPackageName,
          'packageVersion': spec.packageVersion,
        });
      } else if (frame['type'] == 'models') {
        _send({'type': 'result', 'id': frame['id'], 'value': catalog});
      }
    }
  }

  void _send(Map<String, Object?> frame) {
    if (_stdout.isClosed) return;
    _stdout.add(utf8.encode('${jsonEncode(frame)}\n'));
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
}

PluginPackageCatalogPreflight _catalogPreflight({
  required String hostScriptPath,
  required ModelPluginLauncher launcher,
}) => PluginPackageCatalogPreflight(
  nodeExecutable: p.join(
    File(hostScriptPath).parent.path,
    Platform.isWindows ? 'node.exe' : 'node',
  ),
  hostScriptPath: hostScriptPath,
  launcher: launcher,
  handshakeTimeout: const Duration(seconds: 2),
  requestTimeout: const Duration(seconds: 2),
  closeGrace: const Duration(milliseconds: 100),
);

class _Env {
  _Env(this.root);

  final Directory root;

  String get packagesDir =>
      p.join(root.path, 'model-plugins', 'packages', pluginPackageId);
  String get stateFile =>
      p.join(root.path, 'model-plugins', 'state', 'plugin-packages.json');
  String versionDir(String version) => p.join(packagesDir, version);

  List<String> installedVersions() {
    final dir = Directory(packagesDir);
    if (!dir.existsSync()) return const [];
    return [
      for (final entity in dir.listSync(followLinks: false))
        if (entity is Directory && !p.basename(entity.path).startsWith('.tmp-'))
          p.basename(entity.path),
    ]..sort();
  }

  List<String> stagingEntries() {
    final dir = Directory(packagesDir);
    if (!dir.existsSync()) return const [];
    return [
      for (final entity in dir.listSync(followLinks: false))
        if (p.basename(entity.path).startsWith('.tmp-')) entity.path,
    ];
  }

  Future<void> writeRawState(String text) async {
    final file = File(stateFile);
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
  }
}

TypeMatcher<PluginPackageException> _failure(PluginPackageFailure failure) =>
    isA<PluginPackageException>().having(
      (error) => error.failure,
      'failure',
      failure,
    );
Future<void> _waitUntil(bool Function() condition, {int tries = 300}) async {
  for (var i = 0; i < tries; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The expected condition was not reached.');
}

void main() {
  late Directory root;
  late _Env env;
  late _Sample sample108;
  late _Sample sample109;
  late PluginPackageCatalog catalog;

  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'baocode-plugin-packages-test-',
    );
    env = _Env(root);
    sample108 = _Sample('0.2.108');
    sample109 = _Sample('0.2.109');
    catalog = PluginPackageCatalog([sample108.release(), sample109.release()]);
  });

  tearDown(() async {
    try {
      if (root.existsSync()) await root.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup of our own temporary fixture.
    }
  });

  _ArchiveDownloader downloader() => _ArchiveDownloader({
    '0.2.108': sample108.archive,
    '0.2.109': sample109.archive,
  });

  PluginPackageManager manager({
    PluginPackageCatalog? packageCatalog,
    _ArchiveDownloader? archiveDownloader,
    _RecordingPreflight? preflight,
    PluginPackageDownloader? downloaderOverride,
    PluginPackagePreflight? preflightOverride,
  }) => PluginPackageManager(
    root: root.path,
    catalog: packageCatalog ?? catalog,
    downloader: downloaderOverride ?? (archiveDownloader ?? downloader()).call,
    preflight: preflightOverride ?? (preflight ?? _RecordingPreflight()).call,
  );

  test('pins only the two approved releases and their verified digests', () {
    final builtIn = PluginPackageCatalog.builtIn;
    expect(builtIn.versions, ['0.2.108', '0.2.109']);
    expect(builtIn.latestVersion, '0.2.109');
    expect(builtIn.release('0.2.110'), isNull);
    final old = builtIn.release('0.2.108')!;
    expect(
      old.archiveSha512,
      '1ff65e4eecc3f8c7ec15acea72dc5962110c02c3002971e2ae4149c915e17047'
      'e75ce1e45e9d4d687ab3e758167294a6f0909c32956c7253cf35564a1ca7ef08',
    );
    expect(
      old.packageJsonSha256,
      'a000a320dcc6e44514590f2e4864685fc7f177989935c2f6b02cdd3d33bb3fc7',
    );
    expect(
      old.indexMjsSha256,
      '07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed',
    );
    expect(
      old.opencodeMjsSha256,
      '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
    );
    expect(
      old.licenseSha256,
      '879792e89cf1bdd6a8d446033ec87e30496f97dcafc4656dc53f641509b346a6',
    );
    final latest = builtIn.release('0.2.109')!;
    expect(
      latest.archiveSha512,
      '298f5f30ae85983880f7ac46bf8ec4e4ebd56f05046ee2f4e363d2644a43cef'
      '6309fe17266128b278d61083785fbf26c648e6e2e2d9befd2ce8549b38fe61aaf',
    );
    expect(
      latest.packageJsonSha256,
      'a7080678f5c9089c9f16a9a1800deea859aa54a9dc4d8402b236a4fcbad1ac9b',
    );
    expect(
      latest.indexMjsSha256,
      '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
    );
    expect(
      latest.opencodeMjsSha256,
      '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
    );
    expect(
      latest.licenseSha256,
      '879792e89cf1bdd6a8d446033ec87e30496f97dcafc4656dc53f641509b346a6',
    );
  });

  test('only builds and allows the fixed registry archive URL', () {
    final url = pluginPackageArchiveUrl('0.2.109');
    expect(
      url.toString(),
      'https://registry.npmjs.org/@magpie-community/opencode-qoder-auth/'
      '-/opencode-qoder-auth-0.2.109.tgz',
    );
    expect(isAllowedPluginPackageArchiveUrl(url, '0.2.109'), isTrue);
    expect(
      isAllowedPluginPackageArchiveUrl(
        Uri.parse(url.toString().replaceFirst('https', 'http')),
        '0.2.109',
      ),
      isFalse,
    );
    expect(
      isAllowedPluginPackageArchiveUrl(
        Uri.parse(
          url.toString().replaceFirst(
            'registry.npmjs.org',
            'registry.npmjs.org:8443',
          ),
        ),
        '0.2.109',
      ),
      isFalse,
    );
    expect(
      isAllowedPluginPackageArchiveUrl(
        Uri.parse(
          url.toString().replaceFirst('registry.npmjs.org', 'example.com'),
        ),
        '0.2.109',
      ),
      isFalse,
    );
    expect(
      isAllowedPluginPackageArchiveUrl(
        Uri.parse('${url.toString()}?download=1'),
        '0.2.109',
      ),
      isFalse,
    );
    expect(
      isAllowedPluginPackageArchiveUrl(
        Uri.parse(
          url.toString().replaceFirst('opencode-qoder-auth-0.2.109', 'other'),
        ),
        '0.2.109',
      ),
      isFalse,
    );
    expect(
      isAllowedPluginPackageArchiveUrl(
        Uri.parse(url.toString().replaceFirst('0.2.109.tgz', '0.2.108.tgz')),
        '0.2.109',
      ),
      isFalse,
    );
    for (final version in [
      '',
      'latest',
      'v0.2.109',
      '../0.2.109',
      '0.2.109/../../x',
      '0.2.109\n',
    ]) {
      expect(
        () => pluginPackageArchiveUrl(version),
        throwsA(_failure(PluginPackageFailure.invalidVersion)),
        reason: version,
      );
      expect(isAllowedPluginPackageArchiveUrl(url, version), isFalse);
    }
  });

  test(
    'offline catalog preflight accepts real Map and legacy List catalogs',
    () async {
      final host = File(p.join(root.path, 'host.mjs'))
        ..writeAsStringSync('// trusted host fixture\n');
      final packageDir = Directory(p.join(root.path, 'plugin'))..createSync();
      final request = PluginPreflightRequest(
        version: '0.2.109',
        packageDirectory: packageDir.path,
        packageName: pluginPackageName,
        entry: pluginPackageEntry,
      );
      final intl = {
        for (var i = 0; i < 17; i++)
          'qoder-model-$i': {'id': 'qoder-model-$i', 'object': 'model'},
      };
      final cn = {
        for (var i = 0; i < 4; i++)
          'qoder-cn-model-$i': {'id': 'qoder-cn-model-$i', 'object': 'model'},
      };
      final mapLauncher = _CatalogLauncher(
        (site) => site == ModelPluginSite.qoder ? intl : cn,
      );
      await _catalogPreflight(
        hostScriptPath: host.path,
        launcher: mapLauncher,
      ).call(request);
      expect(mapLauncher.specs.map((spec) => spec.site).toList(), [
        ModelPluginSite.qoder,
        ModelPluginSite.qoderCn,
      ]);
      expect(mapLauncher.sessions, hasLength(2));
      for (final session in mapLauncher.sessions) {
        final hello = session.frames
            .where((frame) => frame['type'] == 'hello')
            .single;
        expect(hello['account'], '');
        expect(session.inputClosed, isTrue);
      }

      final listLauncher = _CatalogLauncher(
        (site) => [
          {
            'id': '${site.wireName}-fixture-model',
            'object': 'model',
            'owned_by': site.wireName,
          },
        ],
      );
      await _catalogPreflight(
        hostScriptPath: host.path,
        launcher: listLauncher,
      ).call(request);
      expect(listLauncher.sessions, hasLength(2));
      for (final session in listLauncher.sessions) {
        expect(session.inputClosed, isTrue);
      }
    },
  );

  test(
    'offline catalog preflight rejects empty and malformed catalogs',
    () async {
      final host = File(p.join(root.path, 'host.mjs'))
        ..writeAsStringSync('// trusted host fixture\n');
      final packageDir = Directory(p.join(root.path, 'plugin'))..createSync();
      final request = PluginPreflightRequest(
        version: '0.2.109',
        packageDirectory: packageDir.path,
        packageName: pluginPackageName,
        entry: pluginPackageEntry,
      );
      final cases = <(String, Object?)>[
        ('null', null),
        ('empty map', <String, Object?>{}),
        ('empty list', <Object?>[]),
        ('string', 'models'),
        ('number', 17),
        ('bool', true),
        (
          'blank map key',
          {
            ' ': {'id': 'm'},
          },
        ),
        ('non-map value', {'m': 'model'}),
        ('empty map value', {'m': <String, Object?>{}}),
        ('null map value', {'m': null}),
        (
          'empty list id',
          [
            {'id': ''},
          ],
        ),
        (
          'missing list id',
          [
            {'name': 'm'},
          ],
        ),
        ('blank list item', [' ']),
        ('null list item', [null]),
      ];
      for (final entry in cases) {
        final launcher = _CatalogLauncher((_) => entry.$2);
        await expectLater(
          _catalogPreflight(
            hostScriptPath: host.path,
            launcher: launcher,
          ).call(request),
          throwsA(_failure(PluginPackageFailure.preflightFailed)),
          reason: entry.$1,
        );
        expect(launcher.sessions, isNotEmpty, reason: entry.$1);
        for (final session in launcher.sessions) {
          expect(session.inputClosed, isTrue, reason: entry.$1);
        }
      }

      final validMap = {
        'qoder-model': {'id': 'qoder-model', 'object': 'model'},
      };
      final secondSiteEmpty = _CatalogLauncher(
        (site) => site == ModelPluginSite.qoder
            ? validMap
            : const <String, Object?>{},
      );
      await expectLater(
        _catalogPreflight(
          hostScriptPath: host.path,
          launcher: secondSiteEmpty,
        ).call(request),
        throwsA(_failure(PluginPackageFailure.preflightFailed)),
      );
      expect(secondSiteEmpty.sessions, hasLength(2));
      expect(secondSiteEmpty.specs.map((spec) => spec.site).toList(), [
        ModelPluginSite.qoder,
        ModelPluginSite.qoderCn,
      ]);
      for (final session in secondSiteEmpty.sessions) {
        expect(session.inputClosed, isTrue);
      }
    },
  );

  test('authorized first install verifies, preflights and activates', () async {
    final archiveDownloader = downloader();
    final preflight = _RecordingPreflight();
    final packages = manager(
      archiveDownloader: archiveDownloader,
      preflight: preflight,
    );

    final initial = await packages.status();
    expect(initial.current, isNull);
    expect(initial.previous, isNull);
    expect(initial.locked, isNull);
    expect(initial.latestApproved, '0.2.109');
    expect(initial.updateAvailable, isTrue);
    expect(await packages.verifiedCurrentDirectory(), isNull);

    await expectLater(
      packages.install('0.2.109'),
      throwsA(_failure(PluginPackageFailure.notAuthorized)),
    );
    await expectLater(
      packages.update(),
      throwsA(_failure(PluginPackageFailure.notAuthorized)),
    );
    await expectLater(
      packages.rollback(),
      throwsA(_failure(PluginPackageFailure.notAuthorized)),
    );
    await expectLater(
      packages.setLock('0.2.109'),
      throwsA(_failure(PluginPackageFailure.notAuthorized)),
    );
    expect(archiveDownloader.calls, 0);
    expect(preflight.calls, 0);
    await expectLater(
      packages.setLock('0.2.109', authorized: true),
      throwsA(_failure(PluginPackageFailure.locked)),
    );

    final installed = await packages.install('0.2.109', authorized: true);
    expect(installed.current, '0.2.109');
    expect(installed.previous, isNull);
    expect(installed.locked, isNull);
    expect(installed.latestApproved, '0.2.109');
    expect(installed.updateAvailable, isFalse);
    expect(installed.canRollback, isFalse);
    expect(archiveDownloader.calls, 1);
    expect(preflight.calls, 1);

    final request = preflight.requests.single;
    expect(request.version, '0.2.109');
    expect(request.packageName, pluginPackageName);
    expect(request.entry, pluginPackageEntry);
    expect(preflight.fileExistedAtCall.single, isTrue);
    expect(request.packageDirectory, contains('.tmp-'));
    expect(Directory(request.packageDirectory).existsSync(), isFalse);

    expect(env.installedVersions(), ['0.2.109']);
    expect(env.stagingEntries(), isEmpty);
    final verifiedDirectory = await packages.verifiedCurrentDirectory();
    expect(
      verifiedDirectory,
      p.join(root.path, 'model-plugins', 'packages', 'qoder', '0.2.109'),
    );
    final versionDir = Directory(verifiedDirectory!);
    expect(
      versionDir.listSync().map((e) => p.basename(e.path)).toSet(),
      pluginPackageFileNames.toSet(),
    );
    for (final entry in sample109.files.entries) {
      expect(
        File(p.join(versionDir.path, entry.key)).readAsBytesSync(),
        entry.value,
        reason: entry.key,
      );
    }

    final stateText = File(env.stateFile).readAsStringSync();
    expect(stateText, contains('"schema":1'));
    expect(stateText, isNot(contains('packages')));
    expect(stateText, isNot(contains(root.path)));

    final status = await packages.status();
    expect(status.current, '0.2.109');
    expect(status.previous, isNull);
    await expectLater(
      packages.rollback(authorized: true),
      throwsA(_failure(PluginPackageFailure.noPrevious)),
    );
  });

  test('upgrades, locks, rolls back and preserves old versions', () async {
    final archiveDownloader = downloader();
    final preflight = _RecordingPreflight();
    final packages = manager(
      archiveDownloader: archiveDownloader,
      preflight: preflight,
    );

    await packages.install('0.2.108', authorized: true);
    await expectLater(
      packages.setLock('0.2.109', authorized: true),
      throwsA(_failure(PluginPackageFailure.locked)),
    );
    expect((await packages.status()).locked, isNull);

    final lockedOld = await packages.setLock('0.2.108', authorized: true);
    expect(lockedOld.current, '0.2.108');
    expect(lockedOld.previous, isNull);
    expect(lockedOld.locked, '0.2.108');

    final lockedMatcher = _failure(PluginPackageFailure.locked)
        .having((error) => error.message, 'message', contains('Unlock'));
    final downloadsBefore = archiveDownloader.calls;
    final preflightBefore = preflight.calls;
    await expectLater(
      packages.update(authorized: true),
      throwsA(lockedMatcher),
    );
    await expectLater(
      packages.install('0.2.109', authorized: true),
      throwsA(lockedMatcher),
    );
    expect((await packages.status()).current, '0.2.108');
    expect((await packages.status()).locked, '0.2.108');
    expect(archiveDownloader.calls, downloadsBefore);
    expect(preflight.calls, preflightBefore);

    await packages.setLock(null, authorized: true);
    final updated = await packages.update(authorized: true);
    expect(updated.current, '0.2.109');
    expect(updated.previous, '0.2.108');
    expect(updated.locked, isNull);
    expect(archiveDownloader.versions, ['0.2.108', '0.2.109']);
    expect(archiveDownloader.calls, downloadsBefore + 1);

    final lockedLatest = await packages.setLock('0.2.109', authorized: true);
    expect(lockedLatest.current, '0.2.109');
    expect(lockedLatest.locked, '0.2.109');
    await expectLater(
      packages.rollback(authorized: true),
      throwsA(lockedMatcher),
    );
    await expectLater(
      packages.install('0.2.108', authorized: true),
      throwsA(lockedMatcher),
    );
    expect((await packages.status()).current, '0.2.109');
    expect((await packages.status()).locked, '0.2.109');
    expect(archiveDownloader.calls, downloadsBefore + 1);
    expect(preflight.calls, preflightBefore + 1);

    await packages.setLock(null, authorized: true);
    final rolledBack = await packages.rollback(authorized: true);
    expect(rolledBack.current, '0.2.108');
    expect(rolledBack.previous, '0.2.109');
    expect(rolledBack.locked, isNull);
    expect(preflight.calls, preflightBefore + 2);

    final updatedAgain = await packages.update(authorized: true);
    expect(updatedAgain.current, '0.2.109');
    expect(updatedAgain.previous, '0.2.108');
    expect(archiveDownloader.calls, downloadsBefore + 1);
    expect(preflight.calls, preflightBefore + 3);

    final rolledAgain = await packages.rollback(authorized: true);
    expect(rolledAgain.current, '0.2.108');
    expect(rolledAgain.previous, '0.2.109');
    expect(env.installedVersions(), ['0.2.108', '0.2.109']);
  });

  test('download and digest failures never activate the candidate', () async {
    await manager().install('0.2.108', authorized: true);

    final failingDownload = downloader()..error = StateError('download boom');
    final preflight = _RecordingPreflight();
    final failingManager = manager(
      archiveDownloader: failingDownload,
      preflight: preflight,
    );
    await expectLater(
      failingManager.install('0.2.109', authorized: true),
      throwsA(_failure(PluginPackageFailure.downloadFailed)),
    );
    var status = await failingManager.status();
    expect(status.current, '0.2.108');
    expect(status.previous, isNull);
    expect(preflight.calls, 0);
    expect(env.installedVersions(), ['0.2.108']);
    expect(env.stagingEntries(), isEmpty);

    final wrongArchiveCatalog = PluginPackageCatalog([
      sample108.release(),
      sample109.release(archiveSha512: '0' * 128),
    ]);
    final wrongArchiveManager = manager(
      packageCatalog: wrongArchiveCatalog,
      preflight: preflight,
    );
    await expectLater(
      wrongArchiveManager.install('0.2.109', authorized: true),
      throwsA(_failure(PluginPackageFailure.archiveDigestMismatch)),
    );
    expect(preflight.calls, 0);
    expect(env.installedVersions(), ['0.2.108']);
    expect(env.stagingEntries(), isEmpty);

    final wrongFileCatalog = PluginPackageCatalog([
      sample108.release(),
      sample109.release(licenseSha256: '0' * 64),
    ]);
    final wrongFileManager = manager(
      packageCatalog: wrongFileCatalog,
      preflight: preflight,
    );
    await expectLater(
      wrongFileManager.install('0.2.109', authorized: true),
      throwsA(_failure(PluginPackageFailure.invalidPackage)),
    );
    expect(preflight.calls, 0);
    expect(env.installedVersions(), ['0.2.108']);
    expect(env.stagingEntries(), isEmpty);

    final garbage = utf8.encode('this is not a tar archive');
    final garbageCatalog = PluginPackageCatalog([
      sample108.release(),
      PluginPackageRelease(
        version: '0.2.109',
        archiveSha512: _sha512Hex(garbage),
        packageJsonSha256: sample109.release().packageJsonSha256,
        indexMjsSha256: sample109.release().indexMjsSha256,
        opencodeMjsSha256: sample109.release().opencodeMjsSha256,
        licenseSha256: sample109.release().licenseSha256,
      ),
    ]);
    final garbageManager = manager(
      packageCatalog: garbageCatalog,
      archiveDownloader: _ArchiveDownloader({
        '0.2.108': sample108.archive,
        '0.2.109': garbage,
      }),
      preflight: preflight,
    );
    await expectLater(
      garbageManager.install('0.2.109', authorized: true),
      throwsA(_failure(PluginPackageFailure.extractionFailed)),
    );
    expect(preflight.calls, 0);
    status = await garbageManager.status();
    expect(status.current, '0.2.108');
    expect(env.installedVersions(), ['0.2.108']);
    expect(env.stagingEntries(), isEmpty);
  });

  test('manifest name, version and main are checked after extraction', () async {
    await manager().install('0.2.108', authorized: true);
    final cases = [
      (name: 'evil-package', version: '0.2.109', main: './opencode.mjs'),
      (name: pluginPackageName, version: '0.2.108', main: './opencode.mjs'),
      (name: pluginPackageName, version: '0.2.109', main: './index.mjs'),
      (name: pluginPackageName, version: '0.2.109', main: 'opencode.mjs'),
    ];
    for (final values in cases) {
      final files = _validFiles('0.2.109')
        ..['package.json'] = utf8.encode(
          '${jsonEncode({'name': values.name, 'version': values.version, 'main': values.main, 'type': 'module'})}\n',
        );
      final badSample = _Sample('0.2.109', files: files);
      final badCatalog = PluginPackageCatalog([
        sample108.release(),
        badSample.release(),
      ]);
      final preflight = _RecordingPreflight();
      final badManager = manager(
        packageCatalog: badCatalog,
        archiveDownloader: _ArchiveDownloader({
          '0.2.108': sample108.archive,
          '0.2.109': badSample.archive,
        }),
        preflight: preflight,
      );
      await expectLater(
        badManager.install('0.2.109', authorized: true),
        throwsA(_failure(PluginPackageFailure.invalidPackage)),
        reason: '$values',
      );
      expect(preflight.calls, 0, reason: '$values');
      final status = await badManager.status();
      expect(status.current, '0.2.108', reason: '$values');
      expect(env.installedVersions(), ['0.2.108'], reason: '$values');
      expect(env.stagingEntries(), isEmpty, reason: '$values');
    }
  });

  test(
    'preflight failure keeps the current version and removes staging',
    () async {
      await manager().install('0.2.108', authorized: true);
      final preflight = _RecordingPreflight()..error = StateError('no sandbox');
      final packages = manager(preflight: preflight);
      await expectLater(
        packages.install('0.2.109', authorized: true),
        throwsA(_failure(PluginPackageFailure.preflightFailed)),
      );
      expect(preflight.calls, 1);
      expect(preflight.fileExistedAtCall.single, isTrue);
      expect(preflight.requests.single.packageDirectory, contains('.tmp-'));
      final status = await packages.status();
      expect(status.current, '0.2.108');
      expect(status.previous, isNull);
      expect(env.installedVersions(), ['0.2.108']);
      expect(env.stagingEntries(), isEmpty);
    },
  );

  test('failed rollback preflight keeps the current version', () async {
    final preflight = _RecordingPreflight();
    final packages = manager(preflight: preflight);
    await packages.install('0.2.108', authorized: true);
    await packages.update(authorized: true);
    preflight.error = StateError('preflight failure');
    await expectLater(
      packages.rollback(authorized: true),
      throwsA(_failure(PluginPackageFailure.preflightFailed)),
    );
    var status = await packages.status();
    expect(status.current, '0.2.109');
    expect(status.previous, '0.2.108');
    preflight.error = null;
    final rolled = await packages.rollback(authorized: true);
    expect(rolled.current, '0.2.108');
    expect(rolled.previous, '0.2.109');
  });

  test('re-verification rejects tampered current and previous files', () async {
    final packages = manager();
    await packages.install('0.2.108', authorized: true);
    await packages.update(authorized: true);

    File(p.join(env.versionDir('0.2.109'), 'opencode.mjs'))
        .writeAsStringSync('tampered');
    var status = await packages.status();
    expect(status.current, isNull);
    expect(status.previous, '0.2.108');
    expect(await packages.verifiedCurrentDirectory(), isNull);
    await expectLater(
      packages.update(authorized: true),
      throwsA(_failure(PluginPackageFailure.invalidPackage)),
    );
    status = await packages.status();
    expect(status.current, isNull);
    expect(status.previous, '0.2.108');
    final recovered = await packages.rollback(authorized: true);
    expect(recovered.current, '0.2.108');
    expect(recovered.previous, isNull);
    expect(
      await packages.verifiedCurrentDirectory(),
      p.join(env.packagesDir, '0.2.108'),
    );

    final packages2root = await Directory.systemTemp.createTemp(
      'baocode-plugin-packages-tamper-',
    );
    addTearDown(() async {
      try {
        await packages2root.delete(recursive: true);
      } on FileSystemException {
        // Best effort cleanup.
      }
    });
    final env2 = _Env(packages2root);
    final packages2 = PluginPackageManager(
      root: packages2root.path,
      catalog: catalog,
      downloader: downloader().call,
      preflight: _RecordingPreflight().call,
    );
    await packages2.install('0.2.108', authorized: true);
    await packages2.update(authorized: true);
    File(p.join(env2.versionDir('0.2.108'), 'index.mjs'))
        .writeAsStringSync('tampered');
    status = await packages2.status();
    expect(status.current, '0.2.109');
    expect(status.previous, isNull);
    await expectLater(
      packages2.rollback(authorized: true),
      throwsA(_failure(PluginPackageFailure.invalidPackage)),
    );
    status = await packages2.status();
    expect(status.current, '0.2.109');
    expect(status.previous, isNull);
  });

  test(
    'rejects symbolic links in files, version directories and state',
    () async {
      final packages = manager();
      await packages.install('0.2.109', authorized: true);
      final index = File(p.join(env.versionDir('0.2.109'), 'index.mjs'));
      final decoy = File(p.join(root.path, 'decoy-index.mjs'))
        ..writeAsBytesSync(sample109.files['index.mjs']!);
      index.deleteSync();
      Link(index.path).createSync(decoy.path);
      var status = await packages.status();
      expect(status.current, isNull);
      expect(await packages.verifiedCurrentDirectory(), isNull);
      await expectLater(
        packages.install('0.2.109', authorized: true),
        throwsA(
          _failure(PluginPackageFailure.invalidPackage).having(
            (error) => error.message,
            'message',
            contains('symbolic link'),
          ),
        ),
      );
      expect((await packages.status()).current, isNull);
      expect(await packages.verifiedCurrentDirectory(), isNull);

      final secondRoot = await Directory.systemTemp.createTemp(
        'baocode-plugin-packages-links-',
      );
      addTearDown(() async {
        try {
          await secondRoot.delete(recursive: true);
        } on FileSystemException {
          // Best effort cleanup.
        }
      });
      final env2 = _Env(secondRoot);
      final packages2 = PluginPackageManager(
        root: secondRoot.path,
        catalog: catalog,
        downloader: downloader().call,
        preflight: _RecordingPreflight().call,
      );
      await packages2.install('0.2.108', authorized: true);
      final outside = Directory(p.join(secondRoot.path, 'outside-109'))
        ..createSync();
      for (final entry in sample109.files.entries) {
        File(p.join(outside.path, entry.key)).writeAsBytesSync(entry.value);
      }
      Directory(env2.versionDir('0.2.109')).parent.createSync(recursive: true);
      Link(env2.versionDir('0.2.109')).createSync(outside.path);
      status = await packages2.status();
      expect(status.current, '0.2.108');
      await expectLater(
        packages2.install('0.2.109', authorized: true),
        throwsA(_failure(PluginPackageFailure.unsafePath)),
      );
      status = await packages2.status();
      expect(status.current, '0.2.108');
      expect(status.previous, isNull);

      final decoyState = File(p.join(secondRoot.path, 'decoy-state.json'))
        ..writeAsStringSync(
          '{"schema":1,"current":"0.2.108","previous":"0.2.109","locked":"0.2.108"}\n',
        );
      File(env2.stateFile).deleteSync();
      Link(env2.stateFile).createSync(decoyState.path);
      status = await packages2.status();
      expect(status.current, isNull);
      expect(status.previous, isNull);
      expect(status.locked, isNull);
      await expectLater(
        packages2.install('0.2.109', authorized: true),
        throwsA(_failure(PluginPackageFailure.unsafePath)),
      );
      expect(File(env2.stateFile).readAsStringSync(), contains('0.2.108'));
    },
    skip: Platform.isWindows
        ? 'Symbolic link creation needs privileges.'
        : false,
  );

  test(
    'state writes ignore pre-existing predictable symlinks and clean up',
    () async {
      final packages = manager();
      await packages.install('0.2.108', authorized: true);
      final stateDir = Directory(env.stateFile).parent;
      final decoy = File(p.join(root.path, 'decoy-state.json'))
        ..writeAsStringSync('sentinel\n');
      final links = <Link>[];
      for (var i = 0; i < 4; i++) {
        final link = Link(
          p.join(stateDir.path, '.plugin-packages.$pid.$i.tmp'),
        );
        link.createSync(decoy.path);
        links.add(link);
      }

      final locked = await packages.setLock('0.2.108', authorized: true);
      expect(locked.current, '0.2.108');
      expect(locked.locked, '0.2.108');
      expect(decoy.readAsStringSync(), 'sentinel\n');
      for (final link in links) {
        expect(
          FileSystemEntity.typeSync(link.path, followLinks: false),
          FileSystemEntityType.link,
        );
      }
      expect(
        File(env.stateFile).readAsStringSync(),
        contains('"locked":"0.2.108"'),
      );
      expect(
        stateDir.listSync(followLinks: false).whereType<Directory>().toList(),
        isEmpty,
      );

      await packages.setLock(null, authorized: true);
      expect(decoy.readAsStringSync(), 'sentinel\n');
      expect((await packages.status()).locked, isNull);
      expect(
        stateDir.listSync(followLinks: false).whereType<Directory>().toList(),
        isEmpty,
      );
    },
    skip: Platform.isWindows
        ? 'Symbolic link creation needs privileges.'
        : false,
  );

  test('state files cannot name arbitrary versions or paths', () async {
    final packages = manager();
    await packages.install('0.2.109', authorized: true);
    expect(
      await packages.verifiedCurrentDirectory(),
      p.join(env.packagesDir, '0.2.109'),
    );
    final raw = File(env.stateFile).readAsStringSync();
    final evil = jsonEncode({
      'schema': 1,
      'current': '../../etc/passwd',
      'previous': '/tmp/other',
      'locked': '9.9.9',
    });
    await env.writeRawState(evil);
    var status = await packages.status();
    expect(status.current, isNull);
    expect(status.previous, isNull);
    expect(status.locked, isNull);
    expect(status.latestApproved, '0.2.109');
    expect(await packages.verifiedCurrentDirectory(), isNull);
    for (final action in <Future<Object?> Function()>[
      () => packages.install('0.2.109', authorized: true),
      () => packages.update(authorized: true),
      () => packages.rollback(authorized: true),
      () => packages.setLock(null, authorized: true),
    ]) {
      await expectLater(
        action(),
        throwsA(_failure(PluginPackageFailure.invalidState)),
      );
    }
    expect(File(env.stateFile).readAsStringSync(), evil);

    await env.writeRawState(
      '{"schema":1,"current":"0.2.109","previous":null,"locked":"0.2.108"}\n',
    );
    status = await packages.status();
    expect(status.current, '0.2.109');
    expect(status.locked, isNull);

    await env.writeRawState('not json');
    expect((await packages.status()).current, isNull);
    await expectLater(
      packages.update(authorized: true),
      throwsA(_failure(PluginPackageFailure.invalidState)),
    );

    await env.writeRawState(raw);
    expect((await packages.status()).current, '0.2.109');
    expect(
      await packages.verifiedCurrentDirectory(),
      p.join(env.packagesDir, '0.2.109'),
    );
  });

  test('rejects dangerous or unapproved versions before any work', () async {
    final archiveDownloader = downloader();
    final preflight = _RecordingPreflight();
    final packages = manager(
      archiveDownloader: archiveDownloader,
      preflight: preflight,
    );
    for (final version in [
      '',
      'latest',
      '0.2.110',
      'v0.2.109',
      '0.2.109\n',
      ' 0.2.109',
      '../0.2.109',
      '0.2.109/../../x',
      r'..\0.2.109',
      '0.2.109-rc.1',
      '01.2.109',
      '1.2',
    ]) {
      await expectLater(
        packages.install(version, authorized: true),
        throwsA(_failure(PluginPackageFailure.invalidVersion)),
        reason: version,
      );
      await expectLater(
        packages.setLock(version, authorized: true),
        throwsA(_failure(PluginPackageFailure.invalidVersion)),
        reason: version,
      );
    }
    expect(archiveDownloader.calls, 0);
    expect(preflight.calls, 0);
    expect(await packages.verifiedCurrentDirectory(), isNull);
    expect(env.installedVersions(), isEmpty);
    expect(env.stagingEntries(), isEmpty);
    expect(Directory(env.packagesDir).existsSync(), isFalse);
    expect(File(env.stateFile).existsSync(), isFalse);
  });

  test('concurrent installs share one download and one activation', () async {
    final archiveDownloader = downloader();
    final gate = Completer<void>();
    archiveDownloader.gate = gate;
    archiveDownloader.started = Completer<void>();
    final preflightOne = _RecordingPreflight();
    final preflightTwo = _RecordingPreflight();
    final first = PluginPackageManager(
      root: root.path,
      catalog: catalog,
      downloader: archiveDownloader.call,
      preflight: preflightOne.call,
    );
    final second = PluginPackageManager(
      root: root.path,
      catalog: catalog,
      downloader: archiveDownloader.call,
      preflight: preflightTwo.call,
    );
    final installing = first.install('0.2.109', authorized: true);
    await archiveDownloader.started!.future;
    final waiting = second.install('0.2.109', authorized: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    gate.complete();
    final results = await Future.wait([installing, waiting]);
    expect(results[0].current, '0.2.109');
    expect(results[1].current, '0.2.109');
    expect(archiveDownloader.calls, 1);
    expect(preflightOne.calls + preflightTwo.calls, 1);
    expect(env.installedVersions(), ['0.2.109']);
    expect(env.stagingEntries(), isEmpty);
    expect((await first.status()).current, '0.2.109');
  });

  test(
    'cancellation before and during an install leaves current intact',
    () async {
      final packages = manager();
      await packages.install('0.2.108', authorized: true);
      final stateBefore = File(env.stateFile).readAsStringSync();

      final preCancelled = Completer<void>()..complete();
      final unusedDownloader = downloader();
      final preflight = _RecordingPreflight();
      final preCancelledManager = manager(
        archiveDownloader: unusedDownloader,
        preflight: preflight,
      );
      await expectLater(
        preCancelledManager.install(
          '0.2.109',
          authorized: true,
          cancel: preCancelled.future,
        ),
        throwsA(_failure(PluginPackageFailure.cancelled)),
      );
      expect(unusedDownloader.calls, 0);
      expect(preflight.calls, 0);
      expect(env.installedVersions(), ['0.2.108']);
      expect(env.stagingEntries(), isEmpty);

      final started = Completer<void>();
      final cancelDownload = Completer<void>();
      Future<void> hangingDownloader(
        PluginPackageRelease release,
        File destination, {
        void Function(int received, int total)? onProgress,
        Future<void>? cancel,
      }) async {
        started.complete();
        await cancel;
        throw StateError('stopped');
      }

      final downloadManager = manager(
        downloaderOverride: hangingDownloader,
        preflight: preflight,
      );
      final downloadFuture = downloadManager.install(
        '0.2.109',
        authorized: true,
        cancel: cancelDownload.future,
      );
      await started.future;
      cancelDownload.complete();
      await expectLater(
        downloadFuture,
        throwsA(_failure(PluginPackageFailure.cancelled)),
      );
      expect(preflight.calls, 0);
      var status = await downloadManager.status();
      expect(status.current, '0.2.108');
      expect(env.installedVersions(), ['0.2.108']);
      expect(env.stagingEntries(), isEmpty);
      expect(File(env.stateFile).readAsStringSync(), stateBefore);

      final preflightGate = Completer<void>();
      final cancellingPreflight = _RecordingPreflight()..gate = preflightGate;
      final cancelPreflight = Completer<void>();
      final preflightManager = manager(preflight: cancellingPreflight);
      final preflightFuture = preflightManager.install(
        '0.2.109',
        authorized: true,
        cancel: cancelPreflight.future,
      );
      await _waitUntil(() => cancellingPreflight.requests.isNotEmpty);
      expect(
        cancellingPreflight.requests.single.packageDirectory,
        contains('.tmp-'),
      );
      cancelPreflight.complete();
      preflightGate.complete();
      await expectLater(
        preflightFuture,
        throwsA(_failure(PluginPackageFailure.cancelled)),
      );
      status = await preflightManager.status();
      expect(status.current, '0.2.108');
      expect(env.installedVersions(), ['0.2.108']);
      expect(env.stagingEntries(), isEmpty);
      expect(File(env.stateFile).readAsStringSync(), stateBefore);

      final readyManager = manager(preflight: _RecordingPreflight());
      await readyManager.update(authorized: true);
      await readyManager.rollback(authorized: true);
      final stateBeforeExisting = File(env.stateFile).readAsStringSync();
      final existingGate = Completer<void>();
      final existingPreflight = _RecordingPreflight()..gate = existingGate;
      final existingCancel = Completer<void>();
      final existingManager = manager(preflight: existingPreflight);
      final existingFuture = existingManager.update(
        authorized: true,
        cancel: existingCancel.future,
      );
      await _waitUntil(() => existingPreflight.requests.isNotEmpty);
      existingCancel.complete();
      existingGate.complete();
      await expectLater(
        existingFuture,
        throwsA(_failure(PluginPackageFailure.cancelled)),
      );
      expect(File(env.stateFile).readAsStringSync(), stateBeforeExisting);
      expect((await existingManager.status()).current, '0.2.108');
      expect(
        await existingManager.verifiedCurrentDirectory(),
        p.join(env.packagesDir, '0.2.108'),
      );
      expect(env.installedVersions(), ['0.2.108', '0.2.109']);
      expect(env.stagingEntries(), isEmpty);
    },
  );

  test(
    'Linux preflight adapter fails closed without a usable sandbox',
    () async {
      final fixture = await Directory.systemTemp.createTemp(
        'baocode-linux-preflight-test-',
      );
      addTearDown(() async {
        try {
          await fixture.delete(recursive: true);
        } on FileSystemException {
          // Best effort cleanup.
        }
      });
      final host = File(p.join(fixture.path, 'host.mjs'))
        ..writeAsStringSync('// trusted host fixture\n');
      final packageDir = Directory(p.join(fixture.path, 'package'))
        ..createSync();
      final files = _validFiles('0.2.109');
      for (final entry in files.entries) {
        File(p.join(packageDir.path, entry.key)).writeAsBytesSync(entry.value);
      }
      final runtimeFile = File(p.join(fixture.path, 'node'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final runtime = NodeRuntimeFound(
        source: NodeRuntimeSource.managed,
        executable: runtimeFile.path,
        version: '24.24.0',
      );
      final falsePath = ['/bin/false', '/usr/bin/false'].firstWhere(
        (path) => FileSystemEntity.isFileSync(path),
        orElse: () => '/bin/false',
      );
      final adapter = LinuxPluginPackagePreflight(
        runtime: runtime,
        hostScriptPath: host.path,
        sandbox: LinuxPluginSandbox.forTesting(falsePath),
        handshakeTimeout: const Duration(seconds: 2),
        requestTimeout: const Duration(seconds: 2),
      );
      final PluginPackagePreflight preflight = adapter.call;
      await expectLater(
        preflight(
          PluginPreflightRequest(
            version: '0.2.109',
            packageDirectory: packageDir.path,
            packageName: pluginPackageName,
            entry: pluginPackageEntry,
          ),
        ),
        throwsA(_failure(PluginPackageFailure.preflightFailed)),
      );
    },
    skip: Platform.isLinux ? false : 'Linux-only preflight adapter',
  );
}
