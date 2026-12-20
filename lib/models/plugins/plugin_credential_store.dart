import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';
import '../secret_store.dart';
import '../windows_dpapi.dart';

const _allowedIds = {'qoder', 'qoder-cn'};
const _maxBytes = 64 * 1024;
const _maxStoredBytes = _maxBytes + 16 * 1024;
const _secretToolPath = '/usr/bin/secret-tool';
const _secretToolTimeout = Duration(seconds: 15);
const _secretToolTimeoutGrace = Duration(seconds: 1);
const _maxStdoutBytes = _maxBytes;
const _maxStderrBytes = 4 * 1024;
const _serviceAttribute = 'service';
const _siteAttribute = 'site';
const _serviceName = 'baocode-model-plugin-credential';
const _labelPrefix = 'BaoCode plugin credential: ';
const _allowedBusKeys = {
  'path',
  'abstract',
  'dir',
  'tmpdir',
  'runtime',
  'guid',
};
final _busValuePattern = RegExp(r'^[%A-Za-z0-9_./:@+-]+$');

abstract final class _Errors {
  static const invalidId = 'Plugin credential id is invalid';
  static const invalidValue = 'Plugin credential value is invalid';
  static const unsupportedPlatform =
      'Plugin credential storage is not supported on this platform';
  static const unavailable = 'Plugin credential storage is unavailable';
  static const readFailed = 'Plugin credential could not be read';
  static const writeFailed = 'Plugin credential could not be saved';
  static const deleteFailed = 'Plugin credential could not be deleted';
}

/// The desktop platform a credential store is built for.
@visibleForTesting
enum PluginCredentialTarget { windows, linux, unsupported }

@visibleForTesting
class PluginCredentialCommandResult {
  const PluginCredentialCommandResult({
    required this.exitCode,
    this.stdout = const <int>[],
    this.stderr = const <int>[],
  });

  final int exitCode;
  final List<int> stdout;
  final List<int> stderr;
}

@visibleForTesting
typedef PluginCredentialCommandRunner =
    Future<PluginCredentialCommandResult> Function(
      String executable,
      List<String> arguments, {
      required Map<String, String> environment,
      required List<int>? input,
    });

/// The strict credential store for community plugin accounts.
///
/// It shares the [SecretStore] shape with the general key store but keeps a
/// separate namespace and never falls back to plaintext files. Only the fixed
/// plugin sites are accepted, each holding one opaque single-line UTF-8 value
/// (no raw line breaks or NUL) of at most 64 KiB. A missing record reads as
/// null; every failure throws [SecretStoreException] with a fixed message.
SecretStore createPluginCredentialStore({
  @visibleForTesting PluginCredentialTarget? target,
  @visibleForTesting String? rootDirectory,
  @visibleForTesting Uint8List Function(Uint8List data)? protect,
  @visibleForTesting Uint8List Function(Uint8List data)? unprotect,
  @visibleForTesting PluginCredentialCommandRunner? runCommand,
  @visibleForTesting Map<String, String>? environment,
  @visibleForTesting Duration? commandTimeout,
}) {
  switch (target ?? _currentTarget()) {
    case PluginCredentialTarget.windows:
      return _DpapiCredentialStore(
        rootDirectory: rootDirectory ?? DataDirectory.current.path,
        protect: protect ?? dpapiProtect,
        unprotect: unprotect ?? dpapiUnprotect,
      );
    case PluginCredentialTarget.linux:
      final timeout = commandTimeout ?? _secretToolTimeout;
      return _SecretToolCredentialStore(
        runner: runCommand ?? _secretToolRunner(timeout),
        environment: _secretToolEnvironment(
          environment ?? Platform.environment,
        ),
        timeout: timeout,
      );
    case PluginCredentialTarget.unsupported:
      return const _UnsupportedCredentialStore();
  }
}

PluginCredentialTarget _currentTarget() {
  if (Platform.isWindows) return PluginCredentialTarget.windows;
  if (Platform.isLinux) return PluginCredentialTarget.linux;
  return PluginCredentialTarget.unsupported;
}

void _checkId(String id) {
  if (!_allowedIds.contains(id)) {
    throw const SecretStoreException(_Errors.invalidId);
  }
}

bool _hasRawLineBreakOrNul(String value) =>
    value.contains('\n') || value.contains('\r') || value.contains('\x00');

Uint8List _encodeValue(String value) {
  if (value.isEmpty || _hasRawLineBreakOrNul(value)) {
    throw const SecretStoreException(_Errors.invalidValue);
  }
  final Uint8List bytes;
  try {
    bytes = utf8.encode(value);
    if (utf8.decode(bytes) != value) {
      throw const SecretStoreException(_Errors.invalidValue);
    }
  } on Object {
    throw const SecretStoreException(_Errors.invalidValue);
  }
  if (bytes.isEmpty || bytes.length > _maxBytes) {
    throw const SecretStoreException(_Errors.invalidValue);
  }
  return bytes;
}

String _decodeValue(List<int> bytes) {
  if (bytes.isEmpty || bytes.length > _maxBytes) {
    throw const SecretStoreException(_Errors.readFailed);
  }
  final String value;
  try {
    value = utf8.decode(bytes);
  } on FormatException {
    throw const SecretStoreException(_Errors.readFailed);
  }
  if (value.isEmpty || _hasRawLineBreakOrNul(value)) {
    throw const SecretStoreException(_Errors.readFailed);
  }
  return value;
}

class _UnsupportedCredentialStore implements SecretStore {
  const _UnsupportedCredentialStore();

  @override
  Future<String?> read(String id) => _unsupported();

  @override
  Future<void> write(String id, String value) => _unsupported();

  @override
  Future<void> delete(String id) => _unsupported();

  Future<T> _unsupported<T>() async =>
      throw const SecretStoreException(_Errors.unsupportedPlatform);
}

class _DpapiCredentialStore implements SecretStore {
  _DpapiCredentialStore({
    required String rootDirectory,
    required this._protect,
    required this._unprotect,
  }) : _root = p.normalize(p.absolute(rootDirectory));

  final String _root;
  final Uint8List Function(Uint8List data) _protect;
  final Uint8List Function(Uint8List data) _unprotect;

  String get _directory => p.join(_root, 'model-plugins', 'credentials');

  String _filePath(String id) => p.join(_directory, '$id.dpapi');

  @override
  Future<String?> read(String id) async {
    _checkId(id);
    try {
      if (!await _ensureDirectory(create: false)) return null;
      final file = File(_filePath(id));
      final type = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return null;
      if (type != FileSystemEntityType.file) {
        throw const SecretStoreException(_Errors.readFailed);
      }
      final ciphertext = await _readBounded(file);
      if (ciphertext.isEmpty) {
        throw const SecretStoreException(_Errors.readFailed);
      }
      return _decodeValue(_unprotect(ciphertext));
    } on Object {
      throw const SecretStoreException(_Errors.readFailed);
    }
  }

  @override
  Future<void> write(String id, String value) async {
    _checkId(id);
    final plaintext = _encodeValue(value);
    try {
      final ciphertext = _protect(plaintext);
      if (ciphertext.isEmpty || ciphertext.length > _maxStoredBytes) {
        throw const SecretStoreException(_Errors.writeFailed);
      }
      await _ensureDirectory(create: true);
      final targetPath = _filePath(id);
      _requireReplaceable(targetPath);
      Directory? staging;
      try {
        staging = await Directory(_directory).createTemp('.plugin-credential-');
        final staged = File(p.join(staging.path, '$id.dpapi'));
        final handle = await staged.open(mode: FileMode.writeOnly);
        try {
          await handle.writeFrom(ciphertext);
          await handle.flush();
        } finally {
          await handle.close();
        }
        _requirePrivateDirectory();
        _requireReplaceable(targetPath);
        if (FileSystemEntity.typeSync(staged.path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw const SecretStoreException(_Errors.writeFailed);
        }
        await staged.rename(targetPath);
      } finally {
        if (staging != null) {
          try {
            await staging.delete(recursive: true);
          } on Object {
            // Only this call's staging folder; best effort.
          }
        }
      }
    } on Object {
      throw const SecretStoreException(_Errors.writeFailed);
    }
  }

  @override
  Future<void> delete(String id) async {
    _checkId(id);
    try {
      if (!await _ensureDirectory(create: false)) return;
      final file = File(_filePath(id));
      final type = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.file) {
        throw const SecretStoreException(_Errors.deleteFailed);
      }
      await file.delete();
    } on Object {
      throw const SecretStoreException(_Errors.deleteFailed);
    }
  }

  bool _checkDirectoryChain(String path) {
    final normalized = p.normalize(p.absolute(path));
    final parts = p.split(normalized);
    if (parts.isEmpty) {
      throw const FileSystemException('unsafe path');
    }
    var current = parts.first;
    for (var index = 0; index < parts.length; index++) {
      if (index > 0) current = p.join(current, parts[index]);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) return false;
      if (type != FileSystemEntityType.directory) {
        throw const FileSystemException('unsafe directory');
      }
    }
    return true;
  }

  void _requirePrivateDirectory() {
    if (!_checkDirectoryChain(_directory)) {
      throw const FileSystemException('missing directory');
    }
  }

  Future<bool> _ensureDirectory({required bool create}) async {
    if (!_checkDirectoryChain(_root)) {
      if (!create) return false;
      await Directory(_root).create(recursive: true);
      if (!_checkDirectoryChain(_root)) {
        throw const FileSystemException('unsafe root');
      }
    }
    var current = _root;
    for (final part in const ['model-plugins', 'credentials']) {
      current = p.join(current, part);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        if (!create) return false;
        await Directory(current).create();
        if (FileSystemEntity.typeSync(current, followLinks: false) !=
            FileSystemEntityType.directory) {
          throw const FileSystemException('unsafe directory');
        }
      } else if (type != FileSystemEntityType.directory) {
        throw const FileSystemException('unsafe directory');
      }
    }
    return true;
  }

  void _requireReplaceable(String targetPath) {
    final type = FileSystemEntity.typeSync(targetPath, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const FileSystemException('unsafe target');
    }
  }

  Future<Uint8List> _readBounded(File file) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, _maxStoredBytes + 1)) {
      builder.add(chunk);
      if (builder.length > _maxStoredBytes) {
        throw const SecretStoreException(_Errors.readFailed);
      }
    }
    return builder.takeBytes();
  }
}

class _SecretToolCredentialStore implements SecretStore {
  _SecretToolCredentialStore({
    required this._runner,
    required Map<String, String> environment,
    required this._timeout,
  }) : _environment = Map.unmodifiable(environment);

  final PluginCredentialCommandRunner _runner;
  final Map<String, String> _environment;
  final Duration _timeout;

  Iterable<String> _attributes(String id) => [
    _serviceAttribute,
    _serviceName,
    _siteAttribute,
    id,
  ];

  bool _isMissing(PluginCredentialCommandResult result) =>
      result.exitCode == 1 && result.stdout.isEmpty && result.stderr.isEmpty;

  @override
  Future<String?> read(String id) async {
    _checkId(id);
    try {
      final result = await _execute(['lookup', ..._attributes(id)]);
      if (result.exitCode == 0) {
        return _decodeValue(result.stdout);
      }
      if (_isMissing(result)) return null;
      throw const SecretStoreException(_Errors.readFailed);
    } on _SecretToolUnavailable {
      throw const SecretStoreException(_Errors.unavailable);
    } on Object {
      throw const SecretStoreException(_Errors.readFailed);
    }
  }

  @override
  Future<void> write(String id, String value) async {
    _checkId(id);
    final plaintext = _encodeValue(value);
    try {
      final result = await _execute([
        'store',
        '--label=$_labelPrefix$id',
        ..._attributes(id),
      ], input: plaintext);
      if (result.exitCode != 0) {
        throw const SecretStoreException(_Errors.writeFailed);
      }
    } on _SecretToolUnavailable {
      throw const SecretStoreException(_Errors.unavailable);
    } on Object {
      throw const SecretStoreException(_Errors.writeFailed);
    }
  }

  @override
  Future<void> delete(String id) async {
    _checkId(id);
    try {
      final result = await _execute(['clear', ..._attributes(id)]);
      if (result.exitCode == 0) return;
      if (_isMissing(result)) {
        final lookup = await _execute(['lookup', ..._attributes(id)]);
        if (_isMissing(lookup)) return;
      }
      throw const SecretStoreException(_Errors.deleteFailed);
    } on _SecretToolUnavailable {
      throw const SecretStoreException(_Errors.unavailable);
    } on Object {
      throw const SecretStoreException(_Errors.deleteFailed);
    }
  }

  Future<PluginCredentialCommandResult> _execute(
    List<String> arguments, {
    List<int>? input,
  }) async {
    final PluginCredentialCommandResult result;
    try {
      result = await _runner(
        _secretToolPath,
        arguments,
        environment: _environment,
        input: input,
      ).timeout(_timeout + _secretToolTimeoutGrace);
    } on ProcessException {
      throw const _SecretToolUnavailable();
    }
    if (result.stdout.length > _maxStdoutBytes ||
        result.stderr.length > _maxStderrBytes) {
      throw const FormatException('secret-tool output exceeds its limit');
    }
    return result;
  }
}

class _SecretToolUnavailable implements Exception {
  const _SecretToolUnavailable();
}

class _SecretToolFailure implements Exception {
  const _SecretToolFailure();
}

Map<String, String> _secretToolEnvironment(Map<String, String> source) {
  final environment = <String, String>{};
  final bus = source['DBUS_SESSION_BUS_ADDRESS'];
  if (bus != null && _isLocalSessionBusAddress(bus)) {
    environment['DBUS_SESSION_BUS_ADDRESS'] = bus;
  }
  final runtime = source['XDG_RUNTIME_DIR'];
  if (runtime != null &&
      _isSafeEnvironmentValue(runtime) &&
      p.posix.isAbsolute(runtime)) {
    environment['XDG_RUNTIME_DIR'] = runtime;
  }
  return environment;
}

bool _isLocalSessionBusAddress(String value) {
  if (!_isSafeEnvironmentValue(value) || !value.startsWith('unix:')) {
    return false;
  }
  final body = value.substring('unix:'.length);
  if (body.isEmpty || body.contains(';')) return false;
  final keys = <String>{};
  var locations = 0;
  for (final entry in body.split(',')) {
    final separator = entry.indexOf('=');
    if (separator <= 0 || separator == entry.length - 1) return false;
    final key = entry.substring(0, separator);
    final address = entry.substring(separator + 1);
    if (!_allowedBusKeys.contains(key) || !keys.add(key)) return false;
    if (!_busValuePattern.hasMatch(address)) return false;
    switch (key) {
      case 'path' || 'dir' || 'tmpdir':
        if (!p.posix.isAbsolute(address)) return false;
        locations++;
      case 'abstract':
        locations++;
      case 'runtime':
        if (address != 'yes') return false;
        locations++;
      case 'guid':
        break;
    }
  }
  return locations == 1;
}

bool _isSafeEnvironmentValue(String value) =>
    value.isNotEmpty &&
    !value.contains('\x00') &&
    !value.contains('\n') &&
    !value.contains('\r');

PluginCredentialCommandRunner _secretToolRunner(Duration timeout) =>
    (executable, arguments, {required environment, required input}) =>
        _runSecretTool(
          executable,
          arguments,
          environment: environment,
          input: input,
          timeout: timeout,
        );

Future<PluginCredentialCommandResult> _runSecretTool(
  String executable,
  List<String> arguments, {
  required Map<String, String> environment,
  required List<int>? input,
  required Duration timeout,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    environment: environment,
    includeParentEnvironment: false,
    runInShell: false,
  );
  final stdout = _BoundedBytes(_maxStdoutBytes, () => _kill(process));
  final stderr = _BoundedBytes(_maxStderrBytes, () => _kill(process));
  stdout.attach(process.stdout);
  stderr.attach(process.stderr);

  var timedOut = false;
  final exitCode = process.exitCode.timeout(
    timeout,
    onTimeout: () {
      timedOut = true;
      _kill(process);
      return -1;
    },
  );
  final inputFailure = _writeStdin(process, input);

  final int code;
  try {
    code = await exitCode;
  } on Object {
    await _finishProcess(process, stdout, stderr, inputFailure);
    rethrow;
  }
  if (timedOut) {
    await _finishProcess(process, stdout, stderr, inputFailure);
    throw TimeoutException('secret-tool timed out', timeout);
  }
  final inputError = await inputFailure;
  final Uint8List outBytes;
  final Uint8List errBytes;
  try {
    outBytes = await stdout.result;
    errBytes = await stderr.result;
  } on Object {
    await _finishProcess(process, stdout, stderr, inputFailure);
    rethrow;
  }
  if (stdout.overflowed ||
      stderr.overflowed ||
      stdout.failed ||
      stderr.failed ||
      inputError != null) {
    await _finishProcess(process, stdout, stderr, inputFailure);
    throw const _SecretToolFailure();
  }
  return PluginCredentialCommandResult(
    exitCode: code,
    stdout: outBytes,
    stderr: errBytes,
  );
}

Future<void> _finishProcess(
  Process process,
  _BoundedBytes stdout,
  _BoundedBytes stderr,
  Future<Object?> inputFailure,
) async {
  _kill(process);
  await Future.wait([stdout.cancel(), stderr.cancel()]);
  try {
    await inputFailure.timeout(_secretToolTimeoutGrace);
  } on Object {
    // The killed process closes its stdin pipe.
  }
  try {
    await process.exitCode.timeout(_secretToolTimeoutGrace);
  } on Object {
    // Best effort: the kill signal was already sent.
  }
}

void _kill(Process process) {
  try {
    process.kill(ProcessSignal.sigkill);
  } on Object {
    // Already gone.
  }
}

Future<Object?> _writeStdin(Process process, List<int>? input) async {
  Object? failure;
  try {
    if (input != null && input.isNotEmpty) process.stdin.add(input);
    await process.stdin.flush();
  } on Object catch (error) {
    failure = error;
  }
  try {
    await process.stdin.close();
  } on Object catch (error) {
    failure ??= error;
  }
  return failure;
}

class _BoundedBytes {
  _BoundedBytes(this.limit, this.onOverflow);

  final int limit;
  final void Function() onOverflow;
  final BytesBuilder _bytes = BytesBuilder(copy: false);
  final Completer<Uint8List> _done = Completer<Uint8List>();
  StreamSubscription<List<int>>? _subscription;
  Future<void>? _cancelling;
  bool overflowed = false;
  bool failed = false;

  void attach(Stream<List<int>> stream) {
    _subscription = stream.listen(
      _add,
      onError: (Object error, StackTrace stackTrace) {
        failed = true;
        onOverflow();
        unawaited(cancel());
      },
      onDone: _complete,
      cancelOnError: true,
    );
  }

  void _add(List<int> chunk) {
    if (overflowed || failed) return;
    if (_bytes.length + chunk.length > limit) {
      overflowed = true;
      onOverflow();
      unawaited(cancel());
      return;
    }
    _bytes.add(chunk);
  }

  Future<void> cancel() {
    final subscription = _subscription;
    _subscription = null;
    _complete();
    if (subscription == null) return _cancelling ?? Future<void>.value();
    return _cancelling ??= _cancelSubscription(subscription);
  }

  static Future<void> _cancelSubscription(
    StreamSubscription<List<int>> subscription,
  ) async {
    try {
      await subscription.cancel();
    } on Object {
      // The pipe is going away with the process.
    }
  }

  void _complete() {
    if (!_done.isCompleted) _done.complete(_bytes.takeBytes());
  }

  Future<Uint8List> get result => _done.future;
}
