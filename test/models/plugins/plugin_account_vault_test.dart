import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_account_coordination.dart';
import 'package:baocode/models/plugins/plugin_account_vault.dart';
import 'package:baocode/models/plugins/plugin_credential_store.dart'
    hide
        PluginAccountVault,
        PluginAccountVaultException,
        PluginAccountVaultFailure;
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _accountService = 'baocode-model-plugin-credential';
const _probeService = 'baocode-model-plugin-credential-probe';
const _probeLabelPrefix = 'BaoCode plugin credential probe: ';
const _unsupportedMessage =
    'Plugin account storage is not supported on this platform';
const _unsafePathMessage = 'Plugin account vault path is not safe';
const _qoderSecret = 'qoder-value-✓';
const _qoderCnSecret = 'qoder-cn-value-✓';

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
  final List<Uint8List> protectedPlaintexts = [];

  Uint8List protect(Uint8List data) {
    protects++;
    protectedPlaintexts.add(Uint8List.fromList(data));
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

String? _attribute(List<String> arguments, String key) {
  for (var i = 0; i + 1 < arguments.length; i++) {
    if (arguments[i] == key) return arguments[i + 1];
  }
  return null;
}

String _secretKey(List<String> arguments) {
  final service = _attribute(arguments, 'service') ?? '';
  final site = _attribute(arguments, 'site') ?? '';
  return '$service|$site';
}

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
    return Future.value(defaultCall(recorded));
  }

  PluginCredentialCommandResult defaultCall(_Call call) {
    final command = call.arguments.isEmpty ? '' : call.arguments.first;
    final service = _attribute(call.arguments, 'service');
    final site = _attribute(call.arguments, 'site');
    if (service == null || site == null) {
      return const PluginCredentialCommandResult(exitCode: 2);
    }
    final key = '$service|$site';
    switch (command) {
      case 'store':
        if (call.input == null) {
          return const PluginCredentialCommandResult(exitCode: 2);
        }
        secrets[key] = List<int>.from(call.input!);
        return const PluginCredentialCommandResult(exitCode: 0);
      case 'lookup':
        final value = secrets[key];
        if (value == null) {
          return const PluginCredentialCommandResult(exitCode: 1);
        }
        return PluginCredentialCommandResult(exitCode: 0, stdout: [...value]);
      case 'clear':
        secrets.remove(key);
        return const PluginCredentialCommandResult(exitCode: 0);
    }
    return const PluginCredentialCommandResult(exitCode: 2);
  }
}

PluginAccountVault _windowsVault(String dataDirectory, _FakeCipher cipher) =>
    PluginAccountVault.forTesting(
      target: PluginCredentialTarget.windows,
      dataDirectory: dataDirectory,
      protect: cipher.protect,
      unprotect: cipher.unprotect,
    );

PluginAccountVault _linuxVault(
  _FakeSecretTool fake, {
  required String homeDirectory,
  String? dataDirectory,
  Map<String, String> environment = const {},
  Duration? commandTimeout,
}) => PluginAccountVault.forTesting(
  target: PluginCredentialTarget.linux,
  dataDirectory: dataDirectory,
  homeDirectory: homeDirectory,
  runCommand: fake.call,
  environment: environment,
  commandTimeout: commandTimeout,
);

Future<void> _seedAccounts(SecretStore store) async {
  await store.write('qoder', _qoderSecret);
  await store.write('qoder-cn', _qoderCnSecret);
}

String _credentialsDir(String root) =>
    p.join(root, 'model-plugins', 'credentials');

String _credentialFile(String root, String id) =>
    p.join(_credentialsDir(root), '$id.dpapi');

String _probeDir(String root) => p.join(root, 'model-plugins', 'vault-probes');

void _expectNoProbeFiles(String root) {
  final dir = Directory(_probeDir(root));
  if (dir.existsSync()) expect(dir.listSync(), isEmpty);
}

List<String> _probeCommands(List<_Call> calls) =>
    calls.map((call) => call.arguments.first).toList();

Map<String, List<int>> _accountSecrets(_FakeSecretTool fake) => {
  for (final entry in fake.secrets.entries)
    if (entry.key.startsWith('$_accountService|'))
      entry.key: List<int>.from(entry.value),
};

PluginAccountVaultException _expectUnsafePath(void Function() action) {
  try {
    action();
  } on PluginAccountVaultException catch (error) {
    expect(error.failure, PluginAccountVaultFailure.unsafePath);
    expect(error.message, _unsafePathMessage);
    expect(error.toString(), _unsafePathMessage);
    return error;
  }
  throw StateError('Expected PluginAccountVaultException');
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('baocode-plugin-vault-test-');
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // Best effort cleanup of this test's temporary folder.
    }
  });

  group('PluginAccountVault configuration', () {
    test('rejects unsupported platforms and does not probe on build', () {
      try {
        PluginAccountVault.forTesting(
          target: PluginCredentialTarget.unsupported,
        );
        fail('Expected PluginAccountVaultException');
      } on PluginAccountVaultException catch (error) {
        expect(error.failure, PluginAccountVaultFailure.unsupportedPlatform);
        expect(error.message, _unsupportedMessage);
        expect(error.toString(), _unsupportedMessage);
      }

      final data = Directory(p.join(root.path, 'data'))..createSync();
      final cipher = _FakeCipher();
      _windowsVault(data.path, cipher);
      expect(cipher.protects, 0);
      expect(cipher.unprotects, 0);
      expect(Directory(p.join(data.path, 'model-plugins')).existsSync(), false);

      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fake = _FakeSecretTool();
      final linux = _linuxVault(fake, homeDirectory: home.path);
      expect(fake.calls, isEmpty);
      expect(linux.coordination.rootDirectory, isNotEmpty);
    });

    test('rejects dangerous Windows data directories', () {
      final cipher = _FakeCipher();
      for (final bad in [
        '',
        'relative/path',
        '.',
        '..',
        'data\nother',
        'data\x00other',
        'data\x01other',
        'data\x7fother',
        '/',
        '//',
        '//server/share/data',
        r'\\server\share\data',
        r'\\?\C:\data',
        r'\\.\C:\data',
        r'\??\C:\data',
        r'\rooted',
        'C:',
        'C:data',
        r'C:\',
        'C:/',
        r'C:\data\..\other',
        '/tmp/../escape',
      ]) {
        _expectUnsafePath(() => _windowsVault(bad, cipher));
      }
      expect(cipher.protects, 0);
      expect(cipher.unprotects, 0);

      final file = File(p.join(root.path, 'not-a-dir'))..writeAsStringSync('x');
      _expectUnsafePath(() => _windowsVault(file.path, cipher));
      expect(cipher.protects, 0);

      if (!Platform.isWindows) {
        final real = Directory(p.join(root.path, 'real'))..createSync();
        final link = Link(p.join(root.path, 'link'))..createSync(real.path);
        _expectUnsafePath(() => _windowsVault(link.path, cipher));
        expect(
          Directory(p.join(real.path, 'model-plugins')).existsSync(),
          isFalse,
        );
      }
    });

    test('rejects malformed Linux homes without filesystem access', () {
      final fake = _FakeSecretTool();
      for (final bad in [
        '',
        'relative/home',
        '.',
        '..',
        '/',
        '//',
        '//server/share',
        '/home/../etc',
        '/home/./../etc',
        '/home/user\x00name',
        '/home/user\x01name',
        '/home/user\x7fname',
      ]) {
        _expectUnsafePath(() => _linuxVault(fake, homeDirectory: bad));
      }
      expect(fake.calls, isEmpty);
    });

    test('rejects unavailable or symlinked Linux homes', () {
      final fake = _FakeSecretTool();
      _expectUnsafePath(
        () => PluginAccountVault.forTesting(
          target: PluginCredentialTarget.linux,
          environment: const {},
          runCommand: fake.call,
        ),
      );
      _expectUnsafePath(
        () => _linuxVault(fake, homeDirectory: 'relative/home'),
      );
      _expectUnsafePath(() => _linuxVault(fake, homeDirectory: ''));

      final homeBase = Directory(p.join(root.path, 'homes'))..createSync();
      final homeFile = File(p.join(homeBase.path, 'home-file'))
        ..writeAsStringSync('x');
      _expectUnsafePath(() => _linuxVault(fake, homeDirectory: homeFile.path));

      if (!Platform.isWindows) {
        final real = Directory(p.join(homeBase.path, 'real-home'))
          ..createSync();
        final homeLink = Link(p.join(homeBase.path, 'home-link'))
          ..createSync(real.path);
        _expectUnsafePath(
          () => _linuxVault(fake, homeDirectory: homeLink.path),
        );

        final linkedState = Directory(p.join(homeBase.path, 'linked-home'))
          ..createSync();
        final target = Directory(p.join(homeBase.path, 'target'))..createSync();
        Link(p.join(linkedState.path, '.local')).createSync(target.path);
        _expectUnsafePath(
          () => _linuxVault(fake, homeDirectory: linkedState.path),
        );
        expect(target.listSync(), isEmpty);
      }
      expect(fake.calls, isEmpty);
    });

    test('Windows coordinates under the normalized data directory', () {
      final data = Directory(p.join(root.path, 'data'))..createSync();
      final cipher = _FakeCipher();
      final first = _windowsVault(data.path, cipher);
      final second = _windowsVault(p.join(data.path, '.'), cipher);
      expect(first.coordination.rootDirectory, p.normalize(data.path));
      expect(
        second.coordination.rootDirectory,
        first.coordination.rootDirectory,
      );
      expect(
        second.coordination.lockPathFor(ModelPluginSite.qoder),
        first.coordination.lockPathFor(ModelPluginSite.qoder),
      );
      expect(
        second.coordination.metadataPathFor(ModelPluginSite.qoderCn),
        first.coordination.metadataPathFor(ModelPluginSite.qoderCn),
      );
      _expectUnsafePath(
        () => _windowsVault(p.join(data.path, '..', 'data'), cipher),
      );
    });

    test('Linux pins coordination to the home root across data dirs', () async {
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final dataA = Directory(p.join(root.path, 'data-a'))..createSync();
      final dataB = Directory(p.join(root.path, 'data-b'))..createSync();
      final fake = _FakeSecretTool();
      final first = _linuxVault(
        fake,
        homeDirectory: home.path,
        dataDirectory: dataA.path,
      );
      final second = _linuxVault(
        fake,
        homeDirectory: home.path,
        dataDirectory: dataB.path,
      );
      final expectedRoot = p.join(home.path, '.local', 'state', 'baocode');
      final withDot = _linuxVault(
        fake,
        homeDirectory: p.join(home.path, '.'),
        dataDirectory: dataA.path,
      );
      expect(withDot.coordination.rootDirectory, expectedRoot);
      for (final vault in [first, second]) {
        expect(vault.coordination.rootDirectory, expectedRoot);
        expect(
          vault.coordination.lockPathFor(ModelPluginSite.qoder),
          p.join(
            expectedRoot,
            'model-plugins',
            'plugin-accounts',
            'qoder.lock',
          ),
        );
      }
      expect(
        first.coordination.lockKeyFor(ModelPluginSite.qoder),
        second.coordination.lockKeyFor(ModelPluginSite.qoder),
      );
      expect(
        first.coordination.lockPathFor(ModelPluginSite.qoderCn),
        second.coordination.lockPathFor(ModelPluginSite.qoderCn),
      );
      final lockPath = first.coordination.lockPathFor(ModelPluginSite.qoder);
      expect(lockPath.startsWith(home.path), isTrue);
      expect(lockPath.startsWith(dataA.path), isFalse);
      expect(lockPath.startsWith(dataB.path), isFalse);

      final previous = DataDirectory.current;
      DataDirectory.current = DataDirectory(dataB.path);
      addTearDown(() => DataDirectory.current = previous);
      final fromCurrent = PluginAccountVault.forTesting(
        target: PluginCredentialTarget.linux,
        homeDirectory: home.path,
        runCommand: fake.call,
        environment: const {},
      );
      expect(
        fromCurrent.coordination.lockPathFor(ModelPluginSite.qoder),
        lockPath,
      );

      await first.coordination.withSiteLock(ModelPluginSite.qoder, (
        lock,
      ) async {
        await lock.writeMetadata(
          PluginAccountMetadata(
            revision: lock.newRevision(),
            pendingRotation: false,
            disconnected: false,
          ),
        );
      });
      final metadata = await second.coordination.readMetadata(
        ModelPluginSite.qoder,
      );
      expect(metadata, isNotNull);
      expect(File(lockPath).existsSync(), isTrue);
    });
  });

  group('Windows vault probe', () {
    test('succeeds without touching accounts or storing plaintext', () async {
      final data = Directory(p.join(root.path, 'data'))..createSync();
      final cipher = _FakeCipher();
      final vault = _windowsVault(data.path, cipher);
      await _seedAccounts(vault.store);
      final before = {
        for (final id in ['qoder', 'qoder-cn'])
          id: File(_credentialFile(data.path, id)).readAsBytesSync(),
      };
      final protectsBefore = cipher.protects;

      expect(await vault.checkAvailable(), isTrue);
      expect(cipher.protects, protectsBefore + 1);
      expect(cipher.unprotects, greaterThanOrEqualTo(1));
      expect(
        utf8.decode(cipher.protectedPlaintexts.last),
        matches(RegExp(r'^baocode-vault-probe-[0-9a-f]{64}$')),
      );
      expect(await vault.store.read('qoder'), _qoderSecret);
      expect(await vault.store.read('qoder-cn'), _qoderCnSecret);
      for (final entry in before.entries) {
        final file = File(_credentialFile(data.path, entry.key));
        expect(file.readAsBytesSync(), entry.value);
        expect(
          entry.value,
          _xor(
            utf8.encode(entry.key == 'qoder' ? _qoderSecret : _qoderCnSecret),
          ),
        );
      }
      expect(
        Directory(_credentialsDir(data.path))
            .listSync()
            .map((entry) => p.basename(entry.path))
            .toSet(),
        {'qoder.dpapi', 'qoder-cn.dpapi'},
      );
      final probeDir = Directory(_probeDir(data.path));
      expect(probeDir.listSync(), isEmpty);
      final probeValue = utf8.decode(cipher.protectedPlaintexts.last);
      for (final entity in data.listSync(recursive: true)) {
        expect(
          p.basename(entity.path),
          isNot(startsWith('.plugin-credential-')),
        );
        if (entity is! File) continue;
        final bytes = entity.readAsBytesSync();
        for (final plaintext in [probeValue, _qoderSecret, _qoderCnSecret]) {
          expect(_containsBytes(bytes, utf8.encode(plaintext)), isFalse);
        }
      }
      expect(cipher.protects, protectsBefore + 1);
    });

    test('fails closed on write, wrong readback and cleans up', () async {
      final data = Directory(p.join(root.path, 'data'))..createSync();
      final cipher = _FakeCipher();
      final vault = _windowsVault(data.path, cipher);
      await _seedAccounts(vault.store);

      cipher.protectError = StateError('protect failed at /secret token=abc');
      expect(await vault.checkAvailable(), isFalse);
      _expectNoProbeFiles(data.path);

      cipher.protectError = null;
      cipher.unprotectResult = (_) => utf8.encode('tampered-probe-value');
      expect(await vault.checkAvailable(), isFalse);
      _expectNoProbeFiles(data.path);
      cipher.unprotectResult = null;

      expect(await vault.store.read('qoder'), _qoderSecret);
      expect(await vault.store.read('qoder-cn'), _qoderCnSecret);

      expect(await vault.checkAvailable(), isTrue);
      _expectNoProbeFiles(data.path);
    });

    test('concurrent probes across instances do not interfere', () async {
      final data = Directory(p.join(root.path, 'data'))..createSync();
      final cipher = _FakeCipher();
      final vaults = [
        for (var index = 0; index < 4; index++)
          _windowsVault(data.path, cipher),
      ];
      await _seedAccounts(vaults.first.store);
      final before = {
        for (final id in ['qoder', 'qoder-cn'])
          id: File(_credentialFile(data.path, id)).readAsBytesSync(),
      };

      final results = await Future.wait([
        for (var index = 0; index < 8; index++)
          vaults[index % vaults.length].checkAvailable(),
      ]);
      expect(results, everyElement(isTrue));
      final probeValues = cipher.protectedPlaintexts
          .skip(2)
          .map((bytes) => utf8.decode(bytes))
          .toList();
      expect(probeValues, hasLength(8));
      expect(probeValues.toSet(), hasLength(8));
      expect(
        probeValues.every(
          (value) =>
              RegExp(r'^baocode-vault-probe-[0-9a-f]{64}$').hasMatch(value),
        ),
        isTrue,
      );
      expect(Directory(_probeDir(data.path)).listSync(), isEmpty);
      for (final entry in before.entries) {
        expect(
          File(_credentialFile(data.path, entry.key)).readAsBytesSync(),
          entry.value,
        );
      }
      expect(await vaults.last.store.read('qoder'), _qoderSecret);
      expect(await vaults.last.store.read('qoder-cn'), _qoderCnSecret);
      for (final entity in data.listSync(recursive: true)) {
        expect(
          p.basename(entity.path),
          isNot(startsWith('.plugin-credential-')),
        );
      }
    });
  });

  group('Linux vault probe', () {
    test('uses the restricted tool namespace and cleans its probe', () async {
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fake = _FakeSecretTool();
      const environment = {
        'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/run/user/1000/bus',
        'XDG_RUNTIME_DIR': '/run/user/1000',
        'PATH': '/tmp/evil',
        'LD_PRELOAD': '/tmp/evil.so',
        'HOME': '/home/attacker',
        'TMPDIR': '/tmp',
      };
      final vault = _linuxVault(
        fake,
        homeDirectory: home.path,
        environment: environment,
      );
      await _seedAccounts(vault.store);
      final accounts = _accountSecrets(fake);
      final callsBefore = fake.calls.length;

      expect(await vault.checkAvailable(), isTrue);
      final calls = fake.calls.sublist(callsBefore);
      expect(_probeCommands(calls), ['store', 'lookup', 'clear', 'lookup']);
      final storeCall = calls.first;
      expect(storeCall.input, isNotNull);
      final probeValue = utf8.decode(storeCall.input!);
      expect(
        probeValue,
        matches(RegExp(r'^baocode-vault-probe-[0-9a-f]{64}$')),
      );
      final probeSite = _attribute(storeCall.arguments, 'site');
      expect(probeSite, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(probeSite, isNot('qoder'));
      expect(probeSite, isNot('qoder-cn'));
      for (final call in calls) {
        expect(call.executable, '/usr/bin/secret-tool');
        expect(call.environment, {
          'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/run/user/1000/bus',
          'XDG_RUNTIME_DIR': '/run/user/1000',
        });
        expect(_attribute(call.arguments, 'service'), _probeService);
        expect(_attribute(call.arguments, 'site'), probeSite);
        expect(
          call.arguments.any((argument) => argument.contains(probeValue)),
          isFalse,
        );
      }
      expect(storeCall.arguments[1], '--label=$_probeLabelPrefix$probeSite');
      for (final call in calls.skip(1)) {
        expect(call.input, isNull);
      }
      expect(calls[1].arguments, [
        'lookup',
        'service',
        _probeService,
        'site',
        probeSite,
      ]);
      expect(calls[2].arguments, [
        'clear',
        'service',
        _probeService,
        'site',
        probeSite,
      ]);
      expect(fake.secrets.keys.toSet(), accounts.keys.toSet());
      expect(fake.secrets, accounts);
      expect(await vault.store.read('qoder'), _qoderSecret);
      expect(await vault.store.read('qoder-cn'), _qoderCnSecret);

      final callsAfterFirst = fake.calls.length;
      expect(await vault.checkAvailable(), isTrue);
      final nextCalls = fake.calls.sublist(callsAfterFirst);
      final nextSite = _attribute(nextCalls.first.arguments, 'site');
      final nextValue = utf8.decode(nextCalls.first.input!);
      expect(nextSite, isNot(probeSite));
      expect(nextValue, isNot(probeValue));
      expect(fake.secrets, accounts);
    });

    test('treats an uncertain write as unavailable and cleans up', () async {
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fake = _FakeSecretTool();
      final vault = _linuxVault(fake, homeDirectory: home.path);
      await _seedAccounts(vault.store);
      final accounts = _accountSecrets(fake);
      fake.calls.clear();

      fake.handler = (call) async {
        if (_attribute(call.arguments, 'service') == _probeService &&
            call.arguments.first == 'store') {
          return const PluginCredentialCommandResult(exitCode: 0);
        }
        return fake.defaultCall(call);
      };
      expect(await vault.checkAvailable(), isFalse);
      expect(_probeCommands(fake.calls), ['store', 'lookup', 'clear']);
      expect(fake.secrets, accounts);

      fake.calls.clear();
      fake.handler = (call) async {
        if (_attribute(call.arguments, 'service') == _probeService &&
            call.arguments.first == 'store') {
          fake.secrets[_secretKey(call.arguments)] = List<int>.from(
            call.input!,
          );
          return const PluginCredentialCommandResult(exitCode: 1);
        }
        return fake.defaultCall(call);
      };
      expect(await vault.checkAvailable(), isFalse);
      expect(_probeCommands(fake.calls), ['store', 'clear']);
      expect(fake.secrets, accounts);
      expect(await vault.store.read('qoder'), _qoderSecret);
    });

    test(
      'treats wrong or failed readback as unavailable and cleans up',
      () async {
        final home = Directory(p.join(root.path, 'home'))..createSync();
        final fake = _FakeSecretTool();
        final vault = _linuxVault(fake, homeDirectory: home.path);
        await _seedAccounts(vault.store);
        final accounts = _accountSecrets(fake);

        fake.calls.clear();
        fake.handler = (call) async {
          if (_attribute(call.arguments, 'service') == _probeService &&
              call.arguments.first == 'lookup') {
            return PluginCredentialCommandResult(
              exitCode: 0,
              stdout: utf8.encode('tampered-probe-value'),
            );
          }
          return fake.defaultCall(call);
        };
        expect(await vault.checkAvailable(), isFalse);
        expect(_probeCommands(fake.calls), ['store', 'lookup', 'clear']);
        expect(fake.secrets, accounts);

        fake.calls.clear();
        fake.handler = (call) async {
          if (_attribute(call.arguments, 'service') == _probeService &&
              call.arguments.first == 'lookup') {
            return const PluginCredentialCommandResult(exitCode: 2, stderr: []);
          }
          return fake.defaultCall(call);
        };
        expect(await vault.checkAvailable(), isFalse);
        expect(_probeCommands(fake.calls), ['store', 'lookup', 'clear']);
        expect(fake.secrets, accounts);
        expect(await vault.store.read('qoder-cn'), _qoderCnSecret);
      },
    );

    test('treats delete failure or a stuck record as unavailable', () async {
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fake = _FakeSecretTool();
      final vault = _linuxVault(fake, homeDirectory: home.path);
      await _seedAccounts(vault.store);
      final accounts = _accountSecrets(fake);

      fake.calls.clear();
      fake.handler = (call) async {
        if (_attribute(call.arguments, 'service') == _probeService &&
            call.arguments.first == 'clear') {
          return const PluginCredentialCommandResult(exitCode: 2, stderr: []);
        }
        return fake.defaultCall(call);
      };
      expect(await vault.checkAvailable(), isFalse);
      expect(_probeCommands(fake.calls), ['store', 'lookup', 'clear', 'clear']);
      expect(_accountSecrets(fake), accounts);
      expect(
        fake.secrets.keys.where((key) => key.startsWith('$_probeService|')),
        hasLength(1),
      );

      fake.secrets.clear();
      for (final entry in accounts.entries) {
        fake.secrets[entry.key] = List<int>.from(entry.value);
      }
      fake.calls.clear();
      fake.handler = (call) async {
        if (_attribute(call.arguments, 'service') == _probeService &&
            call.arguments.first == 'clear') {
          return const PluginCredentialCommandResult(exitCode: 0);
        }
        return fake.defaultCall(call);
      };
      expect(await vault.checkAvailable(), isFalse);
      expect(_probeCommands(fake.calls), [
        'store',
        'lookup',
        'clear',
        'lookup',
        'clear',
      ]);
      expect(_accountSecrets(fake), accounts);
      expect(await vault.store.read('qoder'), _qoderSecret);
    });

    test('redacts failures without falling back to a weaker store', () async {
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fake = _FakeSecretTool();
      fake.handler = (call) async => throw ProcessException(
        call.executable,
        call.arguments,
        'missing /usr/bin/secret-tool token=abc /run/user/secret',
        2,
      );
      final vault = _linuxVault(fake, homeDirectory: home.path);
      expect(await vault.checkAvailable(), isFalse);
      try {
        await vault.store.read('qoder');
        fail('Expected SecretStoreException');
      } on SecretStoreException catch (error) {
        expect(error.message, 'Plugin credential storage is unavailable');
        expect(error.toString(), isNot(contains('token=abc')));
        expect(error.toString(), isNot(contains('/run/user/secret')));
      }
    });

    test('concurrent probes across instances stay isolated', () async {
      final home = Directory(p.join(root.path, 'home'))..createSync();
      final fake = _FakeSecretTool();
      final vaults = [
        for (var index = 0; index < 4; index++)
          _linuxVault(
            fake,
            homeDirectory: home.path,
            dataDirectory: p.join(root.path, 'data-$index'),
          ),
      ];
      await _seedAccounts(vaults.first.store);
      final accounts = _accountSecrets(fake);
      fake.calls.clear();
      fake.handler = (call) async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        return fake.defaultCall(call);
      };

      final results = await Future.wait([
        for (var index = 0; index < 8; index++)
          vaults[index % vaults.length].checkAvailable(),
      ]);
      expect(results, everyElement(isTrue));
      final probeStores = fake.calls
          .where(
            (call) =>
                call.arguments.first == 'store' &&
                _attribute(call.arguments, 'service') == _probeService,
          )
          .toList();
      expect(probeStores, hasLength(8));
      final sites = probeStores
          .map((call) => _attribute(call.arguments, 'site'))
          .toList();
      expect(sites.toSet(), hasLength(8));
      final values = probeStores
          .map((call) => utf8.decode(call.input!))
          .toList();
      expect(values.toSet(), hasLength(8));
      expect(fake.secrets, accounts);
      expect(await vaults.last.store.read('qoder'), _qoderSecret);
      expect(await vaults.last.store.read('qoder-cn'), _qoderCnSecret);
    });
  });
}
