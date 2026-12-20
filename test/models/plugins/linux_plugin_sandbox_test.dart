import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_release.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final _linuxOnly = Platform.isLinux ? null : 'Linux-only sandbox';
final _presentBwrap = ['/bin/true', '/usr/bin/true'].firstWhere(
  (path) => FileSystemEntity.isFileSync(path),
  orElse: () => '/bin/true',
);

class _Fixture {
  _Fixture(this.root, this.host, this.packageDir, this.runtime);

  final Directory root;
  final File host;
  final Directory packageDir;
  final File runtime;

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp(
      'baocode-linux-sandbox-test-',
    );
    final hostDir = Directory(p.join(root.path, 'host'));
    hostDir.createSync();
    final host = File(p.join(hostDir.path, 'host.mjs'));
    host.writeAsStringSync('// test host\n');
    final packageDir = Directory(p.join(root.path, 'package'));
    packageDir.createSync();
    File(p.join(packageDir.path, 'package.json'))
        .writeAsStringSync('{"name":"fixture","version":"0.0.0"}\n');
    File(p.join(packageDir.path, 'opencode.mjs'))
        .writeAsStringSync('export const entry = "opencode";\n');
    File(p.join(packageDir.path, 'index.mjs'))
        .writeAsStringSync('export const entry = "index";\n');
    final runtime = File(p.join(root.path, 'node'));
    runtime.writeAsBytesSync(const [1, 2, 3, 4]);
    return _Fixture(root, host, packageDir, runtime);
  }

  Future<void> dispose() async {
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup of our own temporary fixture.
    }
  }
}

Future<void> _withFixture(Future<void> Function(_Fixture) body) async {
  final fixture = await _Fixture.create();
  try {
    await body(fixture);
  } finally {
    await fixture.dispose();
  }
}

LinuxPluginSandbox _sandbox({String? bwrapPath}) =>
    LinuxPluginSandbox.forTesting(bwrapPath ?? _presentBwrap);

NodeRuntimeFound _runtime(String executable) => NodeRuntimeFound(
  source: NodeRuntimeSource.managed,
  executable: executable,
  version: nodeVersion,
);

Future<LinuxPluginSandboxException> _expectFailure(
  Future<Process> future,
) async {
  try {
    final process = await future;
    process.kill(ProcessSignal.sigkill);
    fail('Expected LinuxPluginSandboxException but a process started.');
  } on LinuxPluginSandboxException catch (error) {
    return error;
  }
}

Future<LinuxPluginSandboxException> _startFails(
  _Fixture fixture,
  LinuxPluginSandbox sandbox, {
  String? hostPath,
  String? packageDir,
  String? runtime,
  String version = '0.2.108',
  String site = 'qoder',
}) => _expectFailure(
  sandbox.start(
    runtime: _runtime(runtime ?? fixture.runtime.path),
    hostPath: hostPath ?? fixture.host.path,
    packageDir: packageDir ?? fixture.packageDir.path,
    version: version,
    site: site,
  ),
);

void main() {
  test('rejects unsupported sites and non-plain versions', () async {
    await _withFixture((fixture) async {
      final sandbox = _sandbox();
      for (final site in [
        '',
        'other',
        'Qoder',
        'qoder-cn ',
        'qoder\n',
        'qoder-cn\u0000',
        '--site',
      ]) {
        final error = await _startFails(fixture, sandbox, site: site);
        expect(error.message, contains('site'), reason: site);
      }
      for (final version in [
        '',
        'latest',
        '1',
        '1.2',
        '1.2.3.4',
        'v1.2.3',
        '01.2.3',
        '1.2.3-rc.1',
        '1.2.3;id',
        '1.2.3 4',
        '-1.2.3',
        '1.2.3\n',
        '../1.2.3',
      ]) {
        final error = await _startFails(fixture, sandbox, version: version);
        expect(error.message, contains('version'), reason: version);
      }
      for (final site in ['qoder', 'qoder-cn']) {
        for (final version in ['0.0.0', '0.2.108', '24.24.0']) {
          final error = await _startFails(
            fixture,
            sandbox,
            site: site,
            version: version,
          );
          expect(error.message, contains('SHA-256'));
        }
      }
    });
  }, skip: _linuxOnly);

  test('rejects relative paths and control characters', () async {
    await _withFixture((fixture) async {
      final sandbox = _sandbox();
      var error = await _startFails(fixture, sandbox, hostPath: 'host.mjs');
      expect(error.message, contains('hostPath'));
      expect(error.message, contains('absolute'));

      error = await _startFails(fixture, sandbox, packageDir: 'package');
      expect(error.message, contains('packageDir'));
      expect(error.message, contains('absolute'));

      error = await _startFails(fixture, sandbox, runtime: 'node');
      expect(error.message, contains('runtime.executable'));
      expect(error.message, contains('absolute'));

      error = await _startFails(
        fixture,
        sandbox,
        hostPath: '${fixture.host.path}\n',
      );
      expect(error.message, contains('hostPath'));
      expect(error.message, contains('control'));

      error = await _startFails(
        fixture,
        sandbox,
        packageDir: '${fixture.packageDir.path}\u0000',
      );
      expect(error.message, contains('packageDir'));
      expect(error.message, contains('control'));

      error = await _startFails(
        fixture,
        sandbox,
        runtime: '${fixture.runtime.path}\u0001',
      );
      expect(error.message, contains('runtime.executable'));
      expect(error.message, contains('control'));
    });
  }, skip: _linuxOnly);

  test('rejects missing, symlinked or non-regular host scripts', () async {
    await _withFixture((fixture) async {
      final sandbox = _sandbox();
      var error = await _startFails(
        fixture,
        sandbox,
        hostPath: p.join(fixture.root.path, 'missing.mjs'),
      );
      expect(error.message, contains('Host script'));
      expect(error.message, contains('does not exist'));

      final link = Link(p.join(fixture.root.path, 'host-link.mjs'));
      link.createSync(fixture.host.path);
      error = await _startFails(fixture, sandbox, hostPath: link.path);
      expect(error.message, contains('Host script'));
      expect(error.message, contains('symbolic link'));

      error = await _startFails(
        fixture,
        sandbox,
        hostPath: fixture.packageDir.path,
      );
      expect(error.message, contains('Host script'));
      expect(error.message, contains('regular file'));
    });
  }, skip: _linuxOnly);

  test('rejects invalid package directories and package files', () async {
    await _withFixture((fixture) async {
      final sandbox = _sandbox();
      var error = await _startFails(
        fixture,
        sandbox,
        packageDir: p.join(fixture.root.path, 'missing-package'),
      );
      expect(error.message, contains('packageDir'));
      expect(error.message, contains('does not exist'));

      error = await _startFails(
        fixture,
        sandbox,
        packageDir: fixture.host.path,
      );
      expect(error.message, contains('packageDir'));
      expect(error.message, contains('directory'));

      final packageLink = Link(p.join(fixture.root.path, 'package-link'));
      packageLink.createSync(fixture.packageDir.path);
      error = await _startFails(fixture, sandbox, packageDir: packageLink.path);
      expect(error.message, contains('packageDir'));
      expect(error.message, contains('symbolic link'));

      final opencode = File(p.join(fixture.packageDir.path, 'opencode.mjs'));
      opencode.deleteSync();
      Link(opencode.path).createSync(fixture.host.path);
      error = await _startFails(fixture, sandbox);
      expect(error.message, contains('opencode.mjs'));
      expect(error.message, contains('symbolic link'));
      Link(opencode.path).deleteSync();
      opencode.writeAsStringSync('export const entry = "opencode";\n');

      final index = File(p.join(fixture.packageDir.path, 'index.mjs'));
      index.deleteSync();
      error = await _startFails(fixture, sandbox);
      expect(error.message, contains('index.mjs'));
      expect(error.message, contains('does not exist'));
      index.writeAsStringSync('export const entry = "index";\n');

      final manifest = File(p.join(fixture.packageDir.path, 'package.json'));
      manifest.deleteSync();
      Directory(manifest.path).createSync();
      error = await _startFails(fixture, sandbox);
      expect(error.message, contains('package.json'));
      expect(error.message, contains('regular file'));
    });
  }, skip: _linuxOnly);

  test('refuses to run without a usable bubblewrap', () async {
    await _withFixture((fixture) async {
      var error = await _startFails(
        fixture,
        _sandbox(bwrapPath: p.join(fixture.root.path, 'missing-bwrap')),
      );
      expect(error.message, contains('bubblewrap'));
      expect(error.message, contains('not found'));

      error = await _startFails(
        fixture,
        _sandbox(bwrapPath: fixture.packageDir.path),
      );
      expect(error.message, contains('not a regular file'));

      final plain = File(p.join(fixture.root.path, 'not-executable'));
      plain.writeAsStringSync('#!/bin/sh\n');
      error = await _startFails(fixture, _sandbox(bwrapPath: plain.path));
      expect(error.message, contains('not executable'));

      error = await _startFails(fixture, _sandbox(bwrapPath: 'bwrap'));
      expect(error.message, contains('bubblewrap path'));
      expect(error.message, contains('absolute'));
    });
  }, skip: _linuxOnly);

  test(
    'rejects runtimes that are not files or miss the pinned SHA-256',
    () async {
      await _withFixture((fixture) async {
        final sandbox = _sandbox();
        var error = await _startFails(fixture, sandbox);
        expect(error.message, contains('SHA-256'));
        expect(error.message, contains('linux-'));

        error = await _startFails(
          fixture,
          sandbox,
          runtime: p.join(fixture.root.path, 'missing-node'),
        );
        expect(error.message, contains('Node runtime'));
        expect(error.message, contains('does not exist'));

        error = await _startFails(
          fixture,
          sandbox,
          runtime: fixture.packageDir.path,
        );
        expect(error.message, contains('Node runtime'));
        expect(error.message, contains('regular file'));

        final runtimeLink = Link(p.join(fixture.root.path, 'node-link'));
        runtimeLink.createSync(fixture.runtime.path);
        error = await _startFails(fixture, sandbox, runtime: runtimeLink.path);
        expect(error.message, contains('Node runtime'));
        expect(error.message, contains('symbolic link'));
      });
    },
    skip: _linuxOnly,
  );

  test('builds restricted bubblewrap arguments', () {
    const hostPath = '/opt/baocode/host/host.mjs';
    const packageDir = '/var/lib/baocode/packages/qoder/0.2.108';
    const runtimePath = '/var/lib/baocode/node/linux-x64/24.24.0/node';
    const systemBinds = [
      LinuxPluginSystemBind(
        sourcePath: '/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2',
        guestPath: '/lib64/ld-linux-x86-64.so.2',
      ),
      LinuxPluginSystemBind(
        sourcePath: '/usr/lib/x86_64-linux-gnu/libc.so.6',
        guestPath: '/lib/x86_64-linux-gnu/libc.so.6',
      ),
    ];
    final arguments = buildLinuxPluginSandboxArguments(
      hostPath: hostPath,
      packageDir: packageDir,
      runtimePath: runtimePath,
      version: '0.2.108',
      site: 'qoder-cn',
      systemBinds: systemBinds,
    );
    expect(arguments, const [
      '--unshare-all',
      '--unshare-user',
      '--unshare-net',
      '--die-with-parent',
      '--new-session',
      '--cap-drop',
      'ALL',
      '--clearenv',
      '--dev',
      '/dev',
      '--tmpfs',
      '/work',
      '--chdir',
      '/work',
      '--ro-bind',
      hostPath,
      '/host/host.mjs',
      '--ro-bind',
      '$packageDir/package.json',
      '/plugin/package.json',
      '--ro-bind',
      '$packageDir/opencode.mjs',
      '/plugin/opencode.mjs',
      '--ro-bind',
      '$packageDir/index.mjs',
      '/plugin/index.mjs',
      '--ro-bind',
      runtimePath,
      '/runtime/node',
      '--ro-bind',
      '/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2',
      '/lib64/ld-linux-x86-64.so.2',
      '--ro-bind',
      '/usr/lib/x86_64-linux-gnu/libc.so.6',
      '/lib/x86_64-linux-gnu/libc.so.6',
      '/runtime/node',
      '--permission',
      '--allow-fs-read=/host',
      '--allow-fs-read=/plugin',
      '/host/host.mjs',
      '/plugin',
      '0.2.108',
      'qoder-cn',
    ]);
    final mounts = <(String, String)>[];
    for (var index = 0; index < arguments.length - 2; index++) {
      if (arguments[index] == '--ro-bind') {
        mounts.add((arguments[index + 1], arguments[index + 2]));
      }
    }
    expect(mounts, [
      (hostPath, '/host/host.mjs'),
      ('$packageDir/package.json', '/plugin/package.json'),
      ('$packageDir/opencode.mjs', '/plugin/opencode.mjs'),
      ('$packageDir/index.mjs', '/plugin/index.mjs'),
      (runtimePath, '/runtime/node'),
      (
        '/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2',
        '/lib64/ld-linux-x86-64.so.2',
      ),
      (
        '/usr/lib/x86_64-linux-gnu/libc.so.6',
        '/lib/x86_64-linux-gnu/libc.so.6',
      ),
    ]);
    const sensitive = [
      '/proc',
      '/sys',
      '/dev/shm',
      '/home',
      '/root',
      '/tmp',
      '/var/tmp',
      '/run',
      '/etc',
      '/usr',
      '/opt',
    ];
    for (final mount in mounts) {
      for (final path in sensitive) {
        expect(mount.$2, isNot(path), reason: 'mounted $path');
        expect(
          mount.$2,
          isNot(startsWith('$path/')),
          reason: 'mounted under $path',
        );
      }
    }
    for (final forbidden in [
      '--share-net',
      '--proc',
      '--bind',
      '--dev-bind',
      '--dir',
      '--allow-fs-write',
      '--allow-fs-write=/plugin',
      '--allow-child-process',
      '--allow-addons',
      '--allow-worker',
      '--setenv',
      '/home',
      '/root',
      '/tmp',
      '/proc',
      '/etc',
    ]) {
      expect(arguments, isNot(contains(forbidden)), reason: forbidden);
    }
    expect(arguments.where((value) => value == packageDir), isEmpty);
    expect(arguments.where((value) => value == '/'), isEmpty);
    expect(
      arguments.where((value) => value == '--ro-bind').length,
      5 + systemBinds.length,
    );

    final qoder = buildLinuxPluginSandboxArguments(
      hostPath: hostPath,
      packageDir: packageDir,
      runtimePath: runtimePath,
      version: '1.2.3',
      site: 'qoder',
      systemBinds: systemBinds,
    );
    expect(qoder.sublist(qoder.length - 2), ['1.2.3', 'qoder']);
  });

  test('runs Node inside a real offline bubblewrap sandbox', () async {
    final nodePath = Platform.environment['BAOCODE_TEST_NODE']!;
    final bwrapPath = Platform.environment['BAOCODE_TEST_BWRAP']!;
    final sandbox = LinuxPluginSandbox.forTesting(bwrapPath);
    final root = await Directory.systemTemp.createTemp(
      'baocode-linux-sandbox-real-',
    );
    ServerSocket? server;
    StreamSubscription<Socket>? subscription;
    Process? process;
    try {
      final hostDir = Directory(p.join(root.path, 'host'));
      hostDir.createSync();
      final hostFile = File(p.join(hostDir.path, 'host.mjs'));
      final packageDir = Directory(p.join(root.path, 'package'));
      packageDir.createSync();
      File(p.join(packageDir.path, 'package.json')).writeAsStringSync(
        '{"name":"sandbox-fixture","version":"0.0.0",'
        '"marker":"pkg-json-marker"}\n',
      );
      File(p.join(packageDir.path, 'opencode.mjs'))
          .writeAsStringSync('export const marker = "opencode-marker";\n');
      File(p.join(packageDir.path, 'index.mjs'))
          .writeAsStringSync('export const marker = "index-marker";\n');
      File(p.join(packageDir.path, 'secret.txt'))
          .writeAsStringSync('EXTRA_PACKAGE_SECRET\n');
      final markerDir = Directory(p.join(root.path, 'secret'));
      markerDir.createSync();
      final marker = File(p.join(markerDir.path, 'marker.txt'));
      marker.writeAsStringSync('HOST_MARKER_SECRET\n');

      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      var accepted = 0;
      subscription = server.listen((socket) {
        accepted++;
        socket.destroy();
      });
      final probe = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
        timeout: const Duration(seconds: 2),
      );
      probe.destroy();
      for (var i = 0; i < 100 && accepted == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        accepted,
        1,
        reason: 'Parent loopback probe did not reach the listener',
      );
      accepted = 0;
      hostFile.writeAsStringSync(
        _realHostTemplate
            .replaceAll('__MARKER__', jsonEncode(marker.path))
            .replaceAll('__PORT__', '${server.port}'),
      );

      process = await sandbox.start(
        runtime: _runtime(nodePath),
        hostPath: hostFile.path,
        packageDir: packageDir.path,
        version: '0.2.108',
        site: 'qoder-cn',
      );
      try {
        await process.stdin.close();
      } on Object {
        // The process may already have exited.
      }
      final stdoutText = process.stdout.transform(utf8.decoder).join();
      final stderrText = process.stderr.transform(utf8.decoder).join();
      final int exitCode;
      try {
        exitCode = await process.exitCode.timeout(const Duration(seconds: 20));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        rethrow;
      }
      final stdout = await stdoutText;
      final stderr = await stderrText;
      expect(exitCode, 0, reason: 'stdout: $stdout\nstderr: $stderr');

      final lines = const LineSplitter()
          .convert(stdout)
          .where((line) => line.trim().isNotEmpty)
          .toList();
      expect(lines, isNotEmpty, reason: 'stderr: $stderr');
      final result = jsonDecode(lines.last) as Map<String, dynamic>;
      final reason = 'stdout: $stdout\nstderr: $stderr';

      expect(result['argv'], [
        '/plugin',
        '0.2.108',
        'qoder-cn',
      ], reason: reason);
      expect(result['execPath'], '/runtime/node', reason: reason);
      expect(result['cwd'], '/work', reason: reason);
      expect(result['envKeys'], ['PWD'], reason: reason);
      expect(result['envPwd'], '/work', reason: reason);

      final readable = result['readable'] as Map<String, dynamic>;
      expect(
        readable['packageJson'],
        contains('pkg-json-marker'),
        reason: reason,
      );
      expect(readable['opencode'], contains('opencode-marker'), reason: reason);
      expect(readable['index'], contains('index-marker'), reason: reason);
      expect(readable['pluginEntries'], [
        'index.mjs',
        'opencode.mjs',
        'package.json',
      ], reason: reason);
      expect(readable['hostEntries'], ['host.mjs'], reason: reason);

      final checks = result['checks'] as Map<String, dynamic>;
      expect(checks['hostReadable'], isTrue, reason: reason);
      expect(checks['loopbackBlocked'], isTrue, reason: reason);
      expect(checks['noExternalInterfaces'], isTrue, reason: reason);
      expect(result['externalInterfaces'], isEmpty, reason: reason);

      final network = result['network'] as Map<String, dynamic>;
      final loopbackCode = network['loopbackBlocked'];
      expect(
        loopbackCode,
        allOf(isA<String>(), isNot('TIMEOUT'), isNot('CONNECTED')),
        reason: 'loopback code: $reason',
      );

      final denied = result['denied'] as Map<String, dynamic>;
      for (final name in [
        'writeWork',
        'writePlugin',
        'childProcess',
        'readMarker',
        'readEtcPasswd',
        'readPluginExtra',
        'readProc',
      ]) {
        expect(denied[name], isTrue, reason: '$name failed: $reason');
      }

      final permissions = result['permissions'] as Map<String, dynamic>;
      expect(permissions['fsWrite'], isFalse, reason: reason);
      expect(permissions['child'], isFalse, reason: reason);
      expect(permissions['addon'], isFalse, reason: reason);
      expect(accepted, 0, reason: 'Sandbox reached parent loopback server');
    } finally {
      if (process != null) {
        try {
          process.kill(ProcessSignal.sigkill);
        } on Object {
          // Already exited.
        }
      }
      await subscription?.cancel();
      await server?.close();
      try {
        await root.delete(recursive: true);
      } on FileSystemException {
        // Best effort cleanup of our own temporary fixture.
      }
    }
  }, skip: _realSandboxSkip());
}

String? _realSandboxSkip() {
  if (!Platform.isLinux) return 'Linux-only sandbox';
  final node = Platform.environment['BAOCODE_TEST_NODE'];
  final bwrap = Platform.environment['BAOCODE_TEST_BWRAP'];
  if (!_usableTestPath(node) || !_usableTestPath(bwrap)) {
    return 'Set absolute BAOCODE_TEST_NODE and BAOCODE_TEST_BWRAP to run';
  }
  return null;
}

bool _usableTestPath(String? value) =>
    value != null &&
    p.posix.isAbsolute(value) &&
    FileSystemEntity.isFileSync(value);

const _realHostTemplate = r'''
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';

const markerPath = __MARKER__;
const loopbackPort = __PORT__;

const result = {
  argv: process.argv.slice(2),
  execPath: process.execPath,
  cwd: process.cwd(),
  envKeys: Object.keys(process.env).sort(),
  envPwd: process.env.PWD || null,
  readable: {},
  denied: {},
  permissions: {
    fsRead: process.permission ? process.permission.has('fs.read') : null,
    fsWrite: process.permission ? process.permission.has('fs.write') : null,
    child: process.permission ? process.permission.has('child') : null,
    addon: process.permission ? process.permission.has('addon') : null,
  },
  checks: {},
  network: {},
  errors: [],
};

const externalInterfaces = [];
for (const entries of Object.values(os.networkInterfaces())) {
  for (const entry of entries || []) {
    if (!entry.internal) externalInterfaces.push(entry.address);
  }
}
result.externalInterfaces = externalInterfaces;
result.checks.noExternalInterfaces = externalInterfaces.length === 0;

let spawnSync = null;
try {
  ({ spawnSync } = await import('node:child_process'));
} catch (error) {
  result.errors.push('child_process import: ' + String(error));
}

function expectDenied(name, fn) {
  try {
    fn();
    result.denied[name] = false;
  } catch (error) {
    result.denied[name] = true;
    result.denied[name + 'Code'] = String(error && (error.code || error.message));
  }
}

function loopbackBlocked() {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (blocked, code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      result.checks.loopbackBlocked = blocked;
      result.network.loopbackBlocked = code;
      resolve();
    };
    const timer = setTimeout(() => finish(false, 'TIMEOUT'), 2000);
    try {
      const socket = net.connect({ host: '127.0.0.1', port: loopbackPort });
      socket.setTimeout(1500);
      socket.once('connect', () => {
        socket.destroy();
        finish(false, 'CONNECTED');
      });
      socket.once('error', (error) =>
        finish(true, String(error && (error.code || error.message))),
      );
      socket.once('timeout', () => {
        socket.destroy();
        finish(false, 'TIMEOUT');
      });
    } catch (error) {
      finish(true, String(error && (error.code || error.message)));
    }
  });
}

try {
  result.readable.packageJson = fs.readFileSync('/plugin/package.json', 'utf8');
  result.readable.opencode = fs.readFileSync('/plugin/opencode.mjs', 'utf8');
  result.readable.index = fs.readFileSync('/plugin/index.mjs', 'utf8');
  result.readable.pluginEntries = fs.readdirSync('/plugin').sort();
  result.readable.hostEntries = fs.readdirSync('/host').sort();
  result.checks.hostReadable = fs.readFileSync('/host/host.mjs', 'utf8').length > 0;
} catch (error) {
  result.errors.push('read fixture: ' + String(error));
}

expectDenied('writeWork', () => fs.writeFileSync('/work/out.txt', 'x'));
expectDenied('writePlugin', () => fs.writeFileSync('/plugin/out.txt', 'x'));
expectDenied('childProcess', () => {
  if (spawnSync === null) throw new Error('child_process unavailable');
  spawnSync('/runtime/node', ['--version']);
});
expectDenied('readMarker', () => fs.readFileSync(markerPath, 'utf8'));
expectDenied('readEtcPasswd', () => fs.readFileSync('/etc/passwd', 'utf8'));
expectDenied('readPluginExtra', () => fs.readFileSync('/plugin/secret.txt', 'utf8'));
expectDenied('readProc', () => fs.readFileSync('/proc/self/status', 'utf8'));

await loopbackBlocked();

process.stdout.write(JSON.stringify(result) + '\n');
''';
