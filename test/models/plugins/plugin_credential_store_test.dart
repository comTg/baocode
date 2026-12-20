import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/models/plugins/plugin_credential_store.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _maxBytes = 64 * 1024;
const _maxStoredBytes = _maxBytes + 16 * 1024;
const _errInvalidId = 'Plugin credential id is invalid';
const _errInvalidValue = 'Plugin credential value is invalid';
const _errUnsupported =
    'Plugin credential storage is not supported on this platform';
const _errUnavailable = 'Plugin credential storage is unavailable';
const _errRead = 'Plugin credential could not be read';
const _errWrite = 'Plugin credential could not be saved';
const _errDelete = 'Plugin credential could not be deleted';

Uint8List _xor(List<int> data) =>
    Uint8List.fromList([for (final byte in data) byte ^ 0x5A]);

bool _containsBytes(List<int> haystack, List<int> needle) {
  if (needle.isEmpty) return true;
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var matches = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}

class _FakeCipher {
  int protects = 0;
  int unprotects = 0;
  Object? protectError;
  Object? unprotectError;
  Uint8List? protectResult;
  Uint8List Function(Uint8List data)? unprotectResult;

  Uint8List protect(Uint8List data) {
    protects++;
    final error = protectError;
    if (error != null) throw error;
    return protectResult ?? _xor(data);
  }

  Uint8List unprotect(Uint8List data) {
    unprotects++;
    final error = unprotectError;
    if (error != null) throw error;
    final custom = unprotectResult;
    if (custom != null) return custom(data);
    return _xor(data);
  }
}

class _Call {
  _Call(this.executable, this.arguments, this.environment, this.input);

  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final List<int>? input;
}

typedef _ToolHandler = Future<PluginCredentialCommandResult> Function(
  _Call call,
);

class _FakeSecretTool {
  final List<_Call> calls = [];
  final Map<String, List<int>> secrets = {};
  _ToolHandler? handler;

  Future<PluginCredentialCommandResult> call(
    String executable,
    List<String> arguments, {
    required Map<String, String> environment,
    required List<int>? input,
  }) {
    final recorded = _Call(
      executable,
      List.unmodifiable(arguments),
      Map.unmodifiable(environment),
      input == null ? null : List.unmodifiable(input),
    );
    calls.add(recorded);
    final custom = handler;
    if (custom != null) return custom(recorded);
    final command = arguments.isEmpty ? '' : arguments.first;
    switch (command) {
      case 'store':
        final site = _attribute(arguments, 'site');
        if (site == null || input == null) {
          return Future.value(const PluginCredentialCommandResult(exitCode: 2));
        }
        secrets[site] = List<int>.from(input);
        return Future.value(const PluginCredentialCommandResult(exitCode: 0));
      case 'lookup':
        final site = _attribute(arguments, 'site');
        final value = site == null ? null : secrets[site];
        if (value == null) {
          return Future.value(const PluginCredentialCommandResult(exitCode: 1));
        }
        return Future.value(
          PluginCredentialCommandResult(exitCode: 0, stdout: [...value]),
        );
      case 'clear':
        final site = _attribute(arguments, 'site');
        if (site != null) secrets.remove(site);
        return Future.value(const PluginCredentialCommandResult(exitCode: 0));
    }
    return Future.value(const PluginCredentialCommandResult(exitCode: 2));
  }

  static String? _attribute(List<String> arguments, String key) {
    for (var i = 0; i + 1 < arguments.length; i++) {
      if (arguments[i] == key) return arguments[i + 1];
    }
    return null;
  }
}

SecretStore _windowsStore(String root, _FakeCipher cipher) =>
    createPluginCredentialStore(
      target: PluginCredentialTarget.windows,
      rootDirectory: root,
      protect: cipher.protect,
      unprotect: cipher.unprotect,
    );

SecretStore _linuxStore(
  _FakeSecretTool fake, {
  Map<String, String>? environment,
  Duration? timeout,
}) => createPluginCredentialStore(
  target: PluginCredentialTarget.linux,
  runCommand: fake.call,
  environment: environment ?? const {},
  commandTimeout: timeout,
);

String _credentialsDir(String root) =>
    p.join(root, 'model-plugins', 'credentials');

String _credentialFile(String root, String id) =>
    p.join(_credentialsDir(root), '$id.dpapi');

Future<SecretStoreException> _captureError<T>(
  Future<T> Function() action,
) async {
  try {
    await action();
  } on SecretStoreException catch (error) {
    return error;
  }
  throw StateError('Expected SecretStoreException');
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'baocode-plugin-credential-test-',
    );
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup of this test's temporary folder.
    }
  });

  group('Windows DPAPI credential store', () {
    test('round-trips opaque UTF-8 without writing plaintext', () async {
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      expect(await store.read('qoder'), isNull);

      const secret = 'opaque-value-✓-line-two';
      await store.write('qoder', secret);
      expect(await store.read('qoder'), secret);
      expect(await store.read('qoder-cn'), isNull);
      expect(cipher.protects, 1);
      expect(cipher.unprotects, 1);

      final file = File(_credentialFile(root.path, 'qoder'));
      expect(file.existsSync(), isTrue);
      final stored = file.readAsBytesSync();
      expect(stored, _xor(utf8.encode(secret)));
      expect(_containsBytes(stored, utf8.encode(secret)), isFalse);
      expect(_containsBytes(stored, utf8.encode('opaque-value')), isFalse);
      expect(
        Directory(_credentialsDir(root.path))
            .listSync()
            .map((entry) => p.basename(entry.path)),
        ['qoder.dpapi'],
      );
      expect(Directory(p.join(root.path, 'secrets')).existsSync(), isFalse);
    });

    test('isolates sites and rejects ids outside the namespace', () async {
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      await store.write('qoder', 'value-qoder');
      await store.write('qoder-cn', 'value-cn');
      expect(await store.read('qoder'), 'value-qoder');
      expect(await store.read('qoder-cn'), 'value-cn');
      await store.delete('qoder');
      expect(await store.read('qoder'), isNull);
      expect(await store.read('qoder-cn'), 'value-cn');

      final protects = cipher.protects;
      for (final id in [
        '',
        'QODER',
        'qoder-2',
        '../qoder',
        'qoder/qoder-cn',
        'secrets/qoder',
      ]) {
        expect(
          (await _captureError(() => store.read(id))).message,
          _errInvalidId,
        );
        expect(
          (await _captureError(() => store.write(id, 'value'))).message,
          _errInvalidId,
        );
        expect(
          (await _captureError(() => store.delete(id))).message,
          _errInvalidId,
        );
      }
      expect(cipher.protects, protects);
      expect(File(_credentialFile(root.path, 'qoder-cn')).existsSync(), isTrue);
      expect(Directory(_credentialsDir(root.path)).listSync().length, 1);
    });

    test('accepts UTF-8 values up to 64 KiB and rejects others', () async {
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      for (final invalid in [
        '',
        '\uD800',
        'line-one\nline-two',
        'line-one\rline-two',
        'value\x00nul',
        'a' * (_maxBytes + 1),
        'é' * ((_maxBytes ~/ 2) + 1),
      ]) {
        expect(
          (await _captureError(() => store.write('qoder', invalid))).message,
          _errInvalidValue,
        );
      }
      expect(cipher.protects, 0);

      final max = 'a' * _maxBytes;
      await store.write('qoder', max);
      expect(await store.read('qoder'), max);

      final multibyte = 'é' * (_maxBytes ~/ 2);
      await store.write('qoder-cn', multibyte);
      expect(await store.read('qoder-cn'), multibyte);

      expect(
        (await _captureError(
          () => store.write('qoder-cn', 'a' * (_maxBytes + 1)),
        )).message,
        _errInvalidValue,
      );
      expect(await store.read('qoder-cn'), multibyte);
    });

    test('reports damage and oversized files with redacted errors', () async {
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      final dir = Directory(_credentialsDir(root.path))
        ..createSync(recursive: true);
      final file = File(p.join(dir.path, 'qoder.dpapi'))
        ..writeAsBytesSync([1, 2, 3]);

      cipher.unprotectError = Exception(
        'decrypt failed at /very/secret/path token=abc',
      );
      final failed = await _captureError(() => store.read('qoder'));
      expect(failed.message, _errRead);
      expect(failed.toString(), isNot(contains('/very/secret/path')));
      expect(failed.toString(), isNot(contains('token=abc')));

      cipher.unprotectError = null;
      for (final plaintext in <Uint8List>[
        Uint8List(0),
        Uint8List(_maxBytes + 1),
        Uint8List.fromList([0xFF, 0xFE]),
        Uint8List.fromList(utf8.encode('value\n')),
        Uint8List.fromList(utf8.encode('value\x00')),
      ]) {
        cipher.unprotectResult = (_) => plaintext;
        expect(
          (await _captureError(() => store.read('qoder'))).message,
          _errRead,
        );
      }
      cipher.unprotectResult = null;

      file.writeAsBytesSync(const []);
      expect(
        (await _captureError(() => store.read('qoder'))).message,
        _errRead,
      );

      file.writeAsBytesSync(Uint8List(_maxStoredBytes + 1));
      final unprotects = cipher.unprotects;
      expect(
        (await _captureError(() => store.read('qoder'))).message,
        _errRead,
      );
      expect(cipher.unprotects, unprotects);
    });

    test('keeps the previous value when an overwrite fails', () async {
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      await store.write('qoder', 'previous-value');

      cipher.protectError = Exception(
        'protect failed at C:/secret/path token=abc',
      );
      final failed = await _captureError(
        () => store.write('qoder', 'next-value'),
      );
      expect(failed.message, _errWrite);
      expect(failed.toString(), isNot(contains('C:/secret/path')));
      expect(failed.toString(), isNot(contains('token=abc')));
      expect(await store.read('qoder'), 'previous-value');

      cipher.protectError = null;
      cipher.protectResult = Uint8List(_maxStoredBytes + 1);
      expect(
        (await _captureError(() => store.write('qoder', 'next-value'))).message,
        _errWrite,
      );
      expect(await store.read('qoder'), 'previous-value');
      expect(
        Directory(_credentialsDir(root.path))
            .listSync()
            .map((entry) => p.basename(entry.path)),
        ['qoder.dpapi'],
      );
    });

    test('deletes idempotently and reports other failures', () async {
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      await store.delete('qoder');
      await store.write('qoder', 'value');
      await store.delete('qoder');
      expect(await store.read('qoder'), isNull);
      await store.delete('qoder');

      final blocked = Directory(_credentialFile(root.path, 'qoder'))
        ..createSync();
      final failed = await _captureError(() => store.delete('qoder'));
      expect(failed.message, _errDelete);
      expect(blocked.existsSync(), isTrue);
      expect(
        (await _captureError(() => store.read('qoder'))).message,
        _errRead,
      );
      expect(
        (await _captureError(() => store.write('qoder', 'value'))).message,
        _errWrite,
      );
    });

    test('refuses symbolic links in the private path', () async {
      if (Platform.isWindows) return;
      final cipher = _FakeCipher();
      final store = _windowsStore(root.path, cipher);
      final dir = Directory(_credentialsDir(root.path))
        ..createSync(recursive: true);
      final outside = File(p.join(root.path, 'outside.bin'))
        ..writeAsBytesSync(_xor(utf8.encode('outside-value')));

      final link = Link(p.join(dir.path, 'qoder.dpapi'));
      try {
        link.createSync(outside.path);
      } on FileSystemException {
        return;
      }
      expect(
        (await _captureError(() => store.read('qoder'))).message,
        _errRead,
      );
      expect(
        (await _captureError(() => store.write('qoder', 'value'))).message,
        _errWrite,
      );
      expect(
        (await _captureError(() => store.delete('qoder'))).message,
        _errDelete,
      );
      expect(link.existsSync(), isTrue);
      expect(outside.readAsBytesSync(), _xor(utf8.encode('outside-value')));

      link.deleteSync();
      dir.deleteSync(recursive: true);
      Directory(p.join(root.path, 'model-plugins')).createSync(recursive: true);
      final outsideDir = Directory(p.join(root.path, 'outside-dir'))
        ..createSync();
      Link(_credentialsDir(root.path)).createSync(outsideDir.path);
      expect(
        (await _captureError(() => store.read('qoder'))).message,
        _errRead,
      );
      expect(
        (await _captureError(() => store.write('qoder', 'value'))).message,
        _errWrite,
      );
      expect(
        (await _captureError(() => store.delete('qoder'))).message,
        _errDelete,
      );
      expect(outsideDir.listSync(), isEmpty);
    });

    test('refuses symbolic links at the root and its ancestors', () async {
      if (Platform.isWindows) return;
      final cipher = _FakeCipher();
      final realRoot = Directory(p.join(root.path, 'real-root'))..createSync();
      final rootLink = Link(p.join(root.path, 'root-link'));
      try {
        rootLink.createSync(realRoot.path);
      } on FileSystemException {
        return;
      }
      final linkedRootStore = _windowsStore(rootLink.path, cipher);
      expect(
        (await _captureError(() => linkedRootStore.read('qoder'))).message,
        _errRead,
      );
      expect(
        (await _captureError(() => linkedRootStore.write('qoder', 'value')))
            .message,
        _errWrite,
      );
      expect(
        (await _captureError(() => linkedRootStore.delete('qoder'))).message,
        _errDelete,
      );
      expect(
        Directory(p.join(realRoot.path, 'model-plugins')).existsSync(),
        isFalse,
      );

      final realBase = Directory(p.join(realRoot.path, 'base'))..createSync();
      final ancestorLink = Link(p.join(root.path, 'ancestor-link'))
        ..createSync(realRoot.path);
      final nestedStore = _windowsStore(
        p.join(ancestorLink.path, 'base'),
        cipher,
      );
      expect(
        (await _captureError(() => nestedStore.read('qoder'))).message,
        _errRead,
      );
      expect(
        (await _captureError(() => nestedStore.write('qoder', 'value')))
            .message,
        _errWrite,
      );
      expect(
        (await _captureError(() => nestedStore.delete('qoder'))).message,
        _errDelete,
      );
      expect(realBase.listSync(), isEmpty);
    });
  });

  group('Linux secret-tool credential store', () {
    test('uses the fixed tool path, minimal environment and stdin', () async {
      final fake = _FakeSecretTool();
      final store = _linuxStore(
        fake,
        environment: const {
          'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/run/user/1000/bus',
          'XDG_RUNTIME_DIR': '/run/user/1000',
          'PATH': '/tmp/evil',
          'LD_PRELOAD': '/tmp/evil.so',
          'LD_LIBRARY_PATH': '/tmp/evil',
          'HOME': '/home/user',
          'TMPDIR': '/tmp',
          'LANG': 'C',
          'DBUS_SESSION_BUS_ADDRESS_EXTRA': 'unix:path=/evil',
        },
      );
      const secret = 'opaque-qoder-secret-✓';
      await store.write('qoder', secret);
      expect(fake.calls.length, 1);
      final storeCall = fake.calls.single;
      expect(storeCall.executable, '/usr/bin/secret-tool');
      expect(storeCall.arguments, [
        'store',
        '--label=BaoCode plugin credential: qoder',
        'service',
        'baocode-model-plugin-credential',
        'site',
        'qoder',
      ]);
      expect(storeCall.environment, {
        'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/run/user/1000/bus',
        'XDG_RUNTIME_DIR': '/run/user/1000',
      });
      expect(storeCall.input, utf8.encode(secret));
      expect(
        storeCall.arguments.any((argument) => argument.contains(secret)),
        isFalse,
      );

      expect(await store.read('qoder'), secret);
      expect(fake.calls.last.arguments, [
        'lookup',
        'service',
        'baocode-model-plugin-credential',
        'site',
        'qoder',
      ]);
      expect(fake.calls.last.input, isNull);

      await store.delete('qoder');
      expect(fake.calls.last.arguments, [
        'clear',
        'service',
        'baocode-model-plugin-credential',
        'site',
        'qoder',
      ]);
      expect(fake.calls.last.input, isNull);
      expect(await store.read('qoder'), isNull);
      for (final call in fake.calls) {
        expect(call.executable, '/usr/bin/secret-tool');
      }

      final filtered = _linuxStore(
        fake,
        environment: const {
          'DBUS_SESSION_BUS_ADDRESS': 'tcp:host=example.com',
          'XDG_RUNTIME_DIR': 'relative/runtime',
        },
      );
      expect(await filtered.read('qoder'), isNull);
      expect(fake.calls.last.environment, isEmpty);
    });

    test('forwards only a single local unix session bus address', () async {
      final fake = _FakeSecretTool();
      Future<Map<String, String>> environmentFor({
        String? bus,
        String? runtime,
      }) async {
        fake.calls.clear();
        final store = _linuxStore(
          fake,
          environment: {
            'DBUS_SESSION_BUS_ADDRESS': ?bus,
            'XDG_RUNTIME_DIR': ?runtime,
          },
        );
        expect(await store.read('qoder'), isNull);
        return fake.calls.single.environment;
      }

      expect(await environmentFor(bus: 'unix:path=/run/user/1000/bus'), {
        'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/run/user/1000/bus',
      });
      expect(
        await environmentFor(bus: 'unix:abstract=/tmp/dbus-1,guid=abc123'),
        {'DBUS_SESSION_BUS_ADDRESS': 'unix:abstract=/tmp/dbus-1,guid=abc123'},
      );
      for (final rejected in [
        'unix:path=/run/user/1000/bus;unix:path=/tmp/evil',
        'unix:path=/run/user/1000/bus;',
        'unix:path=/run/user/1000/bus,path=/tmp/evil',
        'unix:path=relative/bus',
        'unix:runtime=no',
        'tcp:host=localhost',
        'autolaunch:',
        'unix:',
        '',
      ]) {
        expect(await environmentFor(bus: rejected, runtime: '/run/user/1000'), {
          'XDG_RUNTIME_DIR': '/run/user/1000',
        });
      }
      expect(await environmentFor(runtime: '/run/user/1000'), {
        'XDG_RUNTIME_DIR': '/run/user/1000',
      });
      expect(await environmentFor(runtime: 'relative/runtime'), isEmpty);
    });

    test('isolates sites with fixed service and site attributes', () async {
      final fake = _FakeSecretTool();
      final store = _linuxStore(fake);
      await store.write('qoder', 'value-qoder');
      await store.write('qoder-cn', 'value-cn');
      expect(fake.calls[0].arguments.sublist(2), [
        'service',
        'baocode-model-plugin-credential',
        'site',
        'qoder',
      ]);
      expect(fake.calls[1].arguments.sublist(2), [
        'service',
        'baocode-model-plugin-credential',
        'site',
        'qoder-cn',
      ]);
      expect(await store.read('qoder'), 'value-qoder');
      expect(await store.read('qoder-cn'), 'value-cn');
      await store.delete('qoder');
      expect(await store.read('qoder'), isNull);
      expect(await store.read('qoder-cn'), 'value-cn');

      final count = fake.calls.length;
      for (final id in ['', 'QODER', 'qoder-2', '../qoder', 'qoder/qoder-cn']) {
        expect(
          (await _captureError(() => store.read(id))).message,
          _errInvalidId,
        );
        expect(
          (await _captureError(() => store.write(id, 'value'))).message,
          _errInvalidId,
        );
        expect(
          (await _captureError(() => store.delete(id))).message,
          _errInvalidId,
        );
      }
      expect(fake.calls.length, count);
      for (final call in fake.calls) {
        expect(
          call.arguments.contains('baocode-model-plugin-credential'),
          isTrue,
        );
        expect(call.arguments.contains('baocode'), isFalse);
      }
    });

    test('enforces value bounds before invoking secret-tool', () async {
      final fake = _FakeSecretTool();
      final store = _linuxStore(fake);
      for (final invalid in [
        '',
        '\uD800',
        'line-one\nline-two',
        'line-one\rline-two',
        'value\x00nul',
        'a' * (_maxBytes + 1),
        'é' * ((_maxBytes ~/ 2) + 1),
      ]) {
        expect(
          (await _captureError(() => store.write('qoder', invalid))).message,
          _errInvalidValue,
        );
      }
      expect(fake.calls, isEmpty);

      final max = 'a' * _maxBytes;
      await store.write('qoder', max);
      expect(await store.read('qoder'), max);
      final multibyte = 'é' * (_maxBytes ~/ 2);
      await store.write('qoder-cn', multibyte);
      expect(await store.read('qoder-cn'), multibyte);
    });

    test('maps a missing secret-tool to an unavailable error', () async {
      final fake = _FakeSecretTool();
      fake.handler = (call) async => throw ProcessException(
        call.executable,
        call.arguments,
        'missing /usr/bin/secret-tool token=abc',
        2,
      );
      final store = _linuxStore(fake);
      for (final action in <Future<Object?> Function()>[
        () => store.read('qoder'),
        () => store.write('qoder', 'token-value'),
        () => store.delete('qoder'),
      ]) {
        final error = await _captureError(action);
        expect(error.message, _errUnavailable);
        expect(error.toString(), isNot(contains('/usr/bin')));
        expect(error.toString(), isNot(contains('token')));
      }
    });

    test(
      'handles exit codes, empty output and bounds with fixed errors',
      () async {
        final fake = _FakeSecretTool();
        final store = _linuxStore(fake);

        fake.handler = (call) async => PluginCredentialCommandResult(
          exitCode: 1,
          stderr: utf8.encode('lookup failed: token=abc /run/user/secret'),
        );
        final readFailed = await _captureError(() => store.read('qoder'));
        expect(readFailed.message, _errRead);
        expect(readFailed.toString(), isNot(contains('token=abc')));
        expect(readFailed.toString(), isNot(contains('/run/user/secret')));

        fake.handler = (call) async =>
            const PluginCredentialCommandResult(exitCode: 2);
        expect(
          (await _captureError(() => store.read('qoder'))).message,
          _errRead,
        );

        fake.handler = (call) async =>
            const PluginCredentialCommandResult(exitCode: 0);
        expect(
          (await _captureError(() => store.read('qoder'))).message,
          _errRead,
        );

        fake.handler = (call) async => PluginCredentialCommandResult(
          exitCode: 0,
          stdout: Uint8List(_maxBytes + 2),
        );
        expect(
          (await _captureError(() => store.read('qoder'))).message,
          _errRead,
        );

        fake.handler = (call) async => PluginCredentialCommandResult(
          exitCode: 1,
          stderr: utf8.encode('store failed: token=abc'),
        );
        final writeFailed = await _captureError(
          () => store.write('qoder', 'value'),
        );
        expect(writeFailed.message, _errWrite);
        expect(writeFailed.toString(), isNot(contains('token=abc')));

        fake.handler = (call) async => PluginCredentialCommandResult(
          exitCode: 1,
          stderr: utf8.encode('clear failed: token=abc'),
        );
        final deleteFailed = await _captureError(() => store.delete('qoder'));
        expect(deleteFailed.message, _errDelete);
        expect(deleteFailed.toString(), isNot(contains('token=abc')));

        fake.handler = (call) async =>
            const PluginCredentialCommandResult(exitCode: 1);
        await store.delete('qoder');

        fake.handler = (call) async =>
            const PluginCredentialCommandResult(exitCode: 2);
        expect(
          (await _captureError(() => store.delete('qoder'))).message,
          _errDelete,
        );
      },
    );

    test('confirms absence before accepting a silent clear failure', () async {
      final fake = _FakeSecretTool();
      final store = _linuxStore(fake);
      fake.handler = (call) async =>
          const PluginCredentialCommandResult(exitCode: 1);
      await store.delete('qoder');
      expect(fake.calls.map((call) => call.arguments.first).toList(), [
        'clear',
        'lookup',
      ]);

      fake.calls.clear();
      fake.handler = (call) async {
        if (call.arguments.first == 'clear') {
          return const PluginCredentialCommandResult(exitCode: 1);
        }
        return PluginCredentialCommandResult(
          exitCode: 0,
          stdout: utf8.encode('still-present'),
        );
      };
      expect(
        (await _captureError(() => store.delete('qoder'))).message,
        _errDelete,
      );
      expect(fake.calls.map((call) => call.arguments.first).toList(), [
        'clear',
        'lookup',
      ]);

      fake.calls.clear();
      fake.handler = (call) async {
        if (call.arguments.first == 'clear') {
          return const PluginCredentialCommandResult(exitCode: 1);
        }
        return PluginCredentialCommandResult(
          exitCode: 1,
          stderr: utf8.encode('lookup failed token=abc'),
        );
      };
      final lookupFailed = await _captureError(() => store.delete('qoder'));
      expect(lookupFailed.message, _errDelete);
      expect(lookupFailed.toString(), isNot(contains('token=abc')));
      expect(fake.calls.map((call) => call.arguments.first).toList(), [
        'clear',
        'lookup',
      ]);

      fake.calls.clear();
      fake.handler = (call) async =>
          const PluginCredentialCommandResult(exitCode: 2);
      expect(
        (await _captureError(() => store.delete('qoder'))).message,
        _errDelete,
      );
      expect(fake.calls.map((call) => call.arguments.first).toList(), [
        'clear',
      ]);
    });

    test(
      'rejects failed stdin transfer and unexpected output newlines',
      () async {
        final fake = _FakeSecretTool();
        final store = _linuxStore(fake);
        fake.handler = (call) async =>
            throw const FileSystemException('stdin broken pipe token=abc');
        final writeFailed = await _captureError(
          () => store.write('qoder', 'value'),
        );
        expect(writeFailed.message, _errWrite);
        expect(writeFailed.toString(), isNot(contains('token=abc')));

        fake.handler = (call) async => PluginCredentialCommandResult(
          exitCode: 0,
          stdout: utf8.encode('value\n'),
        );
        expect(
          (await _captureError(() => store.read('qoder'))).message,
          _errRead,
        );
      },
    );

    test('bounds execution time with a fixed error', () async {
      final fake = _FakeSecretTool();
      final pending = Completer<PluginCredentialCommandResult>();
      fake.handler = (call) => pending.future;
      final store = _linuxStore(
        fake,
        timeout: const Duration(milliseconds: 20),
      );
      final error = await _captureError(() => store.read('qoder'));
      expect(error.message, _errRead);
    });

    test('deletes idempotently by site', () async {
      final fake = _FakeSecretTool();
      final store = _linuxStore(fake);
      await store.delete('qoder');
      await store.write('qoder', 'value');
      await store.delete('qoder');
      expect(await store.read('qoder'), isNull);
      await store.delete('qoder');
    });
  });

  test('rejects unsupported platforms explicitly', () async {
    final store = createPluginCredentialStore(
      target: PluginCredentialTarget.unsupported,
      rootDirectory: root.path,
    );
    for (final action in <Future<Object?> Function()>[
      () => store.read('qoder'),
      () => store.write('qoder', 'value'),
      () => store.delete('qoder'),
    ]) {
      final error = await _captureError(action);
      expect(error.message, _errUnsupported);
    }
  });
}
