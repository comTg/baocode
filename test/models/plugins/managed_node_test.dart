import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/models/plugins/managed_node.dart';
import 'package:baocode/models/plugins/node_release.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

String _sha256(List<int> bytes) => '${crypto.sha256.convert(bytes)}';

const _licenseBytes = [76, 73, 67, 69, 78, 83, 69];

NodeRelease _makeRelease({
  required List<int> archive,
  required List<int> executable,
  String os = 'linux',
  String arch = 'x64',
  String? archiveName,
  String? archiveSha256,
  String? executableSha256,
  int? licenseSize,
}) => NodeRelease(
  os: os,
  arch: arch,
  archiveName: archiveName ?? 'node-v$nodeVersion-linux-$arch.tar.gz',
  archiveSha256: archiveSha256 ?? _sha256(archive),
  executableSha256: executableSha256 ?? _sha256(executable),
  licenseSize: licenseSize,
);

class _Harness {
  _Harness({
    required this.root,
    required this.release,
    required this.archive,
    required this.executable,
    this.license = _licenseBytes,
    this.useRealExtractor = false,
  });

  final String root;
  final NodeRelease release;
  final List<int> archive;
  final List<int> executable;
  final List<int> license;
  final bool useRealExtractor;

  int downloads = 0;
  int extractions = 0;
  Completer<void>? downloadGate;
  Completer<void>? extractGate;
  bool failDownload = false;
  bool failExtract = false;

  NodeDownloader get downloader =>
      (release, destination, {onProgress, cancel}) async {
        downloads++;
        if (downloadGate case final gate?) await gate.future;
        await destination.parent.create(recursive: true);
        final sink = destination.openWrite();
        var sent = 0;
        try {
          while (sent < archive.length) {
            final end = sent + 4 > archive.length ? archive.length : sent + 4;
            sink.add(archive.sublist(sent, end));
            sent = end;
            onProgress?.call(sent, archive.length);
          }
        } finally {
          await sink.close();
        }
        if (failDownload) {
          throw const NodeInstallException('download failed');
        }
      };

  NodeExtractor get extractor =>
      (release, archiveFile, executableFile, licenseFile, {cancel}) async {
        extractions++;
        if (extractGate case final gate?) await gate.future;
        if (failExtract) {
          await executableFile.writeAsBytes(const [1, 2, 3]);
          throw const NodeInstallException('extraction failed');
        }
        await executableFile.writeAsBytes(executable, flush: true);
        await licenseFile.writeAsBytes(license, flush: true);
      };

  ManagedNode node() => ManagedNode(
    root: root,
    downloader: downloader,
    extractor: useRealExtractor ? null : extractor,
    release: release,
  );
}

NodeExtractor _writeExtractor(List<int> executable, List<int> license) =>
    (release, archiveFile, executableFile, licenseFile, {cancel}) async {
      await executableFile.writeAsBytes(executable, flush: true);
      await licenseFile.writeAsBytes(license, flush: true);
    };

Uint8List _tarGz(Map<String, List<int>> files) {
  final out = BytesBuilder(copy: false);
  for (final entry in files.entries) {
    final content = entry.value;
    final header = Uint8List(512);
    void putString(int offset, int length, String value) {
      final bytes = ascii.encode(value);
      final count = bytes.length < length ? bytes.length : length;
      header.setRange(offset, offset + count, bytes);
    }

    putString(0, 100, entry.key);
    putString(100, 8, '0000755\x00');
    putString(108, 8, '0000000\x00');
    putString(116, 8, '0000000\x00');
    putString(
      124,
      12,
      '${content.length.toRadixString(8).padLeft(11, '0')}\x00',
    );
    putString(136, 12, '00000000000\x00');
    for (var i = 148; i < 156; i++) {
      header[i] = 0x20;
    }
    header[156] = 0x30;
    putString(257, 6, 'ustar\x00');
    putString(263, 2, '00');
    var checksum = 0;
    for (final byte in header) {
      checksum += byte;
    }
    putString(148, 8, '${checksum.toRadixString(8).padLeft(6, '0')}\x00 ');
    out.add(header);
    out.add(content);
    final padding = (512 - content.length % 512) % 512;
    if (padding > 0) out.add(Uint8List(padding));
  }
  out.add(Uint8List(1024));
  return Uint8List.fromList(gzip.encode(out.takeBytes()));
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('baocode-managed-node-test');
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  String expectedExecutable(NodeRelease release) => p.join(
    root.path,
    'model-plugins',
    'node',
    release.platformKey,
    release.version,
    release.executableName,
  );

  Directory versionDir(NodeRelease release) => Directory(
    p.join(
      root.path,
      'model-plugins',
      'node',
      release.platformKey,
      release.version,
    ),
  );

  List<String> stagingEntries(NodeRelease release) {
    final dir = Directory(
      p.join(root.path, 'model-plugins', 'node', release.platformKey),
    );
    if (!dir.existsSync()) return const [];
    return [
      for (final entity in dir.listSync())
        if (p.basename(entity.path).startsWith('.tmp-')) entity.path,
    ];
  }

  group('built-in Node manifest', () {
    test('maps the six desktop targets to the official 24.24.0 archives', () {
      const expected = <Abi, (String, String, String, String)>{
        Abi.windowsX64: (
          'windows-x64',
          'node-v24.24.0-win-x64.zip',
          '97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc',
          '48d1892809ac34d21aed7b21b3fbf6d6a4273b34a6637215e02f2d8fcefcb38e',
        ),
        Abi.windowsArm64: (
          'windows-arm64',
          'node-v24.24.0-win-arm64.zip',
          'e182bd1026a6811c5ef22d8380dcc0bbb78006f752ee911f830f9b418e0da22f',
          'd195496fd982b3eb399836039a4e94a110c887aa500d33ac3e4c0a4f347de096',
        ),
        Abi.macosX64: (
          'macos-x64',
          'node-v24.24.0-darwin-x64.tar.gz',
          '584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272',
          '2e7ddcf69ddc3c213d7bf1e9d01cfa979e8b2d55473968f74c3f2f8d7de987b1',
        ),
        Abi.macosArm64: (
          'macos-arm64',
          'node-v24.24.0-darwin-arm64.tar.gz',
          'a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14',
          '83f766c7d54f39f0f8f99bf6ae4364c1db505399c2fb270155d3d975d2789c37',
        ),
        Abi.linuxX64: (
          'linux-x64',
          'node-v24.24.0-linux-x64.tar.gz',
          'dde10a3a9dc4b3a942ecd0aef322dd9ed3ad869eebe7988cfba8101efd6ea937',
          '33a44002e9325102d5c6b62ded489d780fa5de598991538bc3c83187718ce48f',
        ),
        Abi.linuxArm64: (
          'linux-arm64',
          'node-v24.24.0-linux-arm64.tar.gz',
          'b6f6681e3560e4d61ffbcd6686e25640624276f4b6b28015647bbeee0fb9a5a8',
          'b8f5804352b9aa4f85b08680b5f0f9d98b3fa1f8962ba6666b81bc9d4e1bc04d',
        ),
      };
      expect(
        NodeRelease.all.keys.toSet(),
        expected.values.map((entry) => entry.$1).toSet(),
      );
      for (final entry in expected.entries) {
        final release = NodeRelease.forAbi(entry.key);
        expect(release, isNotNull, reason: '${entry.key}');
        final (key, archive, archiveSha256, executableSha256) = entry.value;
        expect(release!.platformKey, key);
        expect(release.archiveName, archive);
        expect(release.archiveSha256, archiveSha256);
        expect(
          release.url.toString(),
          'https://nodejs.org/dist/v24.24.0/$archive',
        );
        expect(release.version, '24.24.0');
        expect(
          release.executableName,
          key.startsWith('windows-') ? 'node.exe' : 'node',
        );
        expect(release.executableSha256, executableSha256);
        expect(NodeRelease.executableSha256For(entry.key), executableSha256);
        expect(
          release.licenseSize,
          key.startsWith('windows-') ? 160555 : 157609,
        );
      }
      expect(NodeRelease.executableSha256For(Abi.androidArm64), isNull);
      expect(NodeRelease.forAbi(Abi.androidArm64), isNull);
    });
  });

  group('ManagedNode', () {
    test('installs the pinned release and reuses the verified cache', () async {
      final archive = utf8.encode('fake archive bytes');
      final executable = utf8.encode('fake node binary');
      final release = _makeRelease(archive: archive, executable: executable);
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
      );
      final node = harness.node();
      expect(await node.installed(), isNull);
      final progress = <double>[];
      final path = await node.install(onProgress: progress.add);
      expect(path, expectedExecutable(release));
      expect(await File(path).readAsBytes(), executable);
      expect(
        await File(p.join(p.dirname(path), 'LICENSE')).readAsString(),
        'LICENSE',
      );
      expect(progress, isNotEmpty);
      expect(progress.last, 1.0);
      expect(progress.every((value) => value >= 0 && value <= 1), isTrue);
      expect(harness.downloads, 1);
      expect(harness.extractions, 1);
      expect(
        versionDir(release).listSync().map((e) => p.basename(e.path)).toSet(),
        {release.executableName, 'LICENSE'},
      );
      if (!Platform.isWindows) {
        expect(FileStat.statSync(path).mode & 0x1FF, 0x1ED);
      }
      expect(await node.installed(), path);

      final againHarness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
      );
      expect(await againHarness.node().install(), path);
      expect(againHarness.downloads, 0);
      expect(againHarness.extractions, 0);
    });

    test('throttles progress to integer percentages for many chunks', () async {
      final archive = utf8.encode('archive');
      final executable = utf8.encode('node');
      final release = _makeRelease(archive: archive, executable: executable);
      final progress = <double>[];
      final node = ManagedNode(
        root: root.path,
        release: release,
        extractor: _writeExtractor(executable, _licenseBytes),
        downloader: (release, destination, {onProgress, cancel}) async {
          await destination.parent.create(recursive: true);
          await destination.writeAsBytes(archive, flush: true);
          const total = 20000;
          for (var received = 1; received < total; received++) {
            onProgress?.call(received, total);
            if (received == total ~/ 2) {
              onProgress?.call(received ~/ 2, total);
            }
          }
        },
      );
      await node.install(onProgress: progress.add);
      expect(progress.length, lessThanOrEqualTo(101));
      expect(progress.first, 0.0);
      expect(progress.last, 1.0);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThan(progress[i - 1]));
      }
      for (final value in progress) {
        final percent = value * 100;
        expect((percent - percent.round()).abs(), lessThan(1e-9));
      }
    });

    test('does not fabricate progress when total is unknown', () async {
      final archive = utf8.encode('archive');
      final executable = utf8.encode('node');
      final release = _makeRelease(archive: archive, executable: executable);
      final progress = <double>[];
      final node = ManagedNode(
        root: root.path,
        release: release,
        extractor: _writeExtractor(executable, _licenseBytes),
        downloader: (release, destination, {onProgress, cancel}) async {
          await destination.parent.create(recursive: true);
          await destination.writeAsBytes(archive, flush: true);
          onProgress?.call(100, -1);
          onProgress?.call(200, 0);
        },
      );
      await node.install(onProgress: progress.add);
      expect(progress, isEmpty);
    });

    test('refuses a wrong archive digest without extracting it', () async {
      final archive = utf8.encode('not the pinned archive');
      final executable = utf8.encode('fake node');
      final release = _makeRelease(
        archive: archive,
        executable: executable,
        archiveSha256: '0' * 64,
      );
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
      );
      await expectLater(
        harness.node().install(),
        throwsA(
          isA<NodeInstallException>().having(
            (error) => error.message,
            'message',
            contains('SHA-256'),
          ),
        ),
      );
      expect(harness.downloads, 1);
      expect(harness.extractions, 0);
      expect(await harness.node().installed(), isNull);
      expect(versionDir(release).existsSync(), isFalse);
      expect(stagingEntries(release), isEmpty);
    });

    test(
      'rejects a tampered cached executable and leaves it in place',
      () async {
        final archive = utf8.encode('archive');
        final executable = utf8.encode('real node');
        final release = _makeRelease(archive: archive, executable: executable);
        final harness = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        );
        final node = harness.node();
        final path = await node.install();
        await File(path).writeAsString('tampered', flush: true);
        expect(await node.installed(), isNull);
        final downloads = harness.downloads;
        await expectLater(
          node.install(),
          throwsA(
            isA<NodeInstallException>().having(
              (error) => error.message,
              'message',
              contains('left in place'),
            ),
          ),
        );
        expect(harness.downloads, downloads);
        expect(await File(path).readAsString(), 'tampered');
        expect(await node.installed(), isNull);
        expect(stagingEntries(release), isEmpty);
      },
    );

    test('rejects a symlinked executable with matching content', () async {
      final archive = utf8.encode('archive');
      final executable = utf8.encode('real node');
      final release = _makeRelease(archive: archive, executable: executable);
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
      );
      final node = harness.node();
      final path = await node.install();
      final moved = File(p.join(root.path, 'moved-node'));
      await File(path).rename(moved.path);
      Link(path).createSync(moved.path);
      expect(await node.installed(), isNull);
    }, skip: Platform.isWindows);

    test('rejects a symlinked managed parent for cache and install', () async {
      final archive = utf8.encode('archive');
      final executable = utf8.encode('real node');
      final release = _makeRelease(archive: archive, executable: executable);
      final outside = await Directory.systemTemp.createTemp(
        'baocode-managed-node-outside',
      );
      addTearDown(() async {
        if (outside.existsSync()) await outside.delete(recursive: true);
      });
      Link(p.join(root.path, 'model-plugins')).createSync(outside.path);
      final cachedVersion = Directory(
        p.join(outside.path, 'node', release.platformKey, release.version),
      )..createSync(recursive: true);
      File(p.join(cachedVersion.path, release.executableName))
          .writeAsBytesSync(executable);
      File(p.join(cachedVersion.path, 'LICENSE'))
          .writeAsBytesSync(_licenseBytes);

      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
      );
      final node = harness.node();
      expect(await node.installed(), isNull);
      await expectLater(node.install(), throwsA(isA<NodeInstallException>()));
      expect(harness.downloads, 0);
      expect(outside.listSync().map((e) => p.basename(e.path)).toSet(), {
        'node',
      });
      expect(stagingEntries(release), isEmpty);
    }, skip: Platform.isWindows);

    test(
      'rejects a symlinked platform directory for cache and install',
      () async {
        final archive = utf8.encode('archive');
        final executable = utf8.encode('real node');
        final release = _makeRelease(archive: archive, executable: executable);
        final outside = await Directory.systemTemp.createTemp(
          'baocode-managed-node-outside',
        );
        addTearDown(() async {
          if (outside.existsSync()) await outside.delete(recursive: true);
        });
        final nodeRoot = Directory(p.join(root.path, 'model-plugins', 'node'))
          ..createSync(recursive: true);
        Link(p.join(nodeRoot.path, release.platformKey))
            .createSync(outside.path);
        final cachedVersion = Directory(p.join(outside.path, release.version))
          ..createSync(recursive: true);
        File(p.join(cachedVersion.path, release.executableName))
            .writeAsBytesSync(executable);
        File(p.join(cachedVersion.path, 'LICENSE'))
            .writeAsBytesSync(_licenseBytes);

        final harness = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        );
        final node = harness.node();
        expect(await node.installed(), isNull);
        await expectLater(node.install(), throwsA(isA<NodeInstallException>()));
        expect(harness.downloads, 0);
        expect(outside.listSync().map((e) => p.basename(e.path)).toSet(), {
          release.version,
        });
        expect(stagingEntries(release), isEmpty);
      },
      skip: Platform.isWindows,
    );

    test(
      'rejects a symlinked state directory before creating the lock',
      () async {
        final archive = utf8.encode('archive');
        final executable = utf8.encode('real node');
        final release = _makeRelease(archive: archive, executable: executable);
        final outside = await Directory.systemTemp.createTemp(
          'baocode-managed-node-outside',
        );
        addTearDown(() async {
          if (outside.existsSync()) await outside.delete(recursive: true);
        });
        final managed = Directory(p.join(root.path, 'model-plugins'))
          ..createSync(recursive: true);
        Link(p.join(managed.path, 'state')).createSync(outside.path);
        final harness = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        );
        final node = harness.node();
        await expectLater(node.install(), throwsA(isA<NodeInstallException>()));
        expect(harness.downloads, 0);
        expect(outside.listSync(), isEmpty);
        expect(await node.installed(), isNull);
      },
      skip: Platform.isWindows,
    );

    test('cleans up after a late cancellation during extraction without publishing', () async {
      final archive = utf8.encode('archive');
      final executable = utf8.encode('node');
      final release = _makeRelease(archive: archive, executable: executable);
      final extracting = Completer<void>();
      final cancel = Completer<void>();
      final node = ManagedNode(
        root: root.path,
        release: release,
        downloader: (release, destination, {onProgress, cancel}) async {
          await destination.parent.create(recursive: true);
          await destination.writeAsBytes(archive, flush: true);
        },
        extractor:
            (
              release,
              archiveFile,
              executableFile,
              licenseFile, {
              cancel,
            }) async {
              await executableFile.writeAsBytes(executable, flush: true);
              await licenseFile.writeAsBytes(_licenseBytes, flush: true);
              extracting.complete();
              await cancel;
            },
      );
      final future = node.install(cancel: cancel.future);
      await extracting.future;
      cancel.complete();
      await expectLater(
        future,
        throwsA(
          isA<NodeInstallException>().having(
            (error) => error.cancelled,
            'cancelled',
            isTrue,
          ),
        ),
      );
      expect(await node.installed(), isNull);
      expect(versionDir(release).existsSync(), isFalse);
      expect(stagingEntries(release), isEmpty);
    });

    test(
      'cancelling a download cleans up and allows a later install',
      () async {
        final archive = utf8.encode('archive');
        final executable = utf8.encode('node');
        final release = _makeRelease(archive: archive, executable: executable);
        final started = Completer<void>();
        final signal = Completer<void>();
        var downloads = 0;
        final node = ManagedNode(
          root: root.path,
          release: release,
          extractor: _writeExtractor(executable, _licenseBytes),
          downloader: (release, destination, {onProgress, cancel}) async {
            downloads++;
            await destination.parent.create(recursive: true);
            await destination.writeAsBytes(archive, flush: true);
            started.complete();
            await signal.future;
            await cancel;
            throw const NodeInstallException('cancelled', cancelled: true);
          },
        );
        final future = node.install(cancel: signal.future);
        await started.future;
        signal.complete();
        await expectLater(
          future,
          throwsA(
            isA<NodeInstallException>().having(
              (error) => error.cancelled,
              'cancelled',
              isTrue,
            ),
          ),
        );
        expect(await node.installed(), isNull);
        expect(stagingEntries(release), isEmpty);
        expect(versionDir(release).existsSync(), isFalse);
        expect(downloads, 1);

        final retry = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        );
        expect(await retry.node().install(), expectedExecutable(release));
      },
    );

    test(
      'cleans up after failures and verifies the extracted executable',
      () async {
        final archive = utf8.encode('archive');
        final executable = utf8.encode('node');
        final release = _makeRelease(archive: archive, executable: executable);

        final failingDownload = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        )..failDownload = true;
        await expectLater(
          failingDownload.node().install(),
          throwsA(isA<NodeInstallException>()),
        );
        expect(stagingEntries(release), isEmpty);
        expect(versionDir(release).existsSync(), isFalse);

        final failingExtract = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        )..failExtract = true;
        await expectLater(
          failingExtract.node().install(),
          throwsA(isA<NodeInstallException>()),
        );
        expect(stagingEntries(release), isEmpty);
        expect(versionDir(release).existsSync(), isFalse);

        final wrongExecutable = _makeRelease(
          archive: archive,
          executable: executable,
          executableSha256: '1' * 64,
        );
        final wrongHarness = _Harness(
          root: root.path,
          release: wrongExecutable,
          archive: archive,
          executable: executable,
        );
        await expectLater(
          wrongHarness.node().install(),
          throwsA(
            isA<NodeInstallException>().having(
              (error) => error.message,
              'message',
              contains('executable'),
            ),
          ),
        );
        expect(await wrongHarness.node().installed(), isNull);
        expect(stagingEntries(wrongExecutable), isEmpty);
        expect(versionDir(wrongExecutable).existsSync(), isFalse);
        expect(wrongHarness.extractions, 1);

        final wrongLicense = _makeRelease(
          archive: archive,
          executable: executable,
          licenseSize: 8,
        );
        final wrongLicenseHarness = _Harness(
          root: root.path,
          release: wrongLicense,
          archive: archive,
          executable: executable,
        );
        await expectLater(
          wrongLicenseHarness.node().install(),
          throwsA(
            isA<NodeInstallException>().having(
              (error) => error.message,
              'message',
              contains('license file'),
            ),
          ),
        );
        expect(await wrongLicenseHarness.node().installed(), isNull);
        expect(versionDir(wrongLicense).existsSync(), isFalse);
        expect(stagingEntries(wrongLicense), isEmpty);

        final retry = _Harness(
          root: root.path,
          release: release,
          archive: archive,
          executable: executable,
        );
        expect(await retry.node().install(), expectedExecutable(release));
      },
    );

    test('concurrent installs share one download and extraction', () async {
      final archive = utf8.encode('archive bytes');
      final executable = utf8.encode('node bytes');
      final release = _makeRelease(archive: archive, executable: executable);
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
      );
      final gate = Completer<void>();
      harness.downloadGate = gate;
      final first = harness.node();
      final second = harness.node();
      final installs = [first.install(), second.install()];
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      final paths = await Future.wait(installs);
      expect(paths, [expectedExecutable(release), expectedExecutable(release)]);
      expect(harness.downloads, 1);
      expect(harness.extractions, 1);
      expect(await first.installed(), paths.first);
      expect(await second.install(), paths.first);
      expect(harness.downloads, 1);
    });

    test('unpacks only the pinned files with the system tar', () async {
      final executable = utf8.encode('#!/bin/sh\necho fake node\n');
      final license = utf8.encode('Node.js license text\n');
      final archive = _tarGz({
        'node-v24.24.0-linux-x64/bin/node': executable,
        'node-v24.24.0-linux-x64/LICENSE': license,
        'node-v24.24.0-linux-x64/lib/node_modules/npm/bin/npm-cli.js': utf8
            .encode('ignored'),
      });
      final release = _makeRelease(
        archive: archive,
        executable: executable,
        archiveName: 'node-v24.24.0-linux-x64.tar.gz',
      );
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
        license: license,
        useRealExtractor: true,
      );
      final path = await harness.node().install();
      expect(path, expectedExecutable(release));
      expect(await File(path).readAsBytes(), executable);
      expect(
        await File(p.join(p.dirname(path), 'LICENSE')).readAsBytes(),
        license,
      );
      expect(
        versionDir(release).listSync().map((e) => p.basename(e.path)).toSet(),
        {release.executableName, 'LICENSE'},
      );
      if (!Platform.isWindows) {
        expect(FileStat.statSync(path).mode & 0x49, isNot(0));
      }
    });

    test('fails cleanly when the archive lacks the license', () async {
      final executable = utf8.encode('fake node');
      final archive = _tarGz({'node-v24.24.0-linux-x64/bin/node': executable});
      final release = _makeRelease(
        archive: archive,
        executable: executable,
        archiveName: 'node-v24.24.0-linux-x64.tar.gz',
      );
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
        useRealExtractor: true,
      );
      await expectLater(
        harness.node().install(),
        throwsA(isA<NodeInstallException>()),
      );
      expect(await harness.node().installed(), isNull);
      expect(versionDir(release).existsSync(), isFalse);
      expect(stagingEntries(release), isEmpty);
    });

    test('stops extracting a member larger than its limit', () async {
      final executable = utf8.encode('fake node');
      final archive = _tarGz({
        'node-v24.24.0-linux-x64/bin/node': executable,
        'node-v24.24.0-linux-x64/LICENSE': List<int>.filled(
          (1 << 20) + 1,
          0x41,
        ),
      });
      final release = _makeRelease(
        archive: archive,
        executable: executable,
        archiveName: 'node-v24.24.0-linux-x64.tar.gz',
      );
      final harness = _Harness(
        root: root.path,
        release: release,
        archive: archive,
        executable: executable,
        useRealExtractor: true,
      );
      await expectLater(
        harness.node().install(),
        throwsA(
          isA<NodeInstallException>().having(
            (error) => error.message,
            'message',
            contains('oversized'),
          ),
        ),
      );
      expect(await harness.node().installed(), isNull);
      expect(versionDir(release).existsSync(), isFalse);
      expect(stagingEntries(release), isEmpty);
    });
  });
}
