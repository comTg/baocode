import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../network/network_proxy_io.dart';
import '../../platform/data_dir.dart';
import 'node_release.dart';

const _maxArchiveBytes = 128 << 20;
const _maxExecutableBytes = 256 << 20;
const _maxLicenseBytes = 1 << 20;
const _downloadTimeout = Duration(seconds: 30);

class NodeInstallException implements Exception {
  const NodeInstallException(this.message, {this.cancelled = false});

  final String message;
  final bool cancelled;

  @override
  String toString() => message;
}

typedef NodeDownloader = Future<void> Function(
  NodeRelease release,
  File destination, {
  void Function(int received, int total)? onProgress,
  Future<void>? cancel,
});

typedef NodeExtractor = Future<void> Function(
  NodeRelease release,
  File archive,
  File executable,
  File license, {
  Future<void>? cancel,
});

/// Installs BaoCode's private copy of Node under `<data>/model-plugins/node`:
/// `<os>-<arch>/<version>/node[.exe]` and `LICENSE`. Only the complete,
/// verified directory is published, by an atomic rename from a private staging
/// folder on the same volume.
class ManagedNode {
  ManagedNode({
    String? root,
    NodeDownloader? downloader,
    NodeExtractor? extractor,
    this.release,
  }) : _root = p.normalize(p.absolute(root ?? DataDirectory.current.path)),
       _downloader = downloader ?? _downloadNodeArchive,
       _extractor = extractor ?? _extractNodeArchive;

  final String _root;
  final NodeDownloader _downloader;
  final NodeExtractor _extractor;
  final NodeRelease? release;

  static final Map<String, Future<String>> _inFlight = {};

  NodeRelease? get _target => release ?? NodeRelease.forAbi(Abi.current());

  String get _nodeRoot => p.join(_root, 'model-plugins', 'node');

  String _platformDir(NodeRelease release) =>
      p.join(_nodeRoot, release.platformKey);

  String _versionDir(NodeRelease release) =>
      p.join(_platformDir(release), release.version);

  String _executable(NodeRelease release) =>
      p.join(_versionDir(release), release.executableName);

  String _lockFile(NodeRelease release) => p.join(
    _root,
    'model-plugins',
    'state',
    'node-${release.platformKey}-${release.version}.lock',
  );

  /// The installed executable, after re-verifying its pinned digest and that
  /// it is a real file rather than a symbolic link; null when absent or
  /// untrusted.
  Future<String?> installed() async {
    final release = _target;
    if (release == null) return null;
    final executable = _executable(release);
    return await _verified(release, executable) ? executable : null;
  }

  /// Installs the pinned release if needed and returns the verified absolute
  /// executable path. Concurrent callers share one install.
  Future<String> install({
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    final release = _target;
    if (release == null) {
      throw const NodeInstallException(
        'Node is not available for this platform',
      );
    }
    final executable = _executable(release);
    if (await _verified(release, executable)) return executable;
    final key = p.normalize(p.absolute(executable));
    if (_inFlight[key] case final running?) return running;
    final future = _installLocked(
      release,
      executable,
      onProgress: onProgress,
      cancel: cancel,
    );
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[key], future)) _inFlight.remove(key);
    }
  }

  Future<String> _installLocked(
    NodeRelease release,
    String executable, {
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    final lockPath = _lockFile(release);
    if (!await _ensureSafeDirectory(p.dirname(lockPath)) ||
        !await _ensureSafeDirectory(_platformDir(release))) {
      throw _unsafePath;
    }
    final lockType = FileSystemEntity.typeSync(lockPath, followLinks: false);
    if (lockType != FileSystemEntityType.notFound &&
        lockType != FileSystemEntityType.file) {
      throw _unsafePath;
    }
    final lock = await File(lockPath).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      try {
        return await _installWhileLocked(
          release,
          executable,
          onProgress: onProgress,
          cancel: cancel,
        );
      } finally {
        try {
          await lock.unlock();
        } on Object {
          // Closing the handle releases it.
        }
      }
    } finally {
      await lock.close();
    }
  }

  Future<String> _installWhileLocked(
    NodeRelease release,
    String executable, {
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    if (await _verified(release, executable)) return executable;
    if (!await _ensureSafeDirectory(_platformDir(release))) throw _unsafePath;
    final versionDir = _versionDir(release);
    if (FileSystemEntity.typeSync(versionDir, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const NodeInstallException(
        'An existing Node installation could not be verified and was left in place',
      );
    }
    final staging = await Directory(_platformDir(release)).createTemp('.tmp-');
    try {
      final archive = File(
        p.join(staging.path, release.isZip ? 'archive.zip' : 'archive.tar.gz'),
      );
      final cancelToken = _CancelToken(cancel);
      await Future<void>.microtask(cancelToken.check);
      var lastPercent = -1;
      var totalKnown = false;
      void reportProgress(int received, int total) {
        if (onProgress == null || total <= 0) return;
        totalKnown = true;
        final percent = (received * 100 ~/ total).clamp(0, 100).toInt();
        if (percent <= lastPercent) return;
        lastPercent = percent;
        onProgress(percent / 100);
      }

      await _downloader(
        release,
        archive,
        onProgress: onProgress == null ? null : reportProgress,
        cancel: cancel,
      );
      cancelToken.check();
      if (onProgress != null && totalKnown && lastPercent < 100) {
        onProgress(1.0);
      }
      if (!_isRegularFile(archive.path)) {
        throw const NodeInstallException('The Node archive was not downloaded');
      }
      final size = await archive.length();
      if (size <= 0 || size > _maxArchiveBytes) {
        throw const NodeInstallException(
          'The Node archive has an unexpected size',
        );
      }
      cancelToken.check();
      final archiveDigest = await _fileSha256(
        archive,
        checkCancelled: cancelToken.check,
      );
      if (archiveDigest != release.archiveSha256.toLowerCase()) {
        throw const NodeInstallException(
          'The Node download did not match its SHA-256',
        );
      }
      cancelToken.check();
      final executableFile = File(p.join(staging.path, release.executableName));
      final licenseFile = File(p.join(staging.path, 'LICENSE'));
      await _extractor(
        release,
        archive,
        executableFile,
        licenseFile,
        cancel: cancel,
      );
      cancelToken.check();
      if (!_isRegularFile(executableFile.path)) {
        throw NodeInstallException(
          'The Node archive did not contain ${release.executableMember}',
        );
      }
      if (!_isRegularFile(licenseFile.path)) {
        throw NodeInstallException(
          'The Node archive did not contain ${release.licenseMember}',
        );
      }
      final licenseLength = await licenseFile.length();
      if (licenseLength == 0) {
        throw const NodeInstallException('The Node license file is empty');
      }
      if (release.licenseSize case final expected?
          when licenseLength != expected) {
        throw const NodeInstallException(
          'The Node license file has an unexpected size',
        );
      }
      cancelToken.check();
      final exeDigest = await _fileSha256(
        executableFile,
        checkCancelled: cancelToken.check,
      );
      if (exeDigest != release.executableSha256.toLowerCase()) {
        throw const NodeInstallException(
          'The Node executable did not match its SHA-256',
        );
      }
      cancelToken.check();
      await _markExecutable(executableFile);
      cancelToken.check();
      await archive.delete();
      cancelToken.check();
      if (!await _ensureSafeDirectory(_platformDir(release))) throw _unsafePath;
      cancelToken.check();
      try {
        await staging.rename(versionDir);
      } on FileSystemException {
        throw const NodeInstallException(
          'An existing Node installation could not be replaced',
        );
      }
      if (!await _verified(release, executable)) {
        throw const NodeInstallException(
          'The installed Node could not be verified',
        );
      }
      return executable;
    } finally {
      await _deleteQuietly(staging);
    }
  }

  Future<bool> _verified(NodeRelease release, String executable) async {
    try {
      if (!_safeExistingPath(executable, directory: false)) return false;
      return await _fileSha256(File(executable)) ==
          release.executableSha256.toLowerCase();
    } on Object {
      return false;
    }
  }

  List<String>? _partsUnderRoot(String path) {
    final relative = p.relative(path, from: _root);
    if (relative == '.' ||
        p.isAbsolute(relative) ||
        relative == '..' ||
        relative.startsWith('..${p.separator}')) {
      return null;
    }
    return p.split(relative);
  }

  Future<bool> _ensureSafeDirectory(String path) async {
    final parts = _partsUnderRoot(path);
    if (parts == null) return false;
    if (FileSystemEntity.typeSync(_root, followLinks: false) ==
        FileSystemEntityType.notFound) {
      try {
        await Directory(_root).create(recursive: true);
      } on FileSystemException {
        return false;
      }
    }
    var current = _root;
    for (final part in parts) {
      current = p.join(current, part);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        try {
          await Directory(current).create();
        } on FileSystemException {
          return false;
        }
        if (!_isDirectory(current)) return false;
      } else if (type != FileSystemEntityType.directory) {
        return false;
      }
    }
    return true;
  }

  bool _safeExistingPath(String path, {required bool directory}) {
    final parts = _partsUnderRoot(path);
    if (parts == null) return false;
    var current = _root;
    for (var index = 0; index < parts.length; index++) {
      current = p.join(current, parts[index]);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (index == parts.length - 1 && !directory) {
        if (type != FileSystemEntityType.file) return false;
      } else if (type != FileSystemEntityType.directory) {
        return false;
      }
    }
    return true;
  }

  static bool _isDirectory(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.directory;

  static bool _isRegularFile(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.file;
}

Future<String> _fileSha256(File file, {void Function()? checkCancelled}) async {
  final output = _DigestSink();
  final input = sha256.startChunkedConversion(output);
  await for (final chunk in file.openRead()) {
    checkCancelled?.call();
    input.add(chunk);
  }
  input.close();
  return output.value.toString().toLowerCase();
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

Future<void> _downloadNodeArchive(
  NodeRelease release,
  File destination, {
  void Function(int received, int total)? onProgress,
  Future<void>? cancel,
}) async {
  final url = release.url;
  if (!_isOfficialNodeUrl(url)) {
    throw const NodeInstallException(
      'Node archives must be downloaded from https://nodejs.org/dist/v$nodeVersion/',
    );
  }
  HttpClient? client;
  final token = _CancelToken(cancel, () => client?.close(force: true));
  await Future<void>.microtask(token.check);
  final route = await NetworkProxy.instance.resolve();
  token.check();
  final http = client = HttpClient()
    ..connectionTimeout = _downloadTimeout
    ..findProxy = route.findProxy
    ..autoUncompress = false;
  var complete = false;
  try {
    await destination.parent.create(recursive: true);
    token.check();
    final request = await http.getUrl(url).timeout(_downloadTimeout);
    request.followRedirects = false;
    final response = await request.close().timeout(_downloadTimeout);
    token.check();
    if (response.statusCode != HttpStatus.ok) {
      http.close(force: true);
      throw NodeInstallException(
        'Node could not be downloaded (${response.statusCode})',
      );
    }
    final total = response.contentLength;
    if (total > _maxArchiveBytes) {
      http.close(force: true);
      throw const NodeInstallException('The Node download is too large');
    }
    var received = 0;
    Stream<List<int>> chunks() async* {
      await for (final chunk in response.timeout(_downloadTimeout)) {
        token.check();
        received += chunk.length;
        if (received > _maxArchiveBytes) {
          throw const NodeInstallException('The Node download is too large');
        }
        onProgress?.call(received, total);
        yield chunk;
      }
    }

    await _writeBackpressured(destination, chunks());
    token.check();
    if (total >= 0 && received != total) {
      throw const NodeInstallException('The Node download was incomplete');
    }
    complete = true;
  } on TimeoutException {
    token.check();
    throw const NodeInstallException('The Node download timed out');
  } on NodeInstallException {
    rethrow;
  } on IOException catch (error) {
    token.check();
    throw NodeInstallException('Node could not be downloaded: $error');
  } finally {
    http.close(force: true);
    if (!complete) await _deleteQuietly(destination);
  }
}

bool _isOfficialNodeUrl(Uri url) =>
    url.scheme == 'https' &&
    url.host == 'nodejs.org' &&
    !url.hasPort &&
    url.userInfo.isEmpty &&
    url.query.isEmpty &&
    url.fragment.isEmpty &&
    url.path.startsWith('/dist/v$nodeVersion/') &&
    url.pathSegments.length == 3 &&
    !url.path.contains('..');

Future<void> _extractNodeArchive(
  NodeRelease release,
  File archive,
  File executable,
  File license, {
  Future<void>? cancel,
}) async {
  final tar = _tarExecutable();
  Process? active;
  final token = _CancelToken(cancel, () => active?.kill());
  await Future<void>.microtask(token.check);
  Future<void> extract(String member, File output, int maxBytes) =>
      _extractMember(
        tar,
        archive,
        member,
        output,
        maxBytes,
        token,
        (process) => active = process,
      );
  await extract(release.executableMember, executable, _maxExecutableBytes);
  await extract(release.licenseMember, license, _maxLicenseBytes);
}

Future<void> _extractMember(
  String tar,
  File archive,
  String member,
  File output,
  int maxBytes,
  _CancelToken token,
  void Function(Process? process) setActive,
) async {
  if (FileSystemEntity.typeSync(output.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw NodeInstallException('The output file ${output.path} already exists');
  }
  token.check();
  await Future<void>.microtask(token.check);
  final process = await Process.start(
    tar,
    ['-xOf', archive.path, member],
    runInShell: false,
    includeParentEnvironment: false,
    environment: _tarEnvironment(),
  );
  setActive(process);
  unawaited(process.stdin.close());
  final stderrBytes = BytesBuilder(copy: false);
  var stderrLength = 0;
  final stderrDone = process.stderr
      .listen((chunk) {
        if (stderrLength >= 8192) return;
        final take = chunk.length.clamp(0, 8192 - stderrLength);
        if (take > 0) {
          stderrBytes.add(chunk.sublist(0, take));
          stderrLength += take;
        }
      })
      .asFuture<void>()
      .catchError((Object _) {});
  var ok = false;
  try {
    if (token.cancelled) process.kill();
    token.check();
    var written = 0;
    Stream<List<int>> chunks() async* {
      await for (final chunk in process.stdout) {
        token.check();
        written += chunk.length;
        if (written > maxBytes) {
          throw const NodeInstallException(
            'The Node archive contains an oversized file',
          );
        }
        yield chunk;
      }
    }

    await _writeBackpressured(output, chunks());
    final code = await process.exitCode;
    await stderrDone;
    token.check();
    if (code != 0) {
      final detail = utf8
          .decode(stderrBytes.takeBytes(), allowMalformed: true)
          .trim();
      throw NodeInstallException(
        'The Node archive could not be unpacked'
        '${detail.isEmpty ? '' : ': $detail'}',
      );
    }
    ok = true;
  } finally {
    setActive(null);
    if (!ok) {
      process.kill();
      try {
        await process.exitCode;
      } on Object {
        // Already gone.
      }
      await stderrDone;
      await _deleteQuietly(output);
    }
  }
}

Future<void> _writeBackpressured(File file, Stream<List<int>> chunks) async {
  final sink = file.openWrite();
  try {
    await sink.addStream(chunks);
    await sink.flush();
  } catch (error, stackTrace) {
    try {
      await sink.close();
    } on Object {
      // Keep the original write or stream failure.
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
  await sink.close();
}

Future<void> _deleteQuietly(FileSystemEntity entity) async {
  try {
    await entity.delete(recursive: true);
  } on FileSystemException {
    // Best effort cleanup.
  }
}

class _CancelToken {
  _CancelToken(Future<void>? cancel, [void Function()? onCancel]) {
    if (cancel != null) {
      unawaited(
        cancel.then<void>((_) {
          _cancelled = true;
          onCancel?.call();
        }, onError: (Object _) {}),
      );
    }
  }

  bool _cancelled = false;

  bool get cancelled => _cancelled;

  void check() {
    if (_cancelled) throw _cancelledException;
  }
}

const _unsafePath = NodeInstallException(
  'The Node installation path is not safe',
);
const _cancelledException = NodeInstallException(
  'Installing Node was cancelled',
  cancelled: true,
);

String _tarExecutable() {
  final String path;
  if (Platform.isWindows) {
    path = p.windows.join(_windowsRoot(), 'System32', 'tar.exe');
  } else {
    final found = _absoluteTool(const ['/usr/bin/tar', '/bin/tar']);
    if (found == null) {
      throw const NodeInstallException('tar was not found');
    }
    path = found;
  }
  if (!File(path).existsSync()) {
    throw const NodeInstallException('tar was not found');
  }
  return path;
}

Map<String, String> _tarEnvironment() {
  if (!Platform.isWindows) return const {};
  return {'SystemRoot': _windowsRoot()};
}

String _windowsRoot() {
  final root = Platform.environment['SystemRoot'];
  return root != null && root.isNotEmpty && p.isAbsolute(root)
      ? root
      : r'C:\Windows';
}

String? _absoluteTool(List<String> candidates) {
  for (final path in candidates) {
    if (p.isAbsolute(path) && File(path).existsSync()) return path;
  }
  return null;
}

Future<void> _markExecutable(File file) async {
  if (Platform.isWindows) return;
  final chmod = _absoluteTool(const ['/bin/chmod', '/usr/bin/chmod']);
  if (chmod == null) {
    throw const NodeInstallException('chmod was not found');
  }
  final result = await Process.run(
    chmod,
    ['0755', file.path],
    runInShell: false,
    includeParentEnvironment: false,
    environment: const {},
  );
  if (result.exitCode != 0) {
    throw const NodeInstallException('Node could not be marked executable');
  }
}
