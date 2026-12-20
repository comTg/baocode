import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'node_release.dart';
import 'node_runtime.dart';

const _defaultBwrapPath = '/usr/bin/bwrap';
const _hostGuestPath = '/host/host.mjs';
const _runtimeGuestPath = '/runtime/node';
const _pluginGuestPath = '/plugin';
const _workGuestPath = '/work';
const _packageFileNames = ['package.json', 'opencode.mjs', 'index.mjs'];
const _sites = {'qoder', 'qoder-cn'};
const _requiredLibraries = [
  'libdl.so.2',
  'libstdc++.so.6',
  'libm.so.6',
  'libgcc_s.so.1',
  'libpthread.so.0',
  'libc.so.6',
];
final _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');
final _versionPattern = RegExp(r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$');

/// A bubblewrap launch could not be prepared. The caller must treat this as a
/// failed preflight and must not fall back to running Node directly.
class LinuxPluginSandboxException implements Exception {
  const LinuxPluginSandboxException(this.message);

  final String message;

  @override
  String toString() => message;
}

enum _LinuxArch { x64, arm64 }

/// A read-only bind from a host system file to its sandbox path.
@visibleForTesting
class LinuxPluginSystemBind {
  const LinuxPluginSystemBind({
    required this.sourcePath,
    required this.guestPath,
  });

  final String sourcePath;
  final String guestPath;
}

/// Launches the plugin host on Linux inside bubblewrap with Node's permission
/// model enabled.
///
/// Every precondition is checked before a process starts: Linux x64/arm64
/// glibc, `/usr/bin/bwrap` (never configurable outside tests), the runtime
/// executable and `packageDir` being regular files/directories rather than
/// links, the runtime executable matching the pinned [NodeRelease] SHA-256
/// with the file checks repeated afterwards, a trusted `host.mjs`, a verified
/// package directory whose three files are regular and not links, and a
/// supported site with a plain `major.minor.patch` version. On any failure
/// [start] throws; it never falls back to a bare Node process.
///
/// Boundaries: this is the offline preflight launcher, not a sandbox for
/// hostile code. It relies on bubblewrap, explicit user and network namespace
/// unsharing, permitted unprivileged user namespaces and the host's system
/// libraries; kernel or bubblewrap flaws are out of scope. If bubblewrap
/// cannot start or exits during setup, the caller detects that during the host
/// handshake. Only `package.json`, `opencode.mjs` and `index.mjs` from
/// `packageDir` are mapped.
class LinuxPluginSandbox {
  LinuxPluginSandbox() : _bwrapPath = _defaultBwrapPath;

  @visibleForTesting
  LinuxPluginSandbox.forTesting([this._bwrapPath = _defaultBwrapPath]);

  final String _bwrapPath;

  Future<Process> start({
    required NodeRuntimeFound runtime,
    required String hostPath,
    required String packageDir,
    required String version,
    required String site,
  }) async {
    final arch = _requireArch();
    final release = NodeRelease.forAbi(Abi.current());
    if (release == null || release.os != 'linux') {
      throw const LinuxPluginSandboxException(
        'The Linux plugin sandbox has no pinned Node release for this target.',
      );
    }
    _requireSite(site);
    _requireVersion(version);
    final hostSource = _requireAbsolutePath(hostPath, 'hostPath');
    final packageSource = _requireAbsolutePath(packageDir, 'packageDir');
    final runtimeSource = _requireAbsolutePath(
      runtime.executable,
      'runtime.executable',
    );
    _requireBubblewrap(_bwrapPath);

    _validateFiles(
      hostPath: hostSource,
      packageDir: packageSource,
      runtimePath: runtimeSource,
    );
    await _verifyRuntimeDigest(runtimeSource, release);
    final files = _validateFiles(
      hostPath: hostSource,
      packageDir: packageSource,
      runtimePath: runtimeSource,
    );
    final systemBinds = _resolveSystemBinds(arch);
    final arguments = buildLinuxPluginSandboxArguments(
      hostPath: files.host,
      packageDir: files.packageRoot,
      runtimePath: files.runtime,
      version: version,
      site: site,
      systemBinds: systemBinds,
    );
    try {
      return await Process.start(
        _bwrapPath,
        arguments,
        workingDirectory: '/',
        environment: const <String, String>{},
        includeParentEnvironment: false,
        runInShell: false,
      );
    } on ProcessException catch (error) {
      throw LinuxPluginSandboxException(
        'Could not start bubblewrap at $_bwrapPath: ${error.message}',
      );
    }
  }
}

/// Builds the exact bubblewrap invocation. Exposed only so offline tests can
/// verify the restricted flags, binds and Node arguments.
@visibleForTesting
List<String> buildLinuxPluginSandboxArguments({
  required String hostPath,
  required String packageDir,
  required String runtimePath,
  required String version,
  required String site,
  required List<LinuxPluginSystemBind> systemBinds,
}) {
  final binds = <LinuxPluginSystemBind>[
    LinuxPluginSystemBind(sourcePath: hostPath, guestPath: _hostGuestPath),
    for (final name in _packageFileNames)
      LinuxPluginSystemBind(
        sourcePath: p.posix.join(packageDir, name),
        guestPath: '$_pluginGuestPath/$name',
      ),
    LinuxPluginSystemBind(
      sourcePath: runtimePath,
      guestPath: _runtimeGuestPath,
    ),
    ...systemBinds,
  ];
  return [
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
    _workGuestPath,
    '--chdir',
    _workGuestPath,
    for (final bind in binds) ...['--ro-bind', bind.sourcePath, bind.guestPath],
    _runtimeGuestPath,
    '--permission',
    '--allow-fs-read=/host',
    '--allow-fs-read=/plugin',
    _hostGuestPath,
    _pluginGuestPath,
    version,
    site,
  ];
}

_LinuxArch _requireArch() {
  if (!Platform.isLinux) {
    throw const LinuxPluginSandboxException(
      'The Linux plugin sandbox is only available on Linux.',
    );
  }
  return switch (Abi.current()) {
    Abi.linuxX64 => _LinuxArch.x64,
    Abi.linuxArm64 => _LinuxArch.arm64,
    _ => throw const LinuxPluginSandboxException(
      'The Linux plugin sandbox requires Linux x64 or arm64.',
    ),
  };
}

void _requireSite(String site) {
  if (!_sites.contains(site)) {
    throw const LinuxPluginSandboxException(
      'Unsupported plugin site; expected qoder or qoder-cn.',
    );
  }
}

void _requireVersion(String version) {
  if (!_versionPattern.hasMatch(version)) {
    throw const LinuxPluginSandboxException(
      'The plugin version must be major.minor.patch.',
    );
  }
}

String _requireAbsolutePath(String value, String label) {
  if (_controlCharacters.hasMatch(value)) {
    throw LinuxPluginSandboxException('$label contains control characters.');
  }
  if (!p.posix.isAbsolute(value)) {
    throw LinuxPluginSandboxException('$label must be an absolute path.');
  }
  return p.posix.normalize(value);
}

void _requireBubblewrap(String path) {
  final normalized = _requireAbsolutePath(path, 'bubblewrap path');
  final type = FileSystemEntity.typeSync(normalized, followLinks: true);
  if (type == FileSystemEntityType.notFound) {
    throw LinuxPluginSandboxException(
      'The Linux plugin sandbox requires bubblewrap at $normalized, '
      'but it was not found.',
    );
  }
  if (type != FileSystemEntityType.file) {
    throw LinuxPluginSandboxException(
      'Bubblewrap is not a regular file: $normalized',
    );
  }
  if ((FileStat.statSync(normalized).mode & 0x49) == 0) {
    throw LinuxPluginSandboxException(
      'Bubblewrap is not executable: $normalized',
    );
  }
}

String _requireRegularFile(String path, String label) {
  final normalized = _requireAbsolutePath(path, label);
  final type = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw LinuxPluginSandboxException('$label does not exist: $normalized');
  }
  if (type == FileSystemEntityType.link) {
    throw LinuxPluginSandboxException(
      '$label must be a regular file, not a symbolic link: $normalized',
    );
  }
  if (type != FileSystemEntityType.file) {
    throw LinuxPluginSandboxException(
      '$label must be a regular file: $normalized',
    );
  }
  return normalized;
}

String _requireDirectory(String path, String label) {
  final normalized = _requireAbsolutePath(path, label);
  final type = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw LinuxPluginSandboxException('$label does not exist: $normalized');
  }
  if (type == FileSystemEntityType.link) {
    throw LinuxPluginSandboxException(
      '$label must be a directory, not a symbolic link: $normalized',
    );
  }
  if (type != FileSystemEntityType.directory) {
    throw LinuxPluginSandboxException(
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
    _requireRegularFile(p.posix.join(packageRoot, name), 'Package file $name');
  }
  final runtime = _requireRegularFile(runtimePath, 'Node runtime');
  return (host: host, packageRoot: packageRoot, runtime: runtime);
}

Future<void> _verifyRuntimeDigest(String path, NodeRelease release) async {
  final String digest;
  try {
    digest = (await sha256.bind(File(path).openRead()).first).toString();
  } on FileSystemException catch (error) {
    throw LinuxPluginSandboxException(
      'Could not verify the Node runtime SHA-256: ${error.message}',
    );
  }
  if (digest.toLowerCase() != release.executableSha256.toLowerCase()) {
    throw LinuxPluginSandboxException(
      'The Node runtime SHA-256 does not match the pinned '
      '${release.platformKey} ${release.version} executable.',
    );
  }
}

List<LinuxPluginSystemBind> _resolveSystemBinds(_LinuxArch arch) {
  final (loaderGuest, loaderSources, libraryDirs) = switch (arch) {
    _LinuxArch.x64 => (
      '/lib64/ld-linux-x86-64.so.2',
      const [
        '/lib64/ld-linux-x86-64.so.2',
        '/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2',
        '/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2',
        '/usr/lib64/ld-linux-x86-64.so.2',
        '/lib/ld-linux-x86-64.so.2',
        '/usr/lib/ld-linux-x86-64.so.2',
      ],
      const [
        '/lib/x86_64-linux-gnu',
        '/usr/lib/x86_64-linux-gnu',
        '/lib64',
        '/usr/lib64',
        '/lib',
        '/usr/lib',
      ],
    ),
    _LinuxArch.arm64 => (
      '/lib/ld-linux-aarch64.so.1',
      const [
        '/lib/ld-linux-aarch64.so.1',
        '/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1',
        '/lib64/ld-linux-aarch64.so.1',
        '/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1',
        '/usr/lib64/ld-linux-aarch64.so.1',
        '/usr/lib/ld-linux-aarch64.so.1',
      ],
      const [
        '/lib/aarch64-linux-gnu',
        '/usr/lib/aarch64-linux-gnu',
        '/lib64',
        '/usr/lib64',
        '/lib',
        '/usr/lib',
      ],
    ),
  };
  final binds = <LinuxPluginSystemBind>[];
  final loader = _findSystemFile(loaderSources);
  if (loader == null) {
    throw LinuxPluginSandboxException(
      'The Linux plugin sandbox could not find the dynamic loader '
      '$loaderGuest.',
    );
  }
  binds.add(LinuxPluginSystemBind(sourcePath: loader, guestPath: loaderGuest));
  for (final name in _requiredLibraries) {
    String? source;
    String? guest;
    for (final directory in libraryDirs) {
      final candidate = p.posix.join(directory, name);
      final found = _findSystemFile([candidate]);
      if (found != null) {
        source = found;
        guest = candidate;
        break;
      }
    }
    if (source == null || guest == null) {
      throw LinuxPluginSandboxException(
        'The Linux plugin sandbox is missing a required system library: $name.',
      );
    }
    binds.add(LinuxPluginSystemBind(sourcePath: source, guestPath: guest));
  }
  return binds;
}

String? _findSystemFile(List<String> candidates) {
  for (final candidate in candidates) {
    if (!p.posix.isAbsolute(candidate)) continue;
    try {
      if (!FileSystemEntity.isFileSync(candidate)) continue;
      final resolved = p.posix.normalize(
        File(candidate).resolveSymbolicLinksSync(),
      );
      if (FileSystemEntity.isFileSync(resolved)) return resolved;
    } on FileSystemException {
      continue;
    }
  }
  return null;
}
