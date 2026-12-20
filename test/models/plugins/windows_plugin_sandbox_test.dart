import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/windows_plugin_sandbox.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final _windowsOnly = Platform.isWindows ? null : 'Windows-only sandbox';

ModelPluginProcessSpec _spec({
  String nodeExecutable = r'C:\baocode-test\node.exe',
  String hostScriptPath = r'C:\baocode-test\host.mjs',
  String packageDirectory = r'C:\baocode-test\package',
  String packageVersion = '0.2.108',
  ModelPluginSite site = ModelPluginSite.qoderCn,
  String workingDirectory = r'C:\baocode-test\work',
}) => ModelPluginProcessSpec(
  nodeExecutable: nodeExecutable,
  hostScriptPath: hostScriptPath,
  packageDirectory: packageDirectory,
  packageVersion: packageVersion,
  site: site,
  workingDirectory: workingDirectory,
  environment: const <String, String>{},
  maxFrameBytes: modelPluginDefaultMaxFrameBytes,
  arguments: const <String>[],
);

class _Fixture {
  _Fixture(
    this.root,
    this.host,
    this.packageDir,
    this.runtime,
    this.helper,
    this.work,
  );

  final Directory root;
  final File host;
  final Directory packageDir;
  final File runtime;
  final File helper;
  final Directory work;

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp(
      'baocode-windows-sandbox-test-',
    );
    final hostDir = Directory(p.join(root.path, 'host'))..createSync();
    final host = File(p.join(hostDir.path, 'host.mjs'));
    host.writeAsStringSync('// test host\n');
    final packageDir = Directory(p.join(root.path, 'package'))..createSync();
    File(p.join(packageDir.path, 'package.json'))
        .writeAsStringSync('{"name":"fixture","version":"0.0.0"}\n');
    File(p.join(packageDir.path, 'opencode.mjs'))
        .writeAsStringSync('export const entry = "opencode";\n');
    File(p.join(packageDir.path, 'index.mjs'))
        .writeAsStringSync('export const entry = "index";\n');
    File(p.join(packageDir.path, 'LICENSE-CLIProxyAPI'))
        .writeAsStringSync('license\n');
    final runtime = File(p.join(root.path, 'node.exe'));
    runtime.writeAsBytesSync(const [1, 2, 3, 4]);
    final helper = File(p.join(root.path, 'baocode-plugin-sandbox.exe'));
    helper.writeAsBytesSync(const [0]);
    final work = Directory(p.join(root.path, 'work'))..createSync();
    return _Fixture(root, host, packageDir, runtime, helper, work);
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

WindowsPluginSandbox _sandbox(_Fixture fixture, {String? helperPath}) =>
    WindowsPluginSandbox.forTesting(helperPath ?? fixture.helper.path);

Future<WindowsPluginSandboxException> _startFails(
  _Fixture fixture,
  WindowsPluginSandbox sandbox, {
  String? hostPath,
  String? packageDir,
  String? runtime,
  String? workingDirectory,
  String version = '0.2.108',
  String site = 'qoder',
}) async {
  try {
    final process = await sandbox.launch(
      _spec(
        nodeExecutable: runtime ?? fixture.runtime.path,
        hostScriptPath: hostPath ?? fixture.host.path,
        packageDirectory: packageDir ?? fixture.packageDir.path,
        packageVersion: version,
        site: site == 'qoder' ? ModelPluginSite.qoder : ModelPluginSite.qoderCn,
        workingDirectory: workingDirectory ?? fixture.work.path,
      ),
    );
    process.kill();
    fail('Expected WindowsPluginSandboxException but a process started.');
  } on WindowsPluginSandboxException catch (error) {
    return error;
  }
}

void main() {
  test('builds the fixed five helper arguments in order', () {
    final arguments = buildWindowsPluginSandboxArguments(
      runtimePath: r'C:\node\node.exe',
      hostPath: r'C:\app\host.mjs',
      packageDir: 'C:\\packages\\qoder\\0.2.108\\',
      version: '0.2.108',
      site: 'qoder-cn',
    );
    expect(arguments, [
      r'C:\node\node.exe',
      r'C:\app\host.mjs',
      r'C:\packages\qoder\0.2.108',
      '0.2.108',
      'qoder-cn',
    ]);

    final normalized = buildWindowsPluginSandboxArguments(
      runtimePath: 'C:/node/node.exe',
      hostPath: 'C:/app/host.mjs',
      packageDir: 'C:/packages/qoder/1.2.3',
      version: '1.2.3',
      site: 'qoder',
    );
    expect(normalized, [
      r'C:\node\node.exe',
      r'C:\app\host.mjs',
      r'C:\packages\qoder\1.2.3',
      '1.2.3',
      'qoder',
    ]);
  });

  test('rejects unsupported sites and non-plain versions', () {
    for (final site in [
      '',
      'other',
      'Qoder',
      'qoder-cn ',
      'qoder\n',
      'qoder-cn\u0000',
      '--site',
    ]) {
      expect(
        () => buildWindowsPluginSandboxArguments(
          runtimePath: r'C:\node\node.exe',
          hostPath: r'C:\app\host.mjs',
          packageDir: r'C:\packages\qoder\0.2.108',
          version: '0.2.108',
          site: site,
        ),
        throwsA(
          isA<WindowsPluginSandboxException>().having(
            (error) => error.message,
            'message',
            contains('site'),
          ),
        ),
        reason: site,
      );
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
      expect(
        () => buildWindowsPluginSandboxArguments(
          runtimePath: r'C:\node\node.exe',
          hostPath: r'C:\app\host.mjs',
          packageDir: r'C:\packages\qoder\0.2.108',
          version: version,
          site: 'qoder',
        ),
        throwsA(
          isA<WindowsPluginSandboxException>().having(
            (error) => error.message,
            'message',
            contains('version'),
          ),
        ),
        reason: version,
      );
    }
  });

  test('rejects relative, UNC, device, stream and traversal paths', () {
    void expectRejected(String label, String path, String messagePart) {
      expect(
        () => buildWindowsPluginSandboxArguments(
          runtimePath: label == 'runtime' ? path : r'C:\node\node.exe',
          hostPath: label == 'host' ? path : r'C:\app\host.mjs',
          packageDir: label == 'package' ? path : r'C:\packages\qoder\0.2.108',
          version: '0.2.108',
          site: 'qoder',
        ),
        throwsA(
          isA<WindowsPluginSandboxException>().having(
            (error) => error.message,
            'message',
            allOf(contains(label), contains(messagePart)),
          ),
        ),
        reason: path,
      );
    }

    expectRejected('runtime', 'node.exe', 'absolute');
    expectRejected('host', r'\\server\share\host.mjs', 'absolute');
    expectRejected('package', r'\\?\C:\package', 'absolute');
    expectRejected('runtime', r'\\.\pipe\node.exe', 'absolute');
    expectRejected('host', r'C:host.mjs', 'absolute');
    expectRejected('package', 'C:\\', 'drive root');
    expectRejected('runtime', 'C:\\node\\node.exe\n', 'control');
    expectRejected('host', 'C:\\app\\host.mjs\u0000', 'control');
    expectRejected('package', r'C:\packages\qoder:stream', 'not allowed');
    expectRejected('runtime', r'C:\node\..\node.exe', 'relative');
    expectRejected('host', r'C:\app\.\host.mjs', 'relative');
    expectRejected('package', r'C:\packages\\qoder', 'empty');
    expectRejected('runtime', r'C:\node?\node.exe', 'not allowed');
    expectRejected('host', r'C:\app|name\host.mjs', 'not allowed');
    expectRejected('runtime', r'C:\node.\node.exe', 'dot or space');
    expectRejected('host', r'C:\app \host.mjs', 'dot or space');
    expectRejected('package', r'C:\packages\qoder..\0.2.108', 'dot or space');
    expectRejected('runtime', r'C:\node\CON\node.exe', 'reserved');
    expectRejected('host', r'C:\app\com1.txt\host.mjs', 'reserved');
  });

  test('places the helper beside the installed application executable', () {
    expect(
      windowsPluginSandboxHelperPath(r'C:\Program Files\BaoCode\baocode.exe'),
      r'C:\Program Files\BaoCode\baocode-plugin-sandbox.exe',
    );
  });

  test('refuses to launch when Windows isolation is unavailable', () async {
    final sandbox = WindowsPluginSandbox();
    try {
      await sandbox.launch(_spec());
      fail('Expected WindowsPluginSandboxException.');
    } on WindowsPluginSandboxException catch (error) {
      expect(error.message, contains('only available on Windows'));
    }
  }, skip: Platform.isWindows ? 'Non-Windows host' : null);

  test('rejects an unavailable, misnamed or non-regular helper', () async {
    await _withFixture((fixture) async {
      var error = await _startFails(
        fixture,
        _sandbox(
          fixture,
          helperPath: p.join(
            fixture.root.path,
            'missing',
            'baocode-plugin-sandbox.exe',
          ),
        ),
      );
      expect(error.message, contains('helper'));
      expect(error.message, contains('not found'));

      final helperDir = Directory(p.join(fixture.root.path, 'helper-dir'))
        ..createSync();
      final wrongName = File(p.join(helperDir.path, 'other.exe'))
        ..writeAsBytesSync(const [0]);
      error = await _startFails(
        fixture,
        _sandbox(fixture, helperPath: wrongName.path),
      );
      expect(error.message, contains('must be named'));

      final directoryHelper = Directory(
        p.join(helperDir.path, 'baocode-plugin-sandbox.exe'),
      )..createSync();
      error = await _startFails(
        fixture,
        _sandbox(fixture, helperPath: directoryHelper.path),
      );
      expect(error.message, contains('not a regular file'));

      error = await _startFails(
        fixture,
        _sandbox(fixture, helperPath: 'baocode-plugin-sandbox.exe'),
      );
      expect(error.message, contains('Helper path'));
      expect(error.message, contains('absolute'));
    });
  }, skip: _windowsOnly);

  test(
    'rejects invalid inputs, missing files and mismatched runtimes',
    () async {
      await _withFixture((fixture) async {
        final sandbox = _sandbox(fixture);
        var error = await _startFails(
          fixture,
          sandbox,
          hostPath: p.join(fixture.root.path, 'missing.mjs'),
        );
        expect(error.message, contains('Host script'));
        expect(error.message, contains('does not exist'));

        error = await _startFails(
          fixture,
          sandbox,
          hostPath: fixture.packageDir.path,
        );
        expect(error.message, contains('Host script'));
        expect(error.message, contains('regular file'));

        error = await _startFails(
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

        error = await _startFails(
          fixture,
          sandbox,
          workingDirectory: p.join(fixture.root.path, 'missing-work'),
        );
        expect(error.message, contains('workingDirectory'));
        expect(error.message, contains('does not exist'));

        error = await _startFails(
          fixture,
          sandbox,
          runtime: p.join(fixture.root.path, 'missing-node.exe'),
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

        final index = File(p.join(fixture.packageDir.path, 'index.mjs'));
        final indexBytes = index.readAsBytesSync();
        index.deleteSync();
        error = await _startFails(fixture, sandbox);
        expect(error.message, contains('index.mjs'));
        expect(error.message, contains('does not exist'));
        index.writeAsBytesSync(indexBytes);

        final manifest = File(p.join(fixture.packageDir.path, 'package.json'));
        final manifestBytes = manifest.readAsBytesSync();
        manifest.deleteSync();
        Directory(manifest.path).createSync();
        error = await _startFails(fixture, sandbox);
        expect(error.message, contains('package.json'));
        expect(error.message, contains('regular file'));
        Directory(manifest.path).deleteSync();
        manifest.writeAsBytesSync(manifestBytes);

        error = await _startFails(fixture, sandbox);
        expect(error.message, contains('SHA-256'));
        expect(error.message, contains('windows-'));

        error = await _startFails(fixture, sandbox, version: 'not-a-version');
        expect(error.message, contains('version'));
        error = await _startFails(fixture, sandbox, site: 'other');
        expect(error.message, contains('site'));
      });
    },
    skip: _windowsOnly,
  );

  test(
    'rejects linked host scripts or package files when links are available',
    () async {
      await _withFixture((fixture) async {
        final hostLink = p.join(fixture.root.path, 'host-link.mjs');
        try {
          Link(hostLink).createSync(fixture.host.path);
        } on FileSystemException {
          return;
        }
        final error = await _startFails(
          fixture,
          _sandbox(fixture),
          hostPath: hostLink,
        );
        expect(error.message, contains('Host script'));
        expect(error.message, contains('symbolic link'));
      });
    },
    skip: _windowsOnly,
  );
}
