import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;

import 'node_settings.dart';

export 'node_settings.dart';

/// How long a runtime probe may run.
const nodeProbeTimeout = Duration(seconds: 3);

/// The most a probe may write to stdout or stderr.
const nodeProbeMaxOutputBytes = 64 * 1024;

/// Group- or world-write permission bits on POSIX.
const _groupOrOtherWrite = 0x12;

enum NodeOs { windows, macos, linux }

enum NodeArch { x64, arm64 }

/// The desktop platform a Node runtime has to match.
class NodeTarget {
  const NodeTarget({required this.os, required this.arch});

  factory NodeTarget.current() {
    final os = switch ((
      Platform.isWindows,
      Platform.isMacOS,
      Platform.isLinux,
    )) {
      (true, _, _) => NodeOs.windows,
      (_, true, _) => NodeOs.macos,
      (_, _, true) => NodeOs.linux,
      _ => throw UnsupportedError(
        'Unsupported platform: ${Platform.operatingSystem}',
      ),
    };
    final abi = Abi.current();
    final arch = switch (abi) {
      Abi.windowsX64 || Abi.linuxX64 || Abi.macosX64 => NodeArch.x64,
      Abi.windowsArm64 || Abi.linuxArm64 || Abi.macosArm64 => NodeArch.arm64,
      _ => throw UnsupportedError('Unsupported architecture: $abi'),
    };
    return NodeTarget(os: os, arch: arch);
  }

  final NodeOs os;
  final NodeArch arch;

  bool get isWindows => os == NodeOs.windows;

  String get executableName => isWindows ? 'node.exe' : 'node';

  String get nodePlatform => switch (os) {
    NodeOs.windows => 'win32',
    NodeOs.macos => 'darwin',
    NodeOs.linux => 'linux',
  };

  String get nodeArch => arch.name;

  p.Context get pathContext => isWindows ? p.windows : p.posix;
}

/// A Node release version as `major.minor.patch`.
class NodeVersion {
  const NodeVersion(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;

  static final _pattern = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)$');

  static NodeVersion? tryParse(String value) {
    final match = _pattern.firstMatch(value.trim());
    if (match == null) return null;
    return NodeVersion(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  bool isAtLeast(NodeVersion other) => compareTo(other) >= 0;

  int compareTo(NodeVersion other) => major != other.major
      ? major.compareTo(other.major)
      : minor != other.minor
      ? minor.compareTo(other.minor)
      : patch.compareTo(other.patch);

  @override
  String toString() => '$major.$minor.$patch';
}

/// Which Node releases may run the plugin host. The default floor is the
/// currently reviewed release; callers can lower it with their own policy.
class NodeRuntimePolicy {
  const NodeRuntimePolicy({
    this.supportedMajors = const {24},
    this.minimumVersion = const NodeVersion(24, 24, 0),
  });

  final Set<int> supportedMajors;
  final NodeVersion minimumVersion;

  bool allows(NodeVersion version) =>
      supportedMajors.contains(version.major) &&
      version.isAtLeast(minimumVersion);

  String get description {
    final majors = (supportedMajors.toList()..sort()).join('/');
    return 'Node $majors, $minimumVersion or newer';
  }
}

/// What the bundled probe reports about a candidate, before policy checks.
class NodeProbeReport {
  const NodeProbeReport({
    required this.version,
    required this.platform,
    required this.arch,
    this.esm = false,
    this.fetch = false,
    this.webStreams = false,
    this.permission = false,
    this.builtins = false,
  });

  final String version;
  final String platform;
  final String arch;
  final bool esm;
  final bool fetch;
  final bool webStreams;
  final bool permission;
  final bool builtins;
}

/// Runs the probe against a canonical absolute executable path.
typedef NodeProbe = Future<NodeProbeReport> Function(String executable);

/// Returns null when [realPath] is trusted, otherwise why it is not.
typedef NodeTrustCheck = Future<String?> Function(String realPath);

class NodeProbeException implements Exception {
  const NodeProbeException(this.message);

  final String message;

  @override
  String toString() => message;
}

enum NodeRuntimeSource { preferred, custom, system, managed, downloaded }

enum NodeFailureKind {
  notFound,
  rejected,
  untrusted,
  probeFailed,
  incompatible,
  changed,
  needsDownload,
  managedFailed,
  installFailed,
}

class NodeFailure {
  const NodeFailure({
    required this.kind,
    required this.message,
    this.source,
    this.path,
  });

  final NodeFailureKind kind;
  final String message;
  final NodeRuntimeSource? source;
  final String? path;

  @override
  String toString() => 'NodeFailure(${kind.name}: $message)';
}

sealed class NodeResolution {
  const NodeResolution();
}

/// A usable Node runtime: its source, canonical absolute path and version.
/// [failures] keeps diagnostics from earlier candidates that were skipped.
class NodeRuntimeFound extends NodeResolution {
  NodeRuntimeFound({
    required this.source,
    required this.executable,
    required this.version,
    List<NodeFailure> failures = const [],
  }) : failures = List.unmodifiable(failures);

  final NodeRuntimeSource source;

  /// The canonical, real absolute path that was verified and probed.
  final String executable;

  final String version;
  final List<NodeFailure> failures;
}

/// No usable runtime. [failures] keeps each candidate's reason; [needsInstall]
/// says a managed runtime has to be installed to proceed.
class NodeRuntimeUnavailable extends NodeResolution {
  NodeRuntimeUnavailable({
    required this.mode,
    required List<NodeFailure> failures,
    this.needsInstall = false,
  }) : failures = List.unmodifiable(failures);

  final NodeMode mode;
  final List<NodeFailure> failures;
  final bool needsInstall;

  /// Nothing that could be probed was found.
  bool get noCandidates =>
      failures.isNotEmpty &&
      failures.every((failure) => failure.kind == NodeFailureKind.notFound);

  /// At least one candidate was probed and failed or was incompatible.
  bool get probeFailed => failures.any(
    (failure) =>
        failure.kind == NodeFailureKind.probeFailed ||
        failure.kind == NodeFailureKind.incompatible,
  );

  String get reason => failures.map((failure) => failure.message).join('; ');
}

typedef _Snapshot = ({
  FileSystemEntityType type,
  int size,
  int modified,
  int changed,
  int mode,
  String path,
});

/// Resolves a local Node runtime for the plugin host, following the desktop
/// rules: `auto` tries a preferred path, system Node, verified managed Node,
/// then an authorized managed download; `system` probes system candidates
/// only; `managed` uses managed Node only; `custom` pins one absolute path.
/// Failures never fall back to a bare `node` or an unverified candidate.
class NodeRuntimeResolver {
  NodeRuntimeResolver({
    Map<String, Object?> settings = const {},
    Map<String, String>? environment,
    NodeTarget? target,
    this.policy = const NodeRuntimePolicy(),
    Set<String> approvedSha256 = const {},
    NodeTrustCheck? verifyTrust,
    NodeProbe? probe,
    Future<String?> Function()? installed,
    Future<String> Function()? install,
    this.allowDownload = false,
    this.projectDirectories = const [],
    List<String>? temporaryDirectories,
    List<String>? systemDirectories,
    String? selfExecutable,
  }) : preferences = NodeRuntimeSettings.fromMap(settings),
       _environment = environment ?? Map.of(Platform.environment),
       _target = target ?? NodeTarget.current(),
       _verifyTrust = verifyTrust ?? _approvedSha256Trust(approvedSha256),
       _probe = probe ?? probeNodeExecutable,
       _installed = installed ?? _defaultInstalled,
       _install = install ?? _defaultInstall,
       _temporaryDirectoryOverrides = temporaryDirectories,
       _systemDirectoryOverrides = systemDirectories,
       _selfExecutable = selfExecutable ?? Platform.resolvedExecutable;

  final NodeRuntimeSettings preferences;
  final bool allowDownload;
  final NodeRuntimePolicy policy;
  final List<String> projectDirectories;
  final Map<String, String> _environment;
  final NodeTarget _target;
  final NodeTrustCheck _verifyTrust;
  final NodeProbe _probe;
  final Future<String?> Function() _installed;
  final Future<String> Function() _install;
  final List<String>? _temporaryDirectoryOverrides;
  final List<String>? _systemDirectoryOverrides;
  final String _selfExecutable;

  p.Context get _paths => _target.pathContext;
  bool get _windows => _target.isWindows;

  static final _scriptName = RegExp(
    r'\.(cmd|bat|ps1|sh|bash|zsh|js|mjs|cjs|vbs|wsf|py|lnk)$',
    caseSensitive: false,
  );
  static final _controlChars = RegExp(r'[\x00-\x1f]');
  static final _windowsDrivePath = RegExp(r'^[A-Za-z]:[\\/]');
  static const _maxScannedVersions = 64;

  late final List<String> _temporaryRoots = _roots(
    _temporaryDirectoryOverrides ?? _defaultTemporaryDirectories(),
  );
  late final List<String> _projectRoots = _roots(projectDirectories);
  late final String _selfCanonical = _canonicalRoot(_selfExecutable);

  /// Resolves a runtime now. No result is cached across calls: file identity,
  /// trust and the probe are checked again every time.
  Future<NodeResolution> resolve() async {
    final mode = preferences.mode;
    final failures = <NodeFailure>[];
    final seen = <String>{};
    switch (mode) {
      case NodeMode.custom:
        final raw = preferences.path;
        if (raw == null) {
          failures.add(
            const NodeFailure(
              kind: NodeFailureKind.rejected,
              message: 'No Node path is set in modelPlugins.nodePath.',
            ),
          );
          return NodeRuntimeUnavailable(mode: mode, failures: failures);
        }
        return await _evaluate(raw, NodeRuntimeSource.custom, seen, failures) ??
            NodeRuntimeUnavailable(mode: mode, failures: failures);
      case NodeMode.system:
        return await _trySystem(seen, failures) ??
            NodeRuntimeUnavailable(mode: mode, failures: failures);
      case NodeMode.managed:
        return _tryManaged(mode, seen, failures);
      case NodeMode.auto:
        if (preferences.path case final preferred?) {
          final found = await _evaluate(
            preferred,
            NodeRuntimeSource.preferred,
            seen,
            failures,
          );
          if (found != null) return found;
        }
        return await _trySystem(seen, failures) ??
            await _tryManaged(mode, seen, failures);
    }
  }

  /// Asks for a fresh check, as Settings → Plugins → recheck does.
  Future<NodeResolution> recheck() => resolve();

  Future<NodeRuntimeFound?> _trySystem(
    Set<String> seen,
    List<NodeFailure> failures,
  ) async {
    await for (final raw in _systemCandidates()) {
      final found = await _evaluate(
        raw,
        NodeRuntimeSource.system,
        seen,
        failures,
        recordMissing: false,
      );
      if (found != null) return found;
    }
    if (!failures.any((f) => f.source == NodeRuntimeSource.system)) {
      failures.add(
        const NodeFailure(
          kind: NodeFailureKind.notFound,
          source: NodeRuntimeSource.system,
          message:
              'No Node executable found on PATH or common install locations.',
        ),
      );
    }
    return null;
  }

  Future<NodeResolution> _tryManaged(
    NodeMode mode,
    Set<String> seen,
    List<NodeFailure> failures,
  ) async {
    NodeRuntimeUnavailable unavailable() => NodeRuntimeUnavailable(
      mode: mode,
      failures: failures,
      needsInstall: true,
    );
    NodeRuntimeUnavailable fail(
      NodeFailureKind kind,
      NodeRuntimeSource source,
      String message,
    ) {
      failures.add(NodeFailure(kind: kind, source: source, message: message));
      return unavailable();
    }

    String? installed;
    Object? checkError;
    try {
      installed = await _installed();
    } on Object catch (error) {
      checkError = error;
    }
    if (checkError != null) {
      failures.add(
        NodeFailure(
          kind: NodeFailureKind.managedFailed,
          source: NodeRuntimeSource.managed,
          message: 'Could not check the managed Node runtime: $checkError',
        ),
      );
    } else if (installed != null && installed.trim().isNotEmpty) {
      if (await _evaluate(installed, NodeRuntimeSource.managed, seen, failures)
          case final found?) {
        return found;
      }
    } else {
      failures.add(
        const NodeFailure(
          kind: NodeFailureKind.notFound,
          source: NodeRuntimeSource.managed,
          message: 'No managed Node runtime is installed.',
        ),
      );
    }

    if (!allowDownload) {
      return fail(
        NodeFailureKind.needsDownload,
        NodeRuntimeSource.managed,
        'A managed Node runtime has to be installed; download is not authorized.',
      );
    }

    String target;
    try {
      target = await _install();
    } on Object catch (error) {
      return fail(
        NodeFailureKind.installFailed,
        NodeRuntimeSource.downloaded,
        'Managed Node installation failed: $error',
      );
    }
    if (target.trim().isEmpty) {
      return fail(
        NodeFailureKind.installFailed,
        NodeRuntimeSource.downloaded,
        'Managed Node installation returned no executable.',
      );
    }
    return await _evaluate(
          target,
          NodeRuntimeSource.downloaded,
          seen,
          failures,
        ) ??
        unavailable();
  }

  Future<NodeRuntimeFound?> _evaluate(
    String raw,
    NodeRuntimeSource source,
    Set<String> seen,
    List<NodeFailure> failures, {
    bool recordMissing = true,
  }) async {
    NodeRuntimeFound? fail(NodeFailureKind kind, String message) {
      failures.add(
        NodeFailure(kind: kind, source: source, path: raw, message: message),
      );
      return null;
    }

    final rawProblem = _rawPathProblem(raw);
    if (rawProblem != null) return fail(NodeFailureKind.rejected, rawProblem);

    final String real;
    try {
      real = _resolvedPath(await File(raw).resolveSymbolicLinks());
    } on FileSystemException catch (error) {
      if (!recordMissing) return null;
      final detail = error.message.trim();
      return fail(
        NodeFailureKind.notFound,
        'No Node executable at $raw${detail.isEmpty ? '' : ': $detail'}',
      );
    }
    if (!await FileSystemEntity.isFile(real)) {
      return fail(NodeFailureKind.rejected, 'Not a file: $raw');
    }
    final finalProblem = _finalPathProblem(real, raw);
    if (finalProblem != null) {
      return fail(NodeFailureKind.rejected, finalProblem);
    }

    final key = _windows ? real.toLowerCase() : real;
    if (!seen.add(key)) return null;

    final permission = await _posixPermissionProblem(real);
    if (permission != null) {
      return fail(NodeFailureKind.rejected, permission);
    }

    final before = await _snapshot(real);
    if (before == null) {
      return fail(
        NodeFailureKind.changed,
        'The Node executable disappeared while it was being checked.',
      );
    }
    if (!await _hasNativeHeader(real)) {
      return fail(
        NodeFailureKind.rejected,
        'Not a native Node executable: $real',
      );
    }

    final preTrust = await _checkTrust(real);
    if (preTrust != null) return fail(NodeFailureKind.untrusted, preTrust);
    if (await _changed(real, before, 'its trust was being checked')
        case final changed?) {
      return fail(NodeFailureKind.changed, changed);
    }

    final NodeProbeReport report;
    try {
      report = await _probe(real);
    } on Object catch (error) {
      return fail(NodeFailureKind.probeFailed, switch (error) {
        TimeoutException() => 'The Node probe timed out.',
        NodeProbeException(:final message) => message,
        _ => 'The Node probe failed: $error',
      });
    }
    if (await _changed(real, before, 'it was being probed')
        case final changed?) {
      return fail(NodeFailureKind.changed, changed);
    }

    final postTrust = await _checkTrust(real);
    if (postTrust != null) return fail(NodeFailureKind.untrusted, postTrust);
    if (await _changed(real, before, 'its trust was being checked')
        case final changed?) {
      return fail(NodeFailureKind.changed, changed);
    }

    final version = NodeVersion.tryParse(report.version);
    if (version == null) {
      return fail(
        NodeFailureKind.incompatible,
        'Unrecognised Node version: ${report.version}',
      );
    }
    if (!policy.allows(version)) {
      return fail(
        NodeFailureKind.incompatible,
        'Node $version is outside the supported policy (${policy.description}).',
      );
    }
    if (report.platform != _target.nodePlatform ||
        report.arch != _target.nodeArch) {
      return fail(
        NodeFailureKind.incompatible,
        'Node is for ${report.platform}/${report.arch}, not '
        '${_target.nodePlatform}/${_target.nodeArch}.',
      );
    }
    final missing = <String>[
      if (!report.esm) 'ESM',
      if (!report.fetch) 'Fetch',
      if (!report.webStreams) 'Web Streams',
      if (!report.permission) 'permissions',
      if (!report.builtins) 'built-ins',
    ];
    if (missing.isNotEmpty) {
      return fail(
        NodeFailureKind.incompatible,
        'Node $version lacks required capabilities: ${missing.join(', ')}.',
      );
    }
    return NodeRuntimeFound(
      source: source,
      executable: real,
      version: version.toString(),
      failures: failures,
    );
  }

  String? _rawPathProblem(String raw) {
    if (raw.isEmpty) return 'The path is empty.';
    final syntax = _absoluteSyntaxProblem(raw, raw);
    if (syntax != null) return syntax;
    final normalized = _paths.normalize(raw);
    return _locationProblem(normalized, raw) ?? _nameProblem(normalized, raw);
  }

  String? _finalPathProblem(String real, String raw) {
    final syntax = _absoluteSyntaxProblem(real, raw);
    if (syntax != null) return syntax;
    return _locationProblem(real, raw) ?? _nameProblem(real, raw);
  }

  String? _absoluteSyntaxProblem(String path, String raw) {
    if (_controlChars.hasMatch(path)) {
      return 'The path contains a control character: $raw';
    }
    if (_isUnc(path)) return 'UNC paths are not allowed: $raw';
    if (_windows) {
      if (!_windowsDrivePath.hasMatch(path)) {
        return _paths.isAbsolute(path)
            ? 'The Windows path must name a drive and folder: $raw'
            : 'The path is not absolute: $raw';
      }
    } else if (!_paths.isAbsolute(path)) {
      return 'The path is not absolute: $raw';
    }
    return null;
  }

  String _resolvedPath(String value) {
    var path = value;
    if (_windows && path.startsWith(r'\\?\')) {
      final rest = path.substring(4);
      if (_windowsDrivePath.hasMatch(rest)) path = rest;
    }
    return _paths.normalize(path);
  }

  bool _isUnc(String path) => path.startsWith(r'\\') || path.startsWith('//');

  String? _locationProblem(String path, String raw) {
    if (_hasNodeModulesSegment(path)) {
      return 'Paths inside node_modules are not allowed: $raw';
    }
    if (_isWithinAny(path, _temporaryRoots)) {
      return 'Paths in temporary directories are not allowed: $raw';
    }
    if (_isWithinAny(path, _projectRoots)) {
      return 'Paths inside a project directory are not allowed: $raw';
    }
    if (_samePath(path, _selfCanonical) || _samePath(path, _selfExecutable)) {
      return 'BaoCode itself cannot be used as Node: $raw';
    }
    return null;
  }

  String? _nameProblem(String path, String raw) {
    final name = _paths.basename(path);
    if (_scriptName.hasMatch(name)) return 'Scripts are not allowed: $raw';
    final wanted = _target.executableName;
    final matches = _windows
        ? name.toLowerCase() == wanted.toLowerCase()
        : name == wanted;
    if (!matches) return 'The executable must be named $wanted: $raw';
    return null;
  }

  Future<String?> _posixPermissionProblem(String real) async {
    if (_windows || Platform.isWindows) return null;
    try {
      final file = await FileStat.stat(real);
      if ((file.mode & _groupOrOtherWrite) != 0) {
        return 'The Node executable is writable by other users: $real';
      }
      final parentPath = _paths.dirname(real);
      final parent = await FileStat.stat(parentPath);
      if (parent.type != FileSystemEntityType.directory) {
        return 'The Node executable directory is unavailable: $parentPath';
      }
      if ((parent.mode & _groupOrOtherWrite) != 0) {
        return 'The Node executable directory is writable by other users: '
            '$parentPath';
      }
    } on FileSystemException catch (error) {
      return 'Could not check Node permissions: ${error.message}';
    }
    return null;
  }

  Future<String?> _checkTrust(String real) async {
    try {
      final problem = await _verifyTrust(real);
      if (problem == null) return null;
      return problem.isEmpty ? 'The Node executable is not trusted.' : problem;
    } on Object catch (error) {
      return 'The trust check failed: $error';
    }
  }

  Future<_Snapshot?> _snapshot(String path) async {
    try {
      final stat = await FileStat.stat(path);
      if (stat.type == FileSystemEntityType.notFound) return null;
      final resolved = _resolvedPath(await File(path).resolveSymbolicLinks());
      return (
        type: stat.type,
        size: stat.size,
        modified: stat.modified.microsecondsSinceEpoch,
        changed: stat.changed.microsecondsSinceEpoch,
        mode: stat.mode,
        path: _windows ? resolved.toLowerCase() : resolved,
      );
    } on FileSystemException {
      return null;
    }
  }

  Future<String?> _changed(
    String path,
    _Snapshot before,
    String whileDoing,
  ) async => await _snapshot(path) == before
      ? null
      : 'The Node executable changed while $whileDoing.';

  Future<bool> _hasNativeHeader(String path) async {
    RandomAccessFile? file;
    try {
      file = await File(path).open();
      final head = await file.read(4);
      if (_windows) {
        return head.length >= 2 && head[0] == 0x4d && head[1] == 0x5a;
      }
      if (head.length < 4) return false;
      final hex = head.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      return _target.os == NodeOs.linux
          ? hex == '7f454c46'
          : const {
              'feedface',
              'feedfacf',
              'cefaedfe',
              'cffaedfe',
              'cafebabe',
              'bebafeca',
              'cafebabf',
              'bfbafeca',
            }.contains(hex);
    } on FileSystemException {
      return false;
    } finally {
      await file?.close();
    }
  }

  bool _hasNodeModulesSegment(String path) => path
      .split(RegExp(r'[\\/]'))
      .any((s) => (_windows ? s.toLowerCase() : s) == 'node_modules');

  bool _samePath(String a, String b) {
    final left = _paths.normalize(a);
    final right = _paths.normalize(b);
    return _windows ? left.toLowerCase() == right.toLowerCase() : left == right;
  }

  bool _isWithinAny(String path, List<String> roots) =>
      roots.any((root) => _isWithin(path, root));

  bool _isWithin(String path, String root) {
    final child = _paths.normalize(path);
    final parent = _paths.normalize(root);
    final left = _windows ? child.toLowerCase() : child;
    final right = _windows ? parent.toLowerCase() : parent;
    if (left == right) return true;
    final separator = _windows ? r'\' : '/';
    final prefix = right.endsWith(separator) ? right : '$right$separator';
    return left.startsWith(prefix);
  }

  String _canonicalRoot(String path) {
    final normalized = _paths.normalize(path);
    try {
      return _paths.normalize(File(normalized).resolveSymbolicLinksSync());
    } on FileSystemException {
      return normalized;
    }
  }

  List<String> _roots(List<String> directories) => {
    for (final directory in directories)
      if (directory.isNotEmpty && _paths.isAbsolute(directory)) ...[
        _paths.normalize(directory),
        _canonicalRoot(_paths.normalize(directory)),
      ],
  }.toList();

  List<String> _defaultTemporaryDirectories() {
    final dirs = _windows
        ? [
            _env('TEMP'),
            _env('TMP'),
            r'C:\Windows\Temp',
            Directory.systemTemp.path,
          ]
        : [
            '/tmp',
            '/var/tmp',
            '/private/tmp',
            _env('TMPDIR'),
            Directory.systemTemp.path,
          ];
    return [
      for (final dir in dirs)
        if (dir != null && dir.isNotEmpty && _paths.isAbsolute(dir)) dir,
    ];
  }

  String? _env(String name) =>
      _environmentValue(_environment, name, windows: _windows);

  String? _environmentValue(
    Map<String, String> environment,
    String name, {
    required bool windows,
  }) {
    if (!windows) return environment[name];
    final upper = name.toUpperCase();
    for (final entry in environment.entries) {
      if (entry.key.toUpperCase() == upper) return entry.value;
    }
    return null;
  }

  String? _absoluteEnv(String name) {
    final value = _env(name);
    return value != null && value.isNotEmpty && _paths.isAbsolute(value)
        ? value
        : null;
  }

  Stream<String> _systemCandidates() async* {
    final node = _target.executableName;
    final pathValue = _env('PATH') ?? '';
    if (pathValue.isNotEmpty) {
      for (var entry in pathValue.split(_windows ? ';' : ':')) {
        if (_windows &&
            entry.length >= 2 &&
            entry.startsWith('"') &&
            entry.endsWith('"')) {
          entry = entry.substring(1, entry.length - 1);
        }
        if (entry.isEmpty || !_paths.isAbsolute(entry)) continue;
        yield _paths.join(entry, node);
      }
    }
    final dirs = <String>[
      ...(_systemDirectoryOverrides ?? _commonSystemDirectories()),
      ...await _nvmDirectories(),
    ];
    for (final dir in dirs) {
      if (dir.isEmpty || !_paths.isAbsolute(dir)) continue;
      yield _paths.join(dir, node);
    }
  }

  List<String> _commonSystemDirectories() {
    if (_windows) {
      return [
        for (final key in const [
          'ProgramFiles',
          'ProgramFiles(x86)',
          'ProgramW6432',
        ])
          if (_absoluteEnv(key) case final base?) _paths.join(base, 'nodejs'),
        if (_absoluteEnv('LOCALAPPDATA') case final local?)
          _paths.join(local, 'Programs', 'nodejs'),
      ];
    }
    return _target.os == NodeOs.macos
        ? const [
            '/opt/homebrew/bin',
            '/opt/homebrew/opt/node@24/bin',
            '/opt/homebrew/opt/node/bin',
            '/usr/local/bin',
            '/usr/local/opt/node@24/bin',
            '/usr/local/opt/node/bin',
            '/usr/bin',
          ]
        : const ['/usr/local/bin', '/usr/bin', '/bin', '/snap/bin'];
  }

  Future<List<String>> _nvmDirectories() async {
    final dirs = <String?>[?_absoluteEnv('NVM_BIN')];
    if (_windows) {
      dirs.addAll([?_absoluteEnv('NVM_SYMLINK')]);
      if (_absoluteEnv('NVM_HOME') case final home?) {
        dirs.addAll(await _versionedDirs(home));
      }
    } else if (_absoluteEnv('HOME') case final home?) {
      final root = _paths.join(home, '.nvm', 'versions', 'node');
      dirs.addAll([
        for (final version in await _versionedDirs(root))
          _paths.join(version, 'bin'),
      ]);
    }
    return dirs.whereType<String>().toList();
  }

  Future<List<String>> _versionedDirs(String root) async {
    final entries = <String>[];
    try {
      await for (final entry in Directory(root).list(followLinks: false)) {
        if (entry is! Directory) continue;
        entries.add(entry.path);
        if (entries.length >= _maxScannedVersions) break;
      }
    } on FileSystemException {
      return const [];
    }
    entries.sort((a, b) {
      final left = NodeVersion.tryParse(_paths.basename(a));
      final right = NodeVersion.tryParse(_paths.basename(b));
      if (left != null && right != null) return right.compareTo(left);
      if (left != null) return -1;
      if (right != null) return 1;
      return b.compareTo(a);
    });
    return entries;
  }
}

Future<String?> _defaultInstalled() async => null;

Future<String> _defaultInstall() async =>
    throw StateError('Managed Node installation is not configured.');

NodeTrustCheck _approvedSha256Trust(Set<String> approvedSha256) {
  final pattern = RegExp(r'^[0-9a-fA-F]{64}$');
  final approved = {
    for (final value in approvedSha256)
      if (pattern.hasMatch(value.trim())) value.trim().toLowerCase(),
  };
  return (realPath) async {
    if (approved.isEmpty) {
      return 'No approved Node SHA-256 digests are configured.';
    }
    final digest = (await sha256.bind(File(realPath).openRead()).first)
        .toString();
    if (!approved.contains(digest)) {
      return 'The Node executable SHA-256 ($digest) is not approved.';
    }
    return null;
  };
}

/// Runs the bundled probe with the absolute [executable], no shell, an empty
/// private working directory, a minimal environment, a 3 second limit and a
/// bounded output, without loading any user script.
Future<NodeProbeReport> probeNodeExecutable(String executable) async {
  final context = Platform.isWindows ? p.windows : p.posix;
  if (!context.isAbsolute(executable)) {
    throw const NodeProbeException(
      'The probe executable must be an absolute path.',
    );
  }
  final directory = await Directory.systemTemp.createTemp(
    'baocode-node-probe-',
  );
  try {
    return await _runProbe(executable, directory.path);
  } finally {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // Windows may still be releasing the handle; it is a throwaway folder.
    }
  }
}

void _killProbe(Process process) {
  try {
    process.kill(
      Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
    );
  } on Object {
    // The process may already have exited.
  }
}

Future<(Object?, Object?)> _settle(Future<Object?> future) async {
  try {
    return (await future, null);
  } on Object catch (error) {
    return (null, error);
  }
}

NodeProbeException _unexpectedProbe() =>
    const NodeProbeException('The Node probe gave an unexpected answer.');

Future<String> _readLimited(Process process, Stream<List<int>> stream) async {
  final bytes = BytesBuilder(copy: false);
  try {
    await for (final chunk in stream) {
      if (bytes.length + chunk.length > nodeProbeMaxOutputBytes) {
        _killProbe(process);
        throw const NodeProbeException('The Node probe wrote too much output.');
      }
      bytes.add(chunk);
    }
  } on Object {
    _killProbe(process);
    rethrow;
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: true);
}

Future<NodeProbeReport> _runProbe(String executable, String workdir) async {
  final Process process;
  try {
    process = await Process.start(
      executable,
      const ['--permission', '--input-type=module', '-e', _probeScript],
      workingDirectory: workdir,
      environment: _probeEnvironment(workdir),
      includeParentEnvironment: false,
      runInShell: false,
    );
  } on ProcessException catch (error) {
    throw NodeProbeException(
      'Could not start the Node probe: ${error.message}',
    );
  }
  try {
    await process.stdin.close();
  } on Object {
    // The process may have exited before stdin was closed.
  }

  final results =
      await Future.wait([
        _settle(_readLimited(process, process.stdout)),
        _settle(_readLimited(process, process.stderr)),
        _settle(process.exitCode.then<Object?>((code) => code)),
      ]).timeout(
        nodeProbeTimeout,
        onTimeout: () {
          _killProbe(process);
          throw const NodeProbeException('The Node probe timed out.');
        },
      );

  Object? failure;
  for (final result in results) {
    failure ??= result.$2;
  }
  if (failure != null) {
    _killProbe(process);
    if (failure is NodeProbeException) throw failure;
    throw NodeProbeException(
      failure is TimeoutException
          ? 'The Node probe timed out.'
          : 'The Node probe failed: $failure',
    );
  }

  final stdout = results[0].$1 as String;
  final stderr = results[1].$1 as String;
  final exitCode = results[2].$1 as int;
  if (exitCode != 0) {
    final detail = stderr.trim();
    final short = detail.length > 300 ? '${detail.substring(0, 300)}…' : detail;
    throw NodeProbeException(
      'The Node probe exited with code $exitCode'
      '${short.isEmpty ? '' : ': $short'}',
    );
  }
  final text = stdout.trim();
  if (text.isEmpty || text.contains('\n')) throw _unexpectedProbe();
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    throw _unexpectedProbe();
  }
  if (decoded is! Map) throw _unexpectedProbe();
  switch (decoded) {
    case {
      'version': final String version,
      'platform': final String platform,
      'arch': final String arch,
    }:
      return NodeProbeReport(
        version: version,
        platform: platform,
        arch: arch,
        esm: decoded['esm'] == true,
        fetch: decoded['fetch'] == true,
        webStreams: decoded['webStreams'] == true,
        permission: decoded['permission'] == true,
        builtins: decoded['builtins'] == true,
      );
    default:
      throw _unexpectedProbe();
  }
}

Map<String, String> _probeEnvironment(String workdir) => Platform.isWindows
    ? {
        'SystemRoot':
            Platform.environment['SystemRoot'] ??
            Platform.environment['WINDIR'] ??
            r'C:\Windows',
        'TEMP': workdir,
        'TMP': workdir,
      }
    : {'HOME': workdir, 'TMPDIR': workdir, 'LANG': 'C'};

const _probeScript = r'''
const result = {
  version: process.versions.node,
  platform: process.platform,
  arch: process.arch,
  esm: true,
  fetch:
    typeof fetch === 'function' &&
    typeof AbortController === 'function' &&
    typeof Headers === 'function',
  webStreams:
    typeof ReadableStream === 'function' &&
    typeof WritableStream === 'function' &&
    typeof TransformStream === 'function',
  permission:
    typeof process.permission === 'object' &&
    typeof process.permission.has === 'function' &&
    process.permission.has('fs.read') === false,
  builtins: false,
};
try {
  const fs = await import('node:fs');
  const stream = await import('node:stream');
  const web = await import('node:stream/web');
  result.builtins =
    typeof fs.readFile === 'function' &&
    typeof stream.Readable === 'function' &&
    typeof web.ReadableStream === 'function';
} catch {}
process.stdout.write(JSON.stringify(result) + '\n');
''';
