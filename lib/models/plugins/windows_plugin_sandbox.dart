import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'model_plugin_transport.dart';
import 'node_release.dart';

const _helperName = 'baocode-plugin-sandbox.exe';
const _packageFileNames = ['package.json', 'opencode.mjs', 'index.mjs'];
const _sites = {'qoder', 'qoder-cn'};
final _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');
final _versionPattern = RegExp(r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$');
final _windowsDrivePath = RegExp(r'^[A-Za-z]:[\\/]');
final _windowsPathIllegal = RegExp(r'[<>"|?*]');
final _windowsReservedSegment = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?$',
  caseSensitive: false,
);

/// A Windows sandbox launch could not be prepared. The caller must treat this
/// as a failed preflight and must not fall back to running Node directly.
class WindowsPluginSandboxException implements Exception {
  const WindowsPluginSandboxException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The fixed helper location beside the installed application executable.
@visibleForTesting
String windowsPluginSandboxHelperPath(String resolvedExecutable) {
  final context = p.windows;
  return context.join(context.dirname(resolvedExecutable), _helperName);
}

/// Whether the fixed helper exists beside this executable as a regular file.
bool get windowsPluginSandboxHelperAvailable {
  final path = windowsPluginSandboxHelperPath(Platform.resolvedExecutable);
  return FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.file;
}

/// Builds the fixed five arguments the helper accepts, in order: runtime
/// executable, host script, reviewed package directory, version, site.
/// Exposed only so offline tests can verify validation and argument order.
@visibleForTesting
List<String> buildWindowsPluginSandboxArguments({
  required String runtimePath,
  required String hostPath,
  required String packageDir,
  required String version,
  required String site,
}) {
  if (!_sites.contains(site)) {
    throw const WindowsPluginSandboxException(
      'Unsupported plugin site; expected qoder or qoder-cn.',
    );
  }
  if (!_versionPattern.hasMatch(version)) {
    throw const WindowsPluginSandboxException(
      'The plugin version must be major.minor.patch.',
    );
  }
  final runtime = _requireAbsoluteWindowsPath(
    runtimePath,
    'runtime.executable',
  );
  final host = _requireAbsoluteWindowsPath(hostPath, 'hostPath');
  final package = _requireAbsoluteWindowsPath(packageDir, 'packageDir');
  return [runtime, host, package, version, site];
}

/// Launches the plugin host on Windows inside an AppContainer with Node's
/// permission model enabled.
///
/// By default only `baocode-plugin-sandbox.exe` beside the installed
/// application executable is started, with no shell, an explicit minimal
/// environment and the five fixed arguments from the verified process spec.
/// The helper validates every input, copies only the approved package files
/// into a fresh private directory, verifies the copied Node executable against
/// the pinned [NodeRelease] SHA-256 and applies OS isolation. On any failure
/// [launch] throws [WindowsPluginSandboxException]; it never falls back to a
/// bare Node process.
///
/// The helper creates a temporary random AppContainer profile for each launch,
/// uses only the profile it just created, and deletes it by RAII after the
/// sandboxed child exits or launch fails. If the helper itself is terminated
/// before cleanup, a `BaoCodePlugin` profile with a random suffix can remain;
/// the fixed five-argument contract exposes no profile identifier, and the
/// Dart launcher must not sweep profiles globally because that could affect a
/// concurrent run. Normal close and failure paths are cleaned by the helper.
///
/// Boundaries: this is the offline preflight launcher, not a sandbox for
/// hostile code. Kernel, OS sandbox or AppContainer flaws are out of scope.
/// Package digest approval happens in the caller.
class WindowsPluginSandbox implements ModelPluginLauncher {
  WindowsPluginSandbox()
    : _helperPath = windowsPluginSandboxHelperPath(Platform.resolvedExecutable);

  @visibleForTesting
  WindowsPluginSandbox.forTesting(String helperPath) : _helperPath = helperPath;

  final String _helperPath;

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    final release = _requireWindowsRelease();
    final arguments = buildWindowsPluginSandboxArguments(
      runtimePath: spec.nodeExecutable,
      hostPath: spec.hostScriptPath,
      packageDir: spec.packageDirectory,
      version: spec.packageVersion,
      site: spec.site.wireName,
    );
    final helper = _requireHelper(_helperPath);
    final workDirectory = _requireDirectory(
      spec.workingDirectory,
      'workingDirectory',
    );
    _validateFiles(
      hostPath: arguments[1],
      packageDir: arguments[2],
      runtimePath: arguments[0],
    );
    await _verifyRuntimeDigest(arguments[0], release);
    _validateFiles(
      hostPath: arguments[1],
      packageDir: arguments[2],
      runtimePath: arguments[0],
    );
    final environment = <String, String>{
      'SystemRoot': _windowsRoot(),
      'TEMP': workDirectory,
      'TMP': workDirectory,
    };
    try {
      final process = await Process.start(
        helper,
        arguments,
        workingDirectory: workDirectory,
        environment: environment,
        includeParentEnvironment: false,
        runInShell: false,
      );
      return ModelPluginProcess.fromProcess(process);
    } on ProcessException catch (error) {
      throw WindowsPluginSandboxException(
        'Could not start the Windows plugin sandbox helper: ${error.message}',
      );
    }
  }
}

NodeRelease _requireWindowsRelease() {
  if (!Platform.isWindows) {
    throw const WindowsPluginSandboxException(
      'The Windows plugin sandbox is only available on Windows.',
    );
  }
  final release = NodeRelease.forAbi(Abi.current());
  if (release == null || release.os != 'windows') {
    throw const WindowsPluginSandboxException(
      'The Windows plugin sandbox requires Windows x64 or arm64.',
    );
  }
  return release;
}

String _requireAbsoluteWindowsPath(String value, String label) {
  if (_controlCharacters.hasMatch(value)) {
    throw WindowsPluginSandboxException('$label contains control characters.');
  }
  if (value.isEmpty || !_windowsDrivePath.hasMatch(value)) {
    throw WindowsPluginSandboxException(
      '$label must be an absolute Windows drive path.',
    );
  }
  final body = value.substring(3);
  if (body.contains(':') || _windowsPathIllegal.hasMatch(body)) {
    throw WindowsPluginSandboxException(
      '$label contains characters that are not allowed in a Windows path.',
    );
  }
  final rawBody = body.replaceAll('/', '\\');
  final trimmed = rawBody.replaceAll(RegExp(r'\\+$'), '');
  if (trimmed.isEmpty) {
    throw WindowsPluginSandboxException('$label must not be a drive root.');
  }
  for (final segment in trimmed.split('\\')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw WindowsPluginSandboxException(
        '$label must not contain empty or relative segments.',
      );
    }
    if (segment.endsWith('.') || segment.endsWith(' ')) {
      throw WindowsPluginSandboxException(
        '$label must not contain segments ending with a dot or space.',
      );
    }
    if (_windowsReservedSegment.hasMatch(segment)) {
      throw WindowsPluginSandboxException(
        '$label must not contain reserved device names.',
      );
    }
  }
  final context = p.windows;
  var normalized = context.normalize(value);
  while (normalized.length > 3 && normalized.endsWith('\\')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (context.rootPrefix(normalized) == normalized) {
    throw WindowsPluginSandboxException('$label must not be a drive root.');
  }
  return normalized;
}

String _requireHelper(String path) {
  final normalized = _requireAbsoluteWindowsPath(path, 'Helper path');
  if (p.windows.basename(normalized).toLowerCase() != _helperName) {
    throw WindowsPluginSandboxException(
      'The Windows plugin sandbox helper must be named $_helperName: '
      '$normalized',
    );
  }
  final type = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw WindowsPluginSandboxException(
      'The Windows plugin sandbox helper was not found: $normalized',
    );
  }
  if (type == FileSystemEntityType.link) {
    throw WindowsPluginSandboxException(
      'The Windows plugin sandbox helper must be a regular file, not a '
      'symbolic link: $normalized',
    );
  }
  if (type != FileSystemEntityType.file) {
    throw WindowsPluginSandboxException(
      'The Windows plugin sandbox helper is not a regular file: $normalized',
    );
  }
  return normalized;
}

String _requireRegularFile(String path, String label) {
  final normalized = _requireAbsoluteWindowsPath(path, label);
  final type = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw WindowsPluginSandboxException('$label does not exist: $normalized');
  }
  if (type == FileSystemEntityType.link) {
    throw WindowsPluginSandboxException(
      '$label must be a regular file, not a symbolic link: $normalized',
    );
  }
  if (type != FileSystemEntityType.file) {
    throw WindowsPluginSandboxException(
      '$label must be a regular file: $normalized',
    );
  }
  return normalized;
}

String _requireDirectory(String path, String label) {
  final normalized = _requireAbsoluteWindowsPath(path, label);
  final type = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw WindowsPluginSandboxException('$label does not exist: $normalized');
  }
  if (type == FileSystemEntityType.link) {
    throw WindowsPluginSandboxException(
      '$label must be a directory, not a symbolic link: $normalized',
    );
  }
  if (type != FileSystemEntityType.directory) {
    throw WindowsPluginSandboxException(
      '$label must be a directory: $normalized',
    );
  }
  return normalized;
}

({String host, String packageRoot, String runtime}) _validateFiles({
  required String hostPath,
  required String packageDir,
  required String runtimePath,
}) {
  final host = _requireRegularFile(hostPath, 'Host script');
  final packageRoot = _requireDirectory(packageDir, 'packageDir');
  for (final name in _packageFileNames) {
    _requireRegularFile(
      p.windows.join(packageRoot, name),
      'Package file $name',
    );
  }
  final runtime = _requireRegularFile(runtimePath, 'Node runtime');
  return (host: host, packageRoot: packageRoot, runtime: runtime);
}

Future<void> _verifyRuntimeDigest(String path, NodeRelease release) async {
  final String digest;
  try {
    digest = (await sha256.bind(File(path).openRead()).first).toString();
  } on FileSystemException catch (error) {
    throw WindowsPluginSandboxException(
      'Could not verify the Node runtime SHA-256: ${error.message}',
    );
  }
  if (digest.toLowerCase() != release.executableSha256.toLowerCase()) {
    throw WindowsPluginSandboxException(
      'The Node runtime SHA-256 does not match the pinned '
      '${release.platformKey} ${release.version} executable.',
    );
  }
}

String _windowsRoot() {
  for (final key in const ['SystemRoot', 'WINDIR']) {
    final value = Platform.environment[key];
    if (value == null || value.isEmpty) continue;
    try {
      return _requireAbsoluteWindowsPath(value, 'SystemRoot');
    } on WindowsPluginSandboxException {
      continue;
    }
  }
  return r'C:\Windows';
}
