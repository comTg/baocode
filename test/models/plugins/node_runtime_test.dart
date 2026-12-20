import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _linux = NodeTarget(os: NodeOs.linux, arch: NodeArch.x64);
const _windows = NodeTarget(os: NodeOs.windows, arch: NodeArch.x64);
const _elf = <int>[0x7f, 0x45, 0x4c, 0x46, 1, 2, 3, 4];
const _otherElf = <int>[0x7f, 0x45, 0x4c, 0x46, 9, 9, 9, 9, 9];
const _mz = <int>[0x4d, 0x5a, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00];

String _sha(List<int> bytes) => sha256.convert(bytes).toString();
final _elfSha = _sha(_elf);
final _nativeTarget = Platform.isWindows ? _windows : _linux;
final _nativeBytes = Platform.isWindows ? _mz : _elf;
final _nativeSha = _sha(_nativeBytes);
final String? _posixSkip = Platform.isWindows ? 'POSIX-specific fixture' : null;

List<int> _nativeBytesFor(NodeTarget target) => target.isWindows ? _mz : _elf;

/// Keep fixtures under our private temp root from depending on a permissive
/// umask; real group/other-writable permissions are tested separately.
void _restrict(FileSystemEntity entity) {
  if (Platform.isWindows) return;
  try {
    if ((FileStat.statSync(entity.path).mode & 0x12) == 0) return;
    Process.runSync('chmod', [
      entity is Directory ? '700' : '600',
      entity.path,
    ]);
  } on FileSystemException {
    // Cleanup may remove a path while tests finish.
  }
}

void _chmod(FileSystemEntity entity, String mode) {
  final result = Process.runSync('chmod', [mode, entity.path]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

File _file(Directory root, String relative, {List<int> bytes = _elf}) {
  final file = File(p.joinAll([root.path, ...relative.split('/')]));
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes, flush: true);
  _restrict(file.parent);
  _restrict(file);
  return file;
}

File _node(Directory root, String directory, {List<int>? bytes}) => _file(
  root,
  [if (directory.isNotEmpty) directory, _nativeTarget.executableName].join('/'),
  bytes: bytes ?? _nativeBytes,
);

String _real(FileSystemEntity entity) {
  var value = entity.resolveSymbolicLinksSync();
  if (Platform.isWindows && value.startsWith(r'\\?\')) {
    final rest = value.substring(4);
    if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(rest)) value = rest;
  }
  return p.normalize(value);
}

NodeProbeReport _report(
  NodeTarget target, {
  String version = '24.24.0',
  String? platform,
  String? arch,
  bool esm = true,
  bool fetch = true,
  bool webStreams = true,
  bool permission = true,
  bool builtins = true,
}) => NodeProbeReport(
  version: version,
  platform: platform ?? target.nodePlatform,
  arch: arch ?? target.nodeArch,
  esm: esm,
  fetch: fetch,
  webStreams: webStreams,
  permission: permission,
  builtins: builtins,
);

NodeProbe _probe(
  List<String> calls, {
  NodeProbeReport? report,
  Future<NodeProbeReport> Function(String executable)? onCall,
}) => (executable) {
  calls.add(executable);
  return onCall == null
      ? Future.value(report ?? _report(_nativeTarget))
      : onCall(executable);
};

Map<String, Object?> _custom(String path) => {
  NodeRuntimeSettings.modeKey: 'custom',
  NodeRuntimeSettings.pathKey: path,
};
Map<String, Object?> _mode(String mode) => {NodeRuntimeSettings.modeKey: mode};

NodeRuntimeResolver _resolver({
  Map<String, Object?> settings = const {},
  Map<String, String> environment = const {},
  NodeTarget? target,
  NodeRuntimePolicy policy = const NodeRuntimePolicy(),
  Set<String>? approvedSha256,
  NodeTrustCheck? verifyTrust,
  NodeProbe? probe,
  Future<String?> Function()? installed,
  Future<String> Function()? install,
  bool allowDownload = false,
  List<String> projectDirectories = const [],
  List<String> temporaryDirectories = const [],
  List<String> systemDirectories = const [],
  String? selfExecutable,
}) {
  final resolvedTarget = target ?? _nativeTarget;
  return NodeRuntimeResolver(
    settings: settings,
    environment: environment,
    target: resolvedTarget,
    policy: policy,
    approvedSha256: approvedSha256 ?? {_sha(_nativeBytesFor(resolvedTarget))},
    verifyTrust: verifyTrust,
    probe: probe,
    installed: installed,
    install: install,
    allowDownload: allowDownload,
    projectDirectories: projectDirectories,
    temporaryDirectories: temporaryDirectories,
    systemDirectories: systemDirectories,
    selfExecutable:
        selfExecutable ??
        (resolvedTarget.isWindows
            ? r'C:\Program Files\BaoCode\baocode.exe'
            : '/opt/baocode/baocode'),
  );
}

NodeRuntimeFound _found(NodeResolution result) {
  expect(result, isA<NodeRuntimeFound>());
  return result as NodeRuntimeFound;
}

NodeRuntimeUnavailable _unavailable(NodeResolution result) {
  expect(result, isA<NodeRuntimeUnavailable>());
  return result as NodeRuntimeUnavailable;
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('node-runtime-test-');
    _restrict(temp);
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a handle briefly.
    }
  });

  test('settings: mode and path come from the user-level map', () {
    final cases = <(Map<String, Object?>, NodeMode, String?)>[
      (
        {
          NodeRuntimeSettings.modeKey: ' custom ',
          NodeRuntimeSettings.pathKey: ' /opt/node/bin/node ',
        },
        NodeMode.custom,
        '/opt/node/bin/node',
      ),
      (const {}, NodeMode.auto, null),
      ({NodeRuntimeSettings.modeKey: 'managed'}, NodeMode.managed, null),
      ({NodeRuntimeSettings.modeKey: 'bogus'}, NodeMode.auto, null),
      ({NodeRuntimeSettings.pathKey: '   '}, NodeMode.auto, null),
      ({NodeRuntimeSettings.pathKey: 42}, NodeMode.auto, null),
    ];
    for (final (settings, mode, path) in cases) {
      final parsed = NodeRuntimeSettings.fromMap(settings);
      expect((parsed.mode, parsed.path), (mode, path));
    }
  });

  test(
    'resolution: native paths prefer PATH in auto and fall back to managed',
    () async {
      final pathNode = _node(temp, 'path');
      final managed = _node(temp, 'managed');
      if (Platform.isWindows) {
        expect(_nativeTarget, _windows);
        expect(pathNode.path.endsWith('node.exe'), isTrue);
        expect(pathNode.readAsBytesSync(), _mz);
      }
      final probed = <String>[];
      var installed = 0;
      var installs = 0;

      final fromPath = _found(
        await _resolver(
          settings: _mode('auto'),
          environment: {'PATH': pathNode.parent.path},
          probe: _probe(probed),
          installed: () async {
            installed++;
            return managed.path;
          },
          install: () async {
            installs++;
            return managed.path;
          },
        ).resolve(),
      );
      expect(fromPath.source, NodeRuntimeSource.system);
      expect(fromPath.executable, _real(pathNode));
      expect(fromPath.version, '24.24.0');
      expect(probed, [_real(pathNode)]);
      expect((installed, installs), (0, 0));

      probed.clear();
      final fallback = _found(
        await _resolver(
          settings: _mode('auto'),
          environment: {'PATH': p.join(temp.path, 'missing')},
          probe: _probe(probed),
          installed: () async {
            installed++;
            return managed.path;
          },
          install: () async {
            installs++;
            throw StateError('download should not run');
          },
        ).resolve(),
      );
      expect(fallback.source, NodeRuntimeSource.managed);
      expect(fallback.executable, _real(managed));
      expect(fallback.version, '24.24.0');
      expect(probed, [_real(managed)]);
      expect((installed, installs), (1, 0));
      expect(
        fallback.failures.any(
          (f) =>
              f.source == NodeRuntimeSource.system &&
              f.kind == NodeFailureKind.notFound,
        ),
        isTrue,
      );
    },
  );

  test('resolution: auto dereferences/dedupes PATH; custom pins one path with no fallback or download', () async {
    final real = _file(temp, 'real/node');
    final alias = Link(p.join(temp.path, 'alias'))
      ..createSync(real.parent.path);
    final probed = <String>[];
    final auto = _found(
      await _resolver(
        settings: _mode('auto'),
        environment: {'PATH': '${alias.path}:${real.parent.path}'},
        probe: _probe(probed),
      ).resolve(),
    );
    expect(auto.source, NodeRuntimeSource.system);
    expect(auto.executable, real.resolveSymbolicLinksSync());
    expect(auto.version, '24.24.0');
    expect(probed, [auto.executable]);

    final chosen = _file(temp, 'chosen/node');
    final other = _file(temp, 'other/node');
    var installed = 0;
    var installs = 0;
    probed.clear();
    Future<NodeResolution> run(String path) => _resolver(
      settings: _custom(path),
      environment: {'PATH': other.parent.path},
      probe: _probe(probed),
      installed: () async {
        installed++;
        return other.path;
      },
      install: () async {
        installs++;
        return other.path;
      },
      allowDownload: true,
    ).resolve();

    final found = _found(await run(chosen.path));
    expect(found.source, NodeRuntimeSource.custom);
    expect(found.executable, chosen.resolveSymbolicLinksSync());
    expect(probed, [found.executable]);
    expect((installed, installs), (0, 0));

    probed.clear();
    final missing = _unavailable(
      await run(p.join(temp.path, 'missing', 'node')),
    );
    expect(missing.failures.single.kind, NodeFailureKind.notFound);
    expect((missing.needsInstall, missing.noCandidates), (false, true));
    expect(probed, isEmpty);
    expect((installed, installs), (0, 0));

    final unset = _unavailable(
      await _resolver(
        settings: _mode('custom'),
        probe: _probe(probed),
      ).resolve(),
    );
    expect(unset.failures.single.kind, NodeFailureKind.rejected);
    expect(unset.needsInstall, isFalse);
  }, skip: _posixSkip);

  test('resolution: system never borrows managed; managed downloads only when authorized', () async {
    final systemNode = _node(temp, 'system');
    final managed = _node(temp, 'managed');
    final probed = <String>[];
    var installed = 0;
    var installs = 0;
    NodeRuntimeResolver make(
      String mode, {
      Map<String, String> environment = const {},
      Future<String?> Function()? installedFn,
      bool allowDownload = false,
    }) => _resolver(
      settings: _mode(mode),
      environment: environment,
      probe: _probe(probed),
      installed:
          installedFn ??
          () async {
            installed++;
            return managed.path;
          },
      install: () async {
        installs++;
        return managed.path;
      },
      allowDownload: allowDownload,
    );

    final system = _found(
      await make(
        'system',
        environment: {'PATH': systemNode.parent.path},
      ).resolve(),
    );
    expect(system.source, NodeRuntimeSource.system);
    expect((installed, installs), (0, 0));

    probed.clear();
    final none = _unavailable(await make('system').resolve());
    expect(none.noCandidates, isTrue);
    expect((none.probeFailed, none.needsInstall), (false, false));
    expect(probed, isEmpty);
    expect((installed, installs), (0, 0));

    final managedFound = _found(
      await make(
        'managed',
        environment: {'PATH': systemNode.parent.path},
        installedFn: () async {
          installed++;
          return managed.path;
        },
        allowDownload: true,
      ).resolve(),
    );
    expect(managedFound.source, NodeRuntimeSource.managed);
    expect(managedFound.executable, _real(managed));
    expect(probed, [managedFound.executable]);
    expect(installs, 0);

    probed.clear();
    final pending = _unavailable(
      await make('managed', installedFn: () async => null).resolve(),
    );
    expect(pending.needsInstall, isTrue);
    expect(
      pending.failures.any((f) => f.kind == NodeFailureKind.needsDownload),
      isTrue,
    );
    expect(probed, isEmpty);
    expect(installs, 0);

    final downloaded = _found(
      await make(
        'managed',
        installedFn: () async => null,
        allowDownload: true,
      ).resolve(),
    );
    expect(downloaded.source, NodeRuntimeSource.downloaded);
    expect(downloaded.executable, _real(managed));
    expect(installs, 1);
    expect(probed, [_real(managed)]);
  });

  test('resolution: managed failures and downloaded files still need trust and probing', () async {
    final probed = <String>[];
    final bad = _node(temp, 'downloaded');
    final cases =
        <(Future<String?> Function(), Future<String> Function()?, String)>[
          (() async => throw StateError('broken state'), null, 'broken state'),
          (
            () async => null,
            () async => throw StateError('offline'),
            'offline',
          ),
          (() async => null, () async => ' ', 'no executable'),
          (() async => null, () async => bad.path, 'SHA-256'),
        ];
    for (final (installedFn, installFn, reason) in cases) {
      final result = _unavailable(
        await _resolver(
          settings: _mode('managed'),
          approvedSha256: const {},
          allowDownload: installFn != null,
          probe: _probe(probed),
          installed: installedFn,
          install: installFn,
        ).resolve(),
      );
      expect(result.needsInstall, isTrue);
      expect(result.reason, contains(reason));
      expect(probed, isEmpty);
    }
  });

  test('resolution: auto falls through preferred, system, managed and authorized download, keeping diagnostics', () async {
    final preferred = _node(temp, 'preferred');
    final system = _node(temp, 'system');
    final managed = _node(temp, 'managed');
    final preferredReal = _real(preferred);
    final systemReal = _real(system);
    final managedReal = _real(managed);
    final probed = <String>[];
    var installed = 0;
    var installs = 0;
    NodeRuntimeResolver make({
      Map<String, Object?> settings = const {},
      Map<String, String> environment = const {},
      Future<String?> Function()? installedFn,
      bool allowDownload = false,
    }) => _resolver(
      settings: settings,
      environment: environment,
      probe: _probe(
        probed,
        onCall: (exe) async => exe == preferredReal
            ? throw const NodeProbeException('broken preferred Node')
            : _report(_nativeTarget),
      ),
      installed:
          installedFn ??
          () async {
            installed++;
            return managed.path;
          },
      install: () async {
        installs++;
        return managed.path;
      },
      allowDownload: allowDownload,
    );

    final systemFound = _found(
      await make(
        settings: {
          NodeRuntimeSettings.modeKey: 'auto',
          NodeRuntimeSettings.pathKey: preferred.path,
        },
        environment: {'PATH': system.parent.path},
        allowDownload: true,
      ).resolve(),
    );
    expect(
      (systemFound.source, systemFound.executable),
      (NodeRuntimeSource.system, systemReal),
    );
    expect(probed, [preferredReal, systemReal]);
    expect((installed, installs), (0, 0));
    expect(
      systemFound.failures.any(
        (f) =>
            f.source == NodeRuntimeSource.preferred &&
            f.kind == NodeFailureKind.probeFailed &&
            f.message.contains('broken preferred Node'),
      ),
      isTrue,
    );

    probed.clear();
    final managedFound = _found(await make(settings: _mode('auto')).resolve());
    expect(
      (managedFound.source, managedFound.executable),
      (NodeRuntimeSource.managed, managedReal),
    );
    expect(probed, [managedReal]);
    expect(installs, 0);

    probed.clear();
    final pending = _unavailable(
      await make(
        settings: _mode('auto'),
        installedFn: () async => null,
      ).resolve(),
    );
    expect(pending.needsInstall, isTrue);
    expect(
      pending.failures.any((f) => f.kind == NodeFailureKind.needsDownload),
      isTrue,
    );
    expect(
      pending.failures.any(
        (f) =>
            f.source == NodeRuntimeSource.system &&
            f.kind == NodeFailureKind.notFound,
      ),
      isTrue,
    );
    expect(probed, isEmpty);

    final downloaded = _found(
      await make(
        settings: _mode('auto'),
        installedFn: () async => null,
        allowDownload: true,
      ).resolve(),
    );
    expect(downloaded.source, NodeRuntimeSource.downloaded);
    expect(probed, [managedReal]);
    expect(installs, 1);
  });

  test(
    'resolution: recheck sees a removed runtime instead of reusing a result',
    () async {
      final nodeFile = _node(temp, '');
      final probed = <String>[];
      final resolver = _resolver(
        settings: _mode('system'),
        environment: {'PATH': nodeFile.parent.path},
        probe: _probe(probed),
      );
      expect(await resolver.resolve(), isA<NodeRuntimeFound>());
      expect(probed, hasLength(1));
      nodeFile.deleteSync();
      final after = _unavailable(await resolver.recheck());
      expect((after.noCandidates, after.probeFailed), (true, false));
      expect(probed, hasLength(1));
    },
  );

  test(
    'trust: approved SHA-256, fail-closed empty set, and injected checks',
    () async {
      final nodeFile = _node(temp, '');
      final probed = <String>[];
      NodeRuntimeResolver make({
        Set<String> approved = const {},
        NodeTrustCheck? verifyTrust,
      }) => _resolver(
        settings: _custom(nodeFile.path),
        approvedSha256: approved,
        verifyTrust: verifyTrust,
        probe: _probe(probed),
      );

      final empty = _unavailable(await make().resolve());
      expect(empty.failures.single.kind, NodeFailureKind.untrusted);
      expect(empty.reason, contains('SHA-256'));
      final wrong = _unavailable(await make(approved: {'0' * 64}).resolve());
      expect(wrong.failures.single.kind, NodeFailureKind.untrusted);
      expect(probed, isEmpty);

      final found = _found(await make(approved: {_nativeSha}).resolve());
      expect(probed, [found.executable]);
      probed.clear();
      final denied = _unavailable(
        await make(verifyTrust: (_) async => 'denied by test').resolve(),
      );
      expect(denied.failures.single.message, 'denied by test');
      expect(probed, isEmpty);
      final injected = _found(
        await make(verifyTrust: (_) async => null).resolve(),
      );
      expect(injected.executable, _real(nodeFile));
      expect(probed, hasLength(1));
    },
  );

  test(
    'trust: runtimes swapped during trust or probing are rejected',
    () async {
      final probed = <String>[];
      final contentFile = _file(temp, 'content/node');
      final swapped = _unavailable(
        await _resolver(
          settings: _custom(contentFile.path),
          probe: _probe(probed),
          verifyTrust: (exe) async {
            File(exe).writeAsBytesSync(_otherElf, flush: true);
            return null;
          },
        ).resolve(),
      );
      expect(swapped.failures.single.kind, NodeFailureKind.changed);

      final linkedFile = _file(temp, 'links/node');
      final other = _file(temp, 'links/other/node');
      final relinked = _unavailable(
        await _resolver(
          settings: _custom(linkedFile.path),
          probe: _probe(probed),
          verifyTrust: (exe) async {
            File(exe).deleteSync();
            Link(exe).createSync(other.path);
            return null;
          },
        ).resolve(),
      );
      expect(relinked.failures.single.kind, NodeFailureKind.changed);
      expect(probed, isEmpty);

      final probedFile = _file(temp, 'probed/node');
      final duringProbe = _unavailable(
        await _resolver(
          settings: _custom(probedFile.path),
          probe: _probe(
            probed,
            onCall: (exe) async {
              File(exe).writeAsBytesSync(_otherElf, flush: true);
              return _report(_linux);
            },
          ),
        ).resolve(),
      );
      expect(duringProbe.failures.single.kind, NodeFailureKind.changed);
      expect(probed, hasLength(1));
    },
    skip: _posixSkip,
  );

  test('safety: unsafe paths, scripts and escaping symlinks are rejected before probing', () async {
    if (!Platform.isWindows) {
      expect(
        (FileStat.statSync(temp.path).mode & 0x12),
        0,
        reason: 'the test temp root must stay private',
      );
    }
    final probed = <String>[];
    final marker = p.join(temp.path, 'executed');
    final scriptText = '#!/bin/sh\ntouch "$marker"\n';
    final script = _file(temp, 'scripts/node', bytes: utf8.encode(scriptText));
    if (!Platform.isWindows) _chmod(script, '700');
    final moduleNode = _file(temp, 'node_modules/pkg/node');
    final projectNode = _file(temp, 'project/bin/node');
    final tempNode = _file(temp, 'scratch/node');
    final selfNode = _file(temp, 'app/node');
    final approved = {_elfSha, _sha(utf8.encode(scriptText))};
    final rawCases = <(String, String, List<String>, List<String>, String)>[
      (script.path, '/opt/baocode/baocode', const [], const [], 'native'),
      (
        moduleNode.path,
        '/opt/baocode/baocode',
        const [],
        const [],
        'node_modules',
      ),
      (
        projectNode.path,
        '/opt/baocode/baocode',
        [p.join(temp.path, 'project')],
        const [],
        'project',
      ),
      (
        tempNode.path,
        '/opt/baocode/baocode',
        const [],
        [p.join(temp.path, 'scratch')],
        'temporary',
      ),
      (selfNode.path, selfNode.path, const [], const [], 'BaoCode'),
      (
        p.join('relative', 'node'),
        '/opt/baocode/baocode',
        const [],
        const [],
        'not absolute',
      ),
      (
        '//server/share/node',
        '/opt/baocode/baocode',
        const [],
        const [],
        'UNC',
      ),
      (
        p.join(temp.path, 'tools', 'node.sh'),
        '/opt/baocode/baocode',
        const [],
        const [],
        'Scripts',
      ),
      (
        p.join(temp.path, 'tools', 'other'),
        '/opt/baocode/baocode',
        const [],
        const [],
        'named node',
      ),
    ];
    for (final (path, self, projects, temps, reason) in rawCases) {
      final result = _unavailable(
        await _resolver(
          settings: _custom(path),
          approvedSha256: approved,
          probe: _probe(probed),
          projectDirectories: projects,
          temporaryDirectories: temps,
          selfExecutable: self,
        ).resolve(),
      );
      expect(
        result.failures.single.kind,
        NodeFailureKind.rejected,
        reason: path,
      );
      expect(result.reason, contains(reason), reason: path);
    }

    final scriptTarget = _file(temp, 'safe/node.sh');
    final linkCases = <(File, String, List<String>, List<String>, String)>[
      (
        projectNode,
        '/opt/baocode/baocode',
        [p.join(temp.path, 'project')],
        const [],
        'project',
      ),
      (moduleNode, '/opt/baocode/baocode', const [], const [], 'node_modules'),
      (
        tempNode,
        '/opt/baocode/baocode',
        const [],
        [p.join(temp.path, 'scratch')],
        'temporary',
      ),
      (selfNode, selfNode.path, const [], const [], 'BaoCode'),
      (scriptTarget, '/opt/baocode/baocode', const [], const [], 'Scripts'),
    ];
    for (var i = 0; i < linkCases.length; i++) {
      final (target, self, projects, temps, reason) = linkCases[i];
      final bin = Directory(p.join(temp.path, 'bin$i'))..createSync();
      _restrict(bin);
      final link = Link(p.join(bin.path, 'node'))..createSync(target.path);
      final result = _unavailable(
        await _resolver(
          settings: _custom(link.path),
          approvedSha256: approved,
          probe: _probe(probed),
          projectDirectories: projects,
          temporaryDirectories: temps,
          selfExecutable: self,
        ).resolve(),
      );
      expect(result.failures.single.kind, NodeFailureKind.rejected);
      expect(result.reason, contains(reason), reason: target.path);
    }
    expect(probed, isEmpty);
    expect(File(marker).existsSync(), isFalse);
  }, skip: _posixSkip);

  test('safety: POSIX permissions are enforced without relaxing the default temp rule', () async {
    if (!Platform.isWindows) {
      final secure = Directory(p.join(temp.path, 'secure'))..createSync();
      final nodeFile = _file(secure, 'node');
      _chmod(secure, '755');
      _chmod(nodeFile, '644');
      final probed = <String>[];
      Future<NodeResolution> run() => _resolver(
        settings: _custom(nodeFile.path),
        probe: _probe(probed),
      ).resolve();

      final found = _found(await run());
      expect(found.executable, nodeFile.resolveSymbolicLinksSync());
      probed.clear();
      _chmod(nodeFile, '770');
      final writableFile = _unavailable(await run());
      expect(writableFile.reason, contains('writable by other users'));
      expect(probed, isEmpty);
      _chmod(nodeFile, '644');
      _chmod(secure, '770');
      final writableDir = _unavailable(await run());
      expect(
        writableDir.reason,
        contains('directory is writable by other users'),
      );
      expect(probed, isEmpty);
    }
    if (Platform.isLinux) {
      final nodeFile = _file(temp, 'default-temp-node');
      final probed = <String>[];
      final result = _unavailable(
        await NodeRuntimeResolver(
          settings: _custom(nodeFile.path),
          environment: const {},
          target: _linux,
          probe: _probe(probed),
          systemDirectories: const [],
        ).resolve(),
      );
      expect(result.failures.single.kind, NodeFailureKind.rejected);
      expect(result.reason, contains('temporary'));
      expect(probed, isEmpty);
    }
  }, skip: _posixSkip);

  test('safety: Windows paths are checked case-insensitively for unsafe locations and names', () async {
    final probed = <String>[];
    final cases = <(String, NodeFailureKind, String?)>[
      (r'\\server\share\node.exe', NodeFailureKind.rejected, 'UNC'),
      ('//server/share/node.exe', NodeFailureKind.rejected, 'UNC'),
      ('node.exe', NodeFailureKind.rejected, 'not absolute'),
      ('C:node.exe', NodeFailureKind.rejected, 'not absolute'),
      (r'C:\Work\Repo\bin\node.exe', NodeFailureKind.rejected, 'project'),
      (r'c:\work\repo\bin\node.exe', NodeFailureKind.rejected, 'project'),
      (
        r'C:\Work\Repo\Node_Modules\NODE.EXE',
        NodeFailureKind.rejected,
        'node_modules',
      ),
      (
        r'c:\users\me\appdata\local\temp\NODE.EXE',
        NodeFailureKind.rejected,
        'temporary',
      ),
      (
        r'c:\program files\baocode\baocode.EXE',
        NodeFailureKind.rejected,
        'BaoCode',
      ),
      (r'C:\tools\node.CMD', NodeFailureKind.rejected, 'Scripts'),
      (r'C:\tools\Node.EXE', NodeFailureKind.notFound, null),
    ];
    for (final (path, kind, reason) in cases) {
      final result = _unavailable(
        await _resolver(
          settings: _custom(path),
          target: _windows,
          probe: _probe(probed, report: _report(_windows)),
          projectDirectories: const [r'C:\Work\Repo'],
          temporaryDirectories: const [r'C:\Users\me\AppData\Local\Temp'],
          selfExecutable: r'C:\Program Files\BaoCode\BaoCode.exe',
        ).resolve(),
      );
      expect(result.failures.single.kind, kind, reason: path);
      if (reason != null) expect(result.reason, contains(reason), reason: path);
    }
    expect(probed, isEmpty);
  });

  test('probe: rejects policy, target and capability mismatches', () async {
    final nodeFile = _node(temp, '');
    final probed = <String>[];
    final otherArch = NodeTarget(
      os: _nativeTarget.os,
      arch: _nativeTarget.arch == NodeArch.x64 ? NodeArch.arm64 : NodeArch.x64,
    );
    final wrongPlatform = _nativeTarget.nodePlatform == 'linux'
        ? 'darwin'
        : 'linux';
    final cases = <(NodeProbeReport, NodeTarget, String)>[
      (_report(_nativeTarget, version: '24.16.0'), _nativeTarget, '24.24.0'),
      (_report(_nativeTarget, version: '24.23.0'), _nativeTarget, '24.23.0'),
      (
        _report(_nativeTarget, version: '22.24.0'),
        _nativeTarget,
        'outside the supported policy',
      ),
      (
        _report(_nativeTarget, version: '26.0.0'),
        _nativeTarget,
        'outside the supported policy',
      ),
      (
        _report(_nativeTarget, platform: wrongPlatform),
        _nativeTarget,
        '$wrongPlatform/${_nativeTarget.nodeArch}',
      ),
      (
        _report(_nativeTarget, arch: otherArch.nodeArch),
        _nativeTarget,
        otherArch.nodeArch,
      ),
      (
        _report(otherArch, arch: _nativeTarget.nodeArch),
        otherArch,
        _nativeTarget.nodeArch,
      ),
      (_report(_nativeTarget, fetch: false), _nativeTarget, 'Fetch'),
      (_report(_nativeTarget, webStreams: false), _nativeTarget, 'Web Streams'),
      (_report(_nativeTarget, permission: false), _nativeTarget, 'permissions'),
      (_report(_nativeTarget, builtins: false), _nativeTarget, 'built-ins'),
    ];
    for (final (report, target, reason) in cases) {
      final result = _unavailable(
        await _resolver(
          settings: _custom(nodeFile.path),
          target: target,
          probe: _probe(probed, report: report),
        ).resolve(),
      );
      expect(result.failures.single.kind, NodeFailureKind.incompatible);
      expect(result.reason, contains(reason));
      expect((result.probeFailed, result.noCandidates), (true, false));
    }
  });

  test('probe: caller floor, probe errors, and missing candidates are distinguished', () async {
    final nodeFile = _node(temp, '');
    final probed = <String>[];
    Future<NodeResolution> run({
      NodeRuntimePolicy policy = const NodeRuntimePolicy(),
      NodeProbeReport? report,
      Future<NodeProbeReport> Function(String)? onCall,
      String? path,
    }) => _resolver(
      settings: _custom(path ?? nodeFile.path),
      policy: policy,
      probe: _probe(probed, report: report, onCall: onCall),
    ).resolve();

    final lowerFloor = _found(
      await run(
        policy: const NodeRuntimePolicy(minimumVersion: NodeVersion(24, 16, 0)),
        report: _report(_nativeTarget, version: '24.16.0'),
      ),
    );
    expect(lowerFloor.version, '24.16.0');
    probed.clear();
    final versioned = _found(
      await run(report: _report(_nativeTarget, version: 'v24.25.0')),
    );
    expect(versioned.version, '24.25.0');

    for (final (onCall, reason)
        in <(Future<NodeProbeReport> Function(String), String)>[
          ((_) async => throw const NodeProbeException('boom'), 'boom'),
          ((_) async => throw TimeoutException('slow'), 'timed out'),
        ]) {
      final result = _unavailable(await run(onCall: onCall));
      expect(result.failures.single.kind, NodeFailureKind.probeFailed);
      expect(result.reason, contains(reason));
    }
    probed.clear();
    final missing = _unavailable(
      await run(path: p.join(temp.path, 'nope', _nativeTarget.executableName)),
    );
    expect((missing.noCandidates, missing.probeFailed), (true, false));
    expect(probed, isEmpty);
  });

  test('discovery: PATH pollution is skipped, empty/relative entries filtered, config dirs and NVM newest-first', () async {
    final untrusted = _file(
      temp,
      'untrusted/node',
      bytes: const [0x7f, 0x45, 0x4c, 0x46, 9, 9],
    );
    final moduleNode = _file(temp, 'node_modules/x/node');
    final projectNode = _file(temp, 'project/node');
    final tempNode = _file(temp, 'scratch/node');
    final good = _file(temp, 'good/node');
    final probed = <String>[];
    final found = _found(
      await _resolver(
        settings: _mode('auto'),
        environment: {
          'PATH': [
            'relative',
            '',
            untrusted.parent.path,
            moduleNode.parent.path,
            projectNode.parent.path,
            tempNode.parent.path,
            good.parent.path,
          ].join(':'),
        },
        probe: _probe(probed),
        projectDirectories: [p.join(temp.path, 'project')],
        temporaryDirectories: [p.join(temp.path, 'scratch')],
      ).resolve(),
    );
    expect(found.source, NodeRuntimeSource.system);
    expect(found.executable, good.resolveSymbolicLinksSync());
    expect(probed, [found.executable]);

    probed.clear();
    final filtered = _unavailable(
      await _resolver(
        settings: _mode('system'),
        environment: {'PATH': ':relative::'},
        probe: _probe(probed),
      ).resolve(),
    );
    expect(filtered.noCandidates, isTrue);
    expect(
      filtered.failures.every((f) => f.kind == NodeFailureKind.notFound),
      isTrue,
    );

    final common = _file(temp, 'common/node');
    final commonFound = _found(
      await _resolver(
        settings: _mode('system'),
        probe: _probe(probed),
        systemDirectories: [common.parent.path],
      ).resolve(),
    );
    expect(commonFound.executable, common.resolveSymbolicLinksSync());

    final home = Directory(p.join(temp.path, 'home'))..createSync();
    _restrict(home);
    final older = _file(
      Directory(p.join(home.path, '.nvm/versions/node/v22.24.0')),
      'bin/node',
    );
    final newest = _file(
      Directory(p.join(home.path, '.nvm/versions/node/v24.24.0')),
      'bin/node',
    );
    probed.clear();
    final nvmFound = _found(
      await _resolver(
        settings: _mode('system'),
        environment: {'HOME': home.path},
        probe: _probe(probed),
      ).resolve(),
    );
    expect(nvmFound.executable, newest.resolveSymbolicLinksSync());
    expect(probed, [nvmFound.executable]);
    expect(older.existsSync(), isTrue);
  }, skip: _posixSkip);

  test(
    'probe: bundled probe refuses a relative executable without launching it',
    () async {
      await expectLater(
        probeNodeExecutable('node'),
        throwsA(isA<NodeProbeException>()),
      );
      await expectLater(
        probeNodeExecutable('./node'),
        throwsA(isA<NodeProbeException>()),
      );
    },
  );
}
