import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Digest, Hash, sha256, sha512;
import 'package:path/path.dart' as p;

import '../../network/network_proxy_io.dart';
import '../../platform/data_dir.dart';
import 'model_plugin_host.dart';
import 'plugin_catalog.dart';

export 'plugin_catalog.dart';

const maxPluginPackageArchiveBytes = 16 << 20;
const maxPluginPackageFileBytes = 4 << 20;
const pluginPackageDownloadTimeout = Duration(seconds: 30);

const _downloadDeadline = Duration(seconds: 60);
const _extractTimeout = Duration(seconds: 30);
const _maxStateBytes = 4096;
const _maxExtractedEntries = 16;

final _plainVersionPattern = RegExp(
  r'^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$',
);

enum PluginPackageFailure {
  notAuthorized,
  invalidVersion,
  locked,
  cancelled,
  unsafePath,
  invalidState,
  downloadFailed,
  archiveDigestMismatch,
  extractionFailed,
  invalidPackage,
  preflightFailed,
  noPrevious,
  ioFailed,
}

class PluginPackageException implements Exception {
  const PluginPackageException(this.failure, this.message);

  final PluginPackageFailure failure;
  final String message;

  bool get cancelled => failure == PluginPackageFailure.cancelled;

  @override
  String toString() => message;
}

/// The app-facing view of the package state. Current and previous are only
/// reported after their files are re-verified; locked is the approved version
/// the user pinned (if any).
class PluginPackageStatus {
  const PluginPackageStatus({
    required this.current,
    required this.latestApproved,
    required this.locked,
    required this.previous,
  });

  final String? current;
  final String latestApproved;
  final String? locked;
  final String? previous;

  bool get isLocked => locked != null;
  bool get updateAvailable => current != latestApproved;
  bool get canRollback => previous != null;
}

/// A verified, not yet activated candidate directory passed to the trusted
/// preflight callback.
class PluginPreflightRequest {
  const PluginPreflightRequest({
    required this.version,
    required this.packageDirectory,
    required this.packageName,
    required this.entry,
  });

  final String version;
  final String packageDirectory;
  final String packageName;
  final String entry;
}

typedef PluginPackageDownloader = Future<void> Function(
  PluginPackageRelease release,
  File destination, {
  void Function(int received, int total)? onProgress,
  Future<void>? cancel,
});

/// Must verify the candidate in an offline OS sandbox and throw on any
/// incompatibility. Activation never happens without this callback passing.
typedef PluginPackagePreflight = Future<void> Function(
  PluginPreflightRequest request,
);

const _cancelledException = PluginPackageException(
  PluginPackageFailure.cancelled,
  'The plugin package operation was cancelled.',
);

Uri pluginPackageArchiveUrl(String version) {
  if (!_plainVersionPattern.hasMatch(version)) {
    throw const PluginPackageException(
      PluginPackageFailure.invalidVersion,
      'The plugin package version is invalid.',
    );
  }
  return Uri.parse(
    'https://registry.npmjs.org/@magpie-community/opencode-qoder-auth/'
    '-/opencode-qoder-auth-$version.tgz',
  );
}

bool isAllowedPluginPackageArchiveUrl(Uri url, String version) {
  if (!_plainVersionPattern.hasMatch(version)) return false;
  return url.scheme == 'https' &&
      url.host == 'registry.npmjs.org' &&
      !url.hasPort &&
      url.userInfo.isEmpty &&
      url.query.isEmpty &&
      url.fragment.isEmpty &&
      url.path ==
          '/@magpie-community/opencode-qoder-auth/'
              '-/opencode-qoder-auth-$version.tgz';
}

/// The default downloader: only the approved npm registry URL for [version],
/// through the app proxy, without redirects, bounded in time and size.
Future<void> downloadPluginPackageArchive(
  PluginPackageRelease release,
  File destination, {
  void Function(int received, int total)? onProgress,
  Future<void>? cancel,
}) async {
  final url = pluginPackageArchiveUrl(release.version);
  if (!isAllowedPluginPackageArchiveUrl(url, release.version)) {
    throw const PluginPackageException(
      PluginPackageFailure.downloadFailed,
      'The plugin package download URL is not allowed.',
    );
  }
  final token = _CancelToken(cancel);
  HttpClient? client;
  token.addListener(() => client?.close(force: true));
  await Future<void>.microtask(token.check);
  token.check();
  final route = await NetworkProxy.instance.resolve();
  token.check();
  final http = client = HttpClient()
    ..connectionTimeout = pluginPackageDownloadTimeout
    ..findProxy = route.findProxy
    ..autoUncompress = false;
  var timedOut = false;
  final deadline = Timer(_downloadDeadline, () {
    timedOut = true;
    http.close(force: true);
  });
  var complete = false;
  try {
    await destination.parent.create(recursive: true);
    token.check();
    final request = await http
        .getUrl(url)
        .timeout(pluginPackageDownloadTimeout);
    request.followRedirects = false;
    final response = await request.close().timeout(
      pluginPackageDownloadTimeout,
    );
    token.check();
    if (response.statusCode != HttpStatus.ok) {
      http.close(force: true);
      throw PluginPackageException(
        PluginPackageFailure.downloadFailed,
        'The plugin package could not be downloaded (${response.statusCode}).',
      );
    }
    final total = response.contentLength;
    if (total > maxPluginPackageArchiveBytes) {
      http.close(force: true);
      throw const PluginPackageException(
        PluginPackageFailure.downloadFailed,
        'The plugin package download is too large.',
      );
    }
    var received = 0;
    Stream<List<int>> chunks() async* {
      await for (final chunk in response.timeout(
        pluginPackageDownloadTimeout,
      )) {
        token.check();
        received += chunk.length;
        if (received > maxPluginPackageArchiveBytes) {
          throw const PluginPackageException(
            PluginPackageFailure.downloadFailed,
            'The plugin package download is too large.',
          );
        }
        onProgress?.call(received, total);
        yield chunk;
      }
    }

    await _writeBackpressured(destination, chunks());
    token.check();
    if (total >= 0 && received != total) {
      throw const PluginPackageException(
        PluginPackageFailure.downloadFailed,
        'The plugin package download was incomplete.',
      );
    }
    complete = true;
  } on TimeoutException {
    token.check();
    throw const PluginPackageException(
      PluginPackageFailure.downloadFailed,
      'The plugin package download timed out.',
    );
  } on PluginPackageException {
    rethrow;
  } on IOException catch (error) {
    token.check();
    if (timedOut) {
      throw const PluginPackageException(
        PluginPackageFailure.downloadFailed,
        'The plugin package download timed out.',
      );
    }
    throw PluginPackageException(
      PluginPackageFailure.downloadFailed,
      'The plugin package could not be downloaded: $error',
    );
  } finally {
    deadline.cancel();
    http.close(force: true);
    if (!complete) await _deleteQuietly(destination);
  }
}

/// Offline preflight shared by platform-specific sandbox launchers: starts a
/// host through [launcher] for both sites without an account, requires a valid
/// non-empty unauthenticated model catalog, and always closes the host.
class PluginPackageCatalogPreflight {
  PluginPackageCatalogPreflight({
    required this.nodeExecutable,
    required this.hostScriptPath,
    required this.launcher,
    this.handshakeTimeout = const Duration(seconds: 15),
    this.requestTimeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 60),
    this.closeGrace = const Duration(seconds: 1),
  });

  final String nodeExecutable;
  final String hostScriptPath;
  final ModelPluginLauncher launcher;
  final Duration handshakeTimeout;
  final Duration requestTimeout;
  final Duration idleTimeout;
  final Duration closeGrace;

  Future<void> call(PluginPreflightRequest request) async {
    for (final site in ModelPluginSite.values) {
      await _checkSite(request, site);
    }
  }

  Future<void> _checkSite(
    PluginPreflightRequest request,
    ModelPluginSite site,
  ) async {
    ModelPluginHost? host;
    try {
      host = ModelPluginHost(
        nodeExecutable: nodeExecutable,
        hostScriptPath: hostScriptPath,
        packageDirectory: request.packageDirectory,
        packageVersion: request.version,
        site: site,
        launcher: launcher,
        accountId: '',
        handshakeTimeout: handshakeTimeout,
        requestTimeout: requestTimeout,
        idleTimeout: idleTimeout,
        closeGrace: closeGrace,
      );
      final models = await host.listModels();
      if (!_hasUsableModelCatalog(models)) {
        throw PluginPackageException(
          PluginPackageFailure.preflightFailed,
          'The plugin listed no usable models for ${site.wireName} without signing in.',
        );
      }
    } on PluginPackageException {
      rethrow;
    } on ModelPluginException catch (error) {
      throw PluginPackageException(
        PluginPackageFailure.preflightFailed,
        'Offline plugin preflight failed for ${site.wireName}: '
        '${error.message}',
      );
    } on Object {
      throw PluginPackageException(
        PluginPackageFailure.preflightFailed,
        'Offline plugin preflight failed for ${site.wireName}.',
      );
    } finally {
      try {
        await host?.close();
      } on Object {
        // The host is already gone.
      }
    }
  }
}

bool _isModelId(Object? value) => value is String && value.trim().isNotEmpty;

/// Real releases return a map of model id to model descriptor; a non-empty
/// list of models (the original fixture shape) is accepted as well.
bool _hasUsableModelCatalog(Object? models) {
  if (models is Map) {
    if (models.isEmpty) return false;
    for (final entry in models.entries) {
      if (!_isModelId(entry.key)) return false;
      final value = entry.value;
      if (value is! Map || value.isEmpty) return false;
    }
    return true;
  }
  if (models is List) {
    if (models.isEmpty) return false;
    for (final item in models) {
      if (item is String) {
        if (!_isModelId(item)) return false;
      } else if (item is Map) {
        if (!_isModelId(item['id'])) return false;
      } else {
        return false;
      }
    }
    return true;
  }
  return false;
}

/// Installs, updates, locks and rolls back the single approved plugin package.
///
/// Version directories under `<root>/model-plugins/packages/<packageId>/` are
/// immutable and never deleted. Mutations hold an in-process mutex and a file
/// lock, stage in a same-volume temp directory, verify the pinned digests and
/// manifest, run the required preflight, then atomically replace one state
/// file. Mutating methods require [authorized] to be set explicitly by the
/// caller; none of them is reachable from chat messages or remote clients.
class PluginPackageManager {
  PluginPackageManager({
    String? root,
    PluginPackageCatalog? catalog,
    PluginPackageDownloader? downloader,
    required this.preflight,
  }) : _root = p.normalize(p.absolute(root ?? DataDirectory.current.path)),
       catalog = catalog ?? PluginPackageCatalog.builtIn,
       _downloader = downloader ?? downloadPluginPackageArchive;

  final String _root;
  final PluginPackageCatalog catalog;
  final PluginPackageDownloader _downloader;
  final PluginPackagePreflight preflight;

  static final Map<String, Future<void>> _mutexTails = {};

  static const _unsafePath = PluginPackageException(
    PluginPackageFailure.unsafePath,
    'The plugin package path is not safe.',
  );

  String get _modelPluginsRoot => p.join(_root, 'model-plugins');
  String get _packageRoot =>
      p.join(_modelPluginsRoot, 'packages', pluginPackageId);
  String get _stateDir => p.join(_modelPluginsRoot, 'state');
  String get _stateFile => p.join(_stateDir, 'plugin-packages.json');
  String get _lockFile => p.join(_stateDir, 'plugin-packages.lock');

  String _versionDir(String version) => p.join(_packageRoot, version);

  /// Returns the absolute directory of the current version only when the state
  /// names it and its files still re-verify against the pinned digests and
  /// manifest. Returns null when no verified current version is installed.
  Future<String?> verifiedCurrentDirectory() async {
    final read = await _readState();
    final current = read.state?.current;
    if (current == null) return null;
    final verified = await _verifiedOrNull(current);
    return verified == null ? null : _versionDir(verified);
  }

  /// Local state only: no network and no preflight. Current and previous are
  /// re-verified against the pinned digests before being reported.
  Future<PluginPackageStatus> status() async {
    final read = await _readState();
    final state = read.state;
    if (state == null) {
      return PluginPackageStatus(
        current: null,
        latestApproved: catalog.latestVersion,
        locked: null,
        previous: null,
      );
    }
    return _buildStatus(state);
  }

  /// Explicitly installs and activates an approved [version].
  Future<PluginPackageStatus> install(
    String version, {
    bool authorized = false,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    _requireAuthorized(authorized);
    final release = _requireRelease(version);
    return _writeLocked(
      () => _withCancel(cancel, (token) async {
        final state = await _readStateStrict();
        _requireUnlockedFor(state, release.version);
        return _installStateLocked(
          state,
          release,
          token,
          onProgress: onProgress,
        );
      }),
    );
  }

  /// Explicitly updates to the latest approved version. A lock on another
  /// version keeps the current version in place.
  Future<PluginPackageStatus> update({
    bool authorized = false,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    _requireAuthorized(authorized);
    final release = _requireRelease(catalog.latestVersion);
    return _writeLocked(
      () => _withCancel(cancel, (token) async {
        final state = await _readStateStrict();
        if (state.current == release.version &&
            await _isVerifiedVersion(release, token: token)) {
          return _buildStatus(state);
        }
        _requireUnlockedFor(state, release.version);
        return _installStateLocked(
          state,
          release,
          token,
          onProgress: onProgress,
        );
      }),
    );
  }

  /// Explicitly switches back to the last verified usable version.
  Future<PluginPackageStatus> rollback({
    bool authorized = false,
    Future<void>? cancel,
  }) async {
    _requireAuthorized(authorized);
    return _writeLocked(
      () => _withCancel(cancel, (token) async {
        final state = await _readStateStrict();
        final target = state.previous;
        if (target == null) {
          throw const PluginPackageException(
            PluginPackageFailure.noPrevious,
            'No previous plugin package version is available.',
          );
        }
        final release = catalog.release(target);
        if (release == null) {
          throw const PluginPackageException(
            PluginPackageFailure.invalidState,
            'The plugin package state file is invalid.',
          );
        }
        _requireUnlockedFor(state, release.version);
        return _activateInstalled(state, release, token);
      }),
    );
  }

  /// Sets the lock to the verified current version or clears it. Locking never
  /// changes the current or previous version, and other versions cannot be
  /// locked or switched to while locked.
  Future<PluginPackageStatus> setLock(
    String? version, {
    bool authorized = false,
  }) async {
    _requireAuthorized(authorized);
    final target = version == null ? null : _requireRelease(version);
    return _writeLocked(() async {
      final state = await _readStateStrict();
      if (target != null) {
        if (state.current != target.version) {
          throw const PluginPackageException(
            PluginPackageFailure.locked,
            'Only the verified current plugin package version can be locked.',
          );
        }
        await _verifyPackageDirectory(_versionDir(target.version), target);
      }
      final next = _PackageState(
        current: state.current,
        previous: state.previous,
        locked: target?.version,
      );
      await _writeState(next);
      return _buildStatus(next);
    });
  }

  void _requireUnlockedFor(_PackageState state, String targetVersion) {
    final locked = state.locked;
    if (locked != null && locked != targetVersion) {
      throw const PluginPackageException(
        PluginPackageFailure.locked,
        'The plugin package is locked. Unlock it before switching versions.',
      );
    }
  }

  void _requireAuthorized(bool authorized) {
    if (!authorized) {
      throw const PluginPackageException(
        PluginPackageFailure.notAuthorized,
        'This plugin package operation requires explicit authorization.',
      );
    }
  }

  PluginPackageRelease _requireRelease(String version) {
    final release = catalog.release(version);
    if (release == null) {
      throw const PluginPackageException(
        PluginPackageFailure.invalidVersion,
        'The plugin package version is not approved.',
      );
    }
    return release;
  }

  Future<T> _withCancel<T>(
    Future<void>? cancel,
    Future<T> Function(_CancelToken token) action,
  ) async {
    final token = _CancelToken(cancel);
    await Future<void>.microtask(token.check);
    token.check();
    return action(token);
  }

  Future<T> _withMutex<T>(String key, Future<T> Function() action) async {
    final previous = _mutexTails[key] ?? Future<void>.value();
    final gate = Completer<void>();
    final gateFuture = gate.future;
    _mutexTails[key] = gateFuture;
    try {
      await previous;
      return await action();
    } finally {
      gate.complete();
      if (identical(_mutexTails[key], gateFuture)) _mutexTails.remove(key);
    }
  }

  Future<T> _writeLocked<T>(Future<T> Function() action) {
    final key = Platform.isWindows ? _lockFile.toLowerCase() : _lockFile;
    return _withMutex(key, () async {
      if (!await _ensureSafeDirectory(_stateDir)) throw _unsafePath;
      final type = FileSystemEntity.typeSync(_lockFile, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const PluginPackageException(
          PluginPackageFailure.unsafePath,
          'The plugin package lock file is not safe.',
        );
      }
      final RandomAccessFile lock;
      try {
        lock = await File(_lockFile).open(mode: FileMode.append);
        await lock.lock(FileLock.blockingExclusive);
      } on FileSystemException catch (error) {
        throw PluginPackageException(
          PluginPackageFailure.ioFailed,
          'The plugin package lock could not be acquired: ${error.message}',
        );
      }
      try {
        return await action();
      } finally {
        try {
          await lock.unlock();
        } on Object {
          // Closing the handle releases it.
        }
        try {
          await lock.close();
        } on Object {
          // Already closed.
        }
      }
    });
  }

  Future<PluginPackageStatus> _installStateLocked(
    _PackageState state,
    PluginPackageRelease release,
    _CancelToken token, {
    void Function(double progress)? onProgress,
  }) async {
    token.check();
    final versionDir = _versionDir(release.version);
    final existing = FileSystemEntity.typeSync(versionDir, followLinks: false);
    if (existing != FileSystemEntityType.notFound) {
      return _activateInstalled(state, release, token);
    }

    if (!await _ensureSafeDirectory(_packageRoot)) throw _unsafePath;
    final staging = await Directory(_packageRoot).createTemp('.tmp-');
    try {
      final archive = File(p.join(staging.path, 'archive.tgz'));
      var lastPercent = -1;
      var totalKnown = false;
      void reportProgress(int received, int total) {
        if (onProgress == null || total <= 0) return;
        totalKnown = true;
        final percent = (received * 100 ~/ total).clamp(0, 100);
        if (percent <= lastPercent) return;
        lastPercent = percent;
        onProgress(percent / 100);
      }

      try {
        await _downloader(
          release,
          archive,
          onProgress: onProgress == null ? null : reportProgress,
          cancel: token.signal,
        );
      } on Object catch (error) {
        token.check();
        if (error is PluginPackageException) rethrow;
        throw const PluginPackageException(
          PluginPackageFailure.downloadFailed,
          'The plugin package could not be downloaded.',
        );
      }
      token.check();
      if (onProgress != null && totalKnown && lastPercent < 100) {
        onProgress(1.0);
      }
      if (FileSystemEntity.typeSync(archive.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const PluginPackageException(
          PluginPackageFailure.downloadFailed,
          'The plugin package archive was not downloaded.',
        );
      }
      final size = await archive.length();
      if (size <= 0 || size > maxPluginPackageArchiveBytes) {
        throw const PluginPackageException(
          PluginPackageFailure.downloadFailed,
          'The plugin package archive has an unexpected size.',
        );
      }
      token.check();
      final String archiveDigest;
      try {
        archiveDigest = await _fileDigest(archive, sha512, token: token);
      } on FileSystemException catch (error) {
        throw PluginPackageException(
          PluginPackageFailure.ioFailed,
          'The plugin package archive could not be read: ${error.message}',
        );
      }
      if (archiveDigest != release.archiveSha512) {
        throw const PluginPackageException(
          PluginPackageFailure.archiveDigestMismatch,
          'The plugin package archive did not match its SHA-512.',
        );
      }
      token.check();
      final filesDir = Directory(p.join(staging.path, 'files'));
      await _extractPackageFiles(archive, filesDir, token);
      token.check();
      await _verifyAndPreflight(release, filesDir.path, token);
      token.check();
      if (FileSystemEntity.typeSync(versionDir, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const PluginPackageException(
          PluginPackageFailure.ioFailed,
          'The plugin package version appeared while it was being installed.',
        );
      }
      try {
        await filesDir.rename(versionDir);
      } on FileSystemException catch (error) {
        throw PluginPackageException(
          PluginPackageFailure.ioFailed,
          'The plugin package version could not be installed: '
          '${error.message}',
        );
      }
      token.check();
      await _verifyPackageDirectory(versionDir, release, token: token);
      return await _commitActivation(state, release, token);
    } finally {
      await _deleteQuietly(staging);
    }
  }

  Future<PluginPackageStatus> _activateInstalled(
    _PackageState state,
    PluginPackageRelease release,
    _CancelToken token,
  ) async {
    final directory = _versionDir(release.version);
    if (state.current == release.version) {
      await _verifyPackageDirectory(directory, release, token: token);
      token.check();
      return _buildStatus(state);
    }
    await _verifyAndPreflight(release, directory, token);
    return _commitActivation(state, release, token);
  }

  Future<void> _verifyAndPreflight(
    PluginPackageRelease release,
    String directory,
    _CancelToken token,
  ) async {
    await _verifyPackageDirectory(directory, release, token: token);
    await _runPreflight(release, directory, token);
    await _verifyPackageDirectory(directory, release, token: token);
  }

  Future<PluginPackageStatus> _commitActivation(
    _PackageState state,
    PluginPackageRelease release,
    _CancelToken token,
  ) async {
    token.check();
    final previous = await _previousFor(state, release.version, token);
    token.check();
    final next = _PackageState(
      current: release.version,
      previous: previous,
      locked: state.locked,
    );
    await _writeState(next, token: token);
    return _buildStatus(next);
  }

  Future<void> _runPreflight(
    PluginPackageRelease release,
    String directory,
    _CancelToken token,
  ) async {
    token.check();
    final request = PluginPreflightRequest(
      version: release.version,
      packageDirectory: directory,
      packageName: pluginPackageName,
      entry: pluginPackageEntry,
    );
    try {
      await preflight(request);
    } on PluginPackageException catch (error) {
      if (error.cancelled) rethrow;
      throw PluginPackageException(
        PluginPackageFailure.preflightFailed,
        error.message,
      );
    } on Object {
      throw const PluginPackageException(
        PluginPackageFailure.preflightFailed,
        'The plugin package preflight failed.',
      );
    }
    token.check();
  }

  Future<String?> _previousFor(
    _PackageState state,
    String newCurrent,
    _CancelToken token,
  ) async {
    for (final candidate in [state.current, state.previous]) {
      if (candidate == null || candidate == newCurrent) continue;
      final release = catalog.release(candidate);
      if (release == null) continue;
      try {
        await _verifyPackageDirectory(
          _versionDir(release.version),
          release,
          token: token,
        );
        return release.version;
      } on PluginPackageException catch (error) {
        if (error.cancelled) rethrow;
      } on Object {
        // Not usable as the previous version.
      }
    }
    return null;
  }

  Future<PluginPackageStatus> _buildStatus(_PackageState state) async {
    final current = await _verifiedOrNull(state.current);
    var previous = await _verifiedOrNull(state.previous);
    if (previous == current) previous = null;
    final lockedVersion = state.locked;
    final locked = lockedVersion == null
        ? null
        : lockedVersion == state.current
        ? current
        : await _verifiedOrNull(lockedVersion);
    return PluginPackageStatus(
      current: current,
      latestApproved: catalog.latestVersion,
      locked: locked,
      previous: previous,
    );
  }

  Future<String?> _verifiedOrNull(String? version) async {
    if (version == null) return null;
    final release = catalog.release(version);
    if (release == null) return null;
    try {
      await _verifyPackageDirectory(_versionDir(release.version), release);
      return release.version;
    } on Object {
      return null;
    }
  }

  Future<bool> _isVerifiedVersion(
    PluginPackageRelease release, {
    _CancelToken? token,
  }) async {
    try {
      await _verifyPackageDirectory(
        _versionDir(release.version),
        release,
        token: token,
      );
      return true;
    } on PluginPackageException catch (error) {
      if (error.cancelled) rethrow;
      return false;
    } on Object {
      return false;
    }
  }

  Future<void> _verifyPackageDirectory(
    String directory,
    PluginPackageRelease release, {
    _CancelToken? token,
  }) async {
    token?.check();
    final unsafe = _safeDirectoryProblem(directory);
    if (unsafe != null) {
      throw PluginPackageException(PluginPackageFailure.unsafePath, unsafe);
    }
    final names = <String>{};
    try {
      await for (final entity in Directory(
        directory,
      ).list(followLinks: false)) {
        token?.check();
        final name = p.basename(entity.path);
        if (!pluginPackageFileNames.contains(name) ||
            !names.add(name) ||
            names.length > _maxExtractedEntries) {
          throw const PluginPackageException(
            PluginPackageFailure.invalidPackage,
            'The plugin package contains unexpected files.',
          );
        }
      }
    } on PluginPackageException {
      rethrow;
    } on FileSystemException catch (error) {
      throw PluginPackageException(
        PluginPackageFailure.invalidPackage,
        'The plugin package directory could not be read: ${error.message}',
      );
    }
    if (names.length != pluginPackageFileNames.length) {
      throw const PluginPackageException(
        PluginPackageFailure.invalidPackage,
        'The plugin package is missing required files.',
      );
    }
    for (final name in pluginPackageFileNames) {
      token?.check();
      final path = p.join(directory, name);
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw PluginPackageException(
          PluginPackageFailure.invalidPackage,
          'The plugin package file $name must not be a symbolic link.',
        );
      }
      if (type != FileSystemEntityType.file) {
        throw PluginPackageException(
          PluginPackageFailure.invalidPackage,
          'The plugin package file $name is not a regular file.',
        );
      }
      final file = File(path);
      final int length;
      try {
        length = await file.length();
      } on FileSystemException catch (error) {
        throw PluginPackageException(
          PluginPackageFailure.invalidPackage,
          'The plugin package file $name could not be read: ${error.message}',
        );
      }
      if (length <= 0 || length > maxPluginPackageFileBytes) {
        throw PluginPackageException(
          PluginPackageFailure.invalidPackage,
          'The plugin package file $name has an unexpected size.',
        );
      }
      final expected = release.sha256For(name)!;
      final String digest;
      try {
        digest = await _fileDigest(
          file,
          sha256,
          token: token,
          maxBytes: maxPluginPackageFileBytes,
        );
      } on FileSystemException catch (error) {
        throw PluginPackageException(
          PluginPackageFailure.invalidPackage,
          'The plugin package file $name could not be read: ${error.message}',
        );
      }
      if (digest != expected) {
        throw PluginPackageException(
          PluginPackageFailure.invalidPackage,
          'The plugin package file $name did not match its SHA-256.',
        );
      }
    }
    await _verifyManifest(
      p.join(directory, 'package.json'),
      release,
      token: token,
    );
  }

  Future<void> _verifyManifest(
    String path,
    PluginPackageRelease release, {
    _CancelToken? token,
  }) async {
    token?.check();
    final Object? decoded;
    try {
      decoded = jsonDecode(await File(path).readAsString());
    } on Object {
      throw const PluginPackageException(
        PluginPackageFailure.invalidPackage,
        'The plugin package manifest is not valid JSON.',
      );
    }
    token?.check();
    if (decoded is! Map ||
        decoded['name'] != pluginPackageName ||
        decoded['version'] != release.version ||
        decoded['main'] != pluginPackageMain) {
      throw const PluginPackageException(
        PluginPackageFailure.invalidPackage,
        'The plugin package manifest does not match the approved package.',
      );
    }
  }

  Future<_StateRead> _readState() async {
    final kind = _inspectRegularFile(_stateFile);
    if (kind == _PathKind.missing) return const _StateRead.missing();
    if (kind == _PathKind.unsafe) return const _StateRead.unsafe();
    try {
      final file = File(_stateFile);
      final length = await file.length();
      if (length <= 0 || length > _maxStateBytes) {
        return const _StateRead.invalid();
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map || decoded['schema'] != 1) {
        return const _StateRead.invalid();
      }
      String? readVersion(Object? value) {
        if (value == null) return null;
        if (value is! String || catalog.release(value) == null) {
          throw const FormatException();
        }
        return value;
      }

      return _StateRead.data(
        _PackageState(
          current: readVersion(decoded['current']),
          previous: readVersion(decoded['previous']),
          locked: readVersion(decoded['locked']),
        ),
      );
    } on Object {
      return const _StateRead.invalid();
    }
  }

  Future<_PackageState> _readStateStrict() async {
    final read = await _readState();
    if (read.unsafe) {
      throw const PluginPackageException(
        PluginPackageFailure.unsafePath,
        'The plugin package state path is not safe.',
      );
    }
    if (read.invalid) {
      throw const PluginPackageException(
        PluginPackageFailure.invalidState,
        'The plugin package state file is invalid.',
      );
    }
    return read.state ?? const _PackageState();
  }

  Future<void> _writeState(_PackageState state, {_CancelToken? token}) async {
    token?.check();
    if (!await _ensureSafeDirectory(_stateDir)) throw _unsafePath;
    token?.check();
    final type = FileSystemEntity.typeSync(_stateFile, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const PluginPackageException(
        PluginPackageFailure.unsafePath,
        'The plugin package state file is not safe.',
      );
    }
    final payload =
        '${jsonEncode({'schema': 1, 'current': state.current, 'previous': state.previous, 'locked': state.locked})}\n';
    Directory? tempDir;
    try {
      tempDir = await Directory(_stateDir).createTemp('.plugin-packages-');
      token?.check();
      final aside = File(p.join(tempDir.path, 'state.json'));
      final handle = await aside.open(mode: FileMode.writeOnly);
      try {
        await handle.writeFrom(utf8.encode(payload));
        await handle.flush();
      } finally {
        await handle.close();
      }
      token?.check();
      await aside.rename(_stateFile);
    } on FileSystemException catch (error) {
      throw PluginPackageException(
        PluginPackageFailure.ioFailed,
        'The plugin package state could not be saved: ${error.message}',
      );
    } finally {
      if (tempDir != null) await _deleteQuietly(tempDir);
    }
  }

  List<String>? _partsUnderRoot(String path) {
    final normalized = p.normalize(p.absolute(path));
    final relative = p.relative(normalized, from: _root);
    if (relative == '.' ||
        p.isAbsolute(relative) ||
        relative == '..' ||
        relative.startsWith('..${p.separator}')) {
      return null;
    }
    return p.split(relative);
  }

  String? _safeDirectoryProblem(String path) {
    final parts = _partsUnderRoot(path);
    if (parts == null || parts.isEmpty) {
      return 'The plugin package path is outside the data directory.';
    }
    if (FileSystemEntity.typeSync(_root, followLinks: true) !=
        FileSystemEntityType.directory) {
      return 'The plugin package path is unavailable.';
    }
    var current = _root;
    for (final part in parts) {
      current = p.join(current, part);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return 'The plugin package path does not exist.';
      }
      if (type == FileSystemEntityType.link) {
        return 'The plugin package path must not contain symbolic links.';
      }
      if (type != FileSystemEntityType.directory) {
        return 'The plugin package path is not a directory.';
      }
    }
    return null;
  }

  _PathKind _inspectRegularFile(String path) {
    final parts = _partsUnderRoot(path);
    if (parts == null || parts.isEmpty) return _PathKind.unsafe;
    final rootType = FileSystemEntity.typeSync(_root, followLinks: true);
    if (rootType == FileSystemEntityType.notFound) return _PathKind.missing;
    if (rootType != FileSystemEntityType.directory) return _PathKind.unsafe;
    var current = _root;
    for (var index = 0; index < parts.length; index++) {
      current = p.join(current, parts[index]);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) return _PathKind.missing;
      if (index == parts.length - 1) {
        return type == FileSystemEntityType.file
            ? _PathKind.file
            : _PathKind.unsafe;
      }
      if (type != FileSystemEntityType.directory) return _PathKind.unsafe;
    }
    return _PathKind.missing;
  }

  Future<bool> _ensureSafeDirectory(String path) async {
    final parts = _partsUnderRoot(path);
    if (parts == null) return false;
    if (FileSystemEntity.typeSync(_root, followLinks: true) ==
        FileSystemEntityType.notFound) {
      try {
        await Directory(_root).create(recursive: true);
      } on FileSystemException {
        return false;
      }
    }
    if (FileSystemEntity.typeSync(_root, followLinks: true) !=
        FileSystemEntityType.directory) {
      return false;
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
        if (FileSystemEntity.typeSync(current, followLinks: false) !=
            FileSystemEntityType.directory) {
          return false;
        }
      } else if (type != FileSystemEntityType.directory) {
        return false;
      }
    }
    return true;
  }

  Future<void> _extractPackageFiles(
    File archive,
    Directory destination,
    _CancelToken token,
  ) async {
    token.check();
    final tar = _tarExecutable();
    try {
      await destination.create();
    } on FileSystemException catch (error) {
      throw PluginPackageException(
        PluginPackageFailure.extractionFailed,
        'The plugin package files could not be prepared: ${error.message}',
      );
    }
    for (final name in pluginPackageFileNames) {
      token.check();
      await _extractMember(
        tar,
        archive,
        'package/$name',
        File(p.join(destination.path, name)),
        maxPluginPackageFileBytes,
        token,
      );
    }
  }

  Future<void> _extractMember(
    String tar,
    File archive,
    String member,
    File output,
    int maxBytes,
    _CancelToken token,
  ) async {
    if (FileSystemEntity.typeSync(output.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const PluginPackageException(
        PluginPackageFailure.extractionFailed,
        'The plugin package output file already exists.',
      );
    }
    token.check();
    final Process process;
    try {
      process = await Process.start(
        tar,
        ['-xOf', archive.path, member],
        runInShell: false,
        includeParentEnvironment: false,
        environment: _tarEnvironment(),
      );
    } on ProcessException catch (error) {
      throw PluginPackageException(
        PluginPackageFailure.extractionFailed,
        'The plugin package archive could not be unpacked: ${error.message}',
      );
    }
    Process? active = process;
    token.addListener(() {
      try {
        active?.kill();
      } on Object {
        // Already gone.
      }
    });
    unawaited(process.stdin.close().then<void>((_) {}, onError: (Object _) {}));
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
      var written = 0;
      Stream<List<int>> chunks() async* {
        await for (final chunk in process.stdout.timeout(_extractTimeout)) {
          token.check();
          written += chunk.length;
          if (written > maxBytes) {
            throw const PluginPackageException(
              PluginPackageFailure.extractionFailed,
              'The plugin package archive contains an oversized file.',
            );
          }
          yield chunk;
        }
      }

      await _writeBackpressured(output, chunks());
      final code = await process.exitCode.timeout(
        _extractTimeout,
        onTimeout: () {
          try {
            process.kill();
          } on Object {
            // Already gone.
          }
          throw const PluginPackageException(
            PluginPackageFailure.extractionFailed,
            'The plugin package archive extraction timed out.',
          );
        },
      );
      await stderrDone;
      token.check();
      if (code != 0) {
        final detail = utf8
            .decode(stderrBytes.takeBytes(), allowMalformed: true)
            .trim();
        final short = detail.length > 300
            ? '${detail.substring(0, 300)}…'
            : detail;
        throw PluginPackageException(
          PluginPackageFailure.extractionFailed,
          'The plugin package archive could not be unpacked'
          '${short.isEmpty ? '' : ': $short'}',
        );
      }
      ok = true;
    } on PluginPackageException {
      rethrow;
    } on TimeoutException {
      token.check();
      try {
        process.kill();
      } on Object {
        // Already gone.
      }
      throw const PluginPackageException(
        PluginPackageFailure.extractionFailed,
        'The plugin package archive extraction timed out.',
      );
    } on Object catch (error) {
      token.check();
      throw PluginPackageException(
        PluginPackageFailure.extractionFailed,
        'The plugin package archive could not be unpacked: $error',
      );
    } finally {
      active = null;
      if (!ok) {
        try {
          process.kill();
        } on Object {
          // Already gone.
        }
        try {
          await process.exitCode;
        } on Object {
          // Already exited.
        }
        await stderrDone;
        await _deleteQuietly(output);
      }
    }
  }
}

class _PackageState {
  const _PackageState({this.current, this.previous, this.locked});

  final String? current;
  final String? previous;
  final String? locked;
}

class _StateRead {
  const _StateRead.data(this.state) : unsafe = false, invalid = false;
  const _StateRead.missing() : state = null, unsafe = false, invalid = false;
  const _StateRead.unsafe() : state = null, unsafe = true, invalid = false;
  const _StateRead.invalid() : state = null, unsafe = false, invalid = true;

  final _PackageState? state;
  final bool unsafe;
  final bool invalid;
}

enum _PathKind { missing, file, unsafe }

class _CancelToken {
  _CancelToken(this.signal) {
    final future = signal;
    if (future != null) {
      unawaited(
        future.then<void>((_) {
          _cancelled = true;
          for (final listener in List<void Function()>.of(_listeners)) {
            try {
              listener();
            } on Object {
              // Listener cleanup is best effort.
            }
          }
        }, onError: (Object _) {}),
      );
    }
  }

  final Future<void>? signal;
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get cancelled => _cancelled;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void check() {
    if (_cancelled) throw _cancelledException;
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

Future<String> _fileDigest(
  File file,
  Hash hash, {
  _CancelToken? token,
  int? maxBytes,
}) async {
  final output = _DigestSink();
  final input = hash.startChunkedConversion(output);
  var total = 0;
  await for (final chunk in file.openRead()) {
    token?.check();
    total += chunk.length;
    if (maxBytes != null && total > maxBytes) {
      throw const PluginPackageException(
        PluginPackageFailure.invalidPackage,
        'The plugin package file is too large.',
      );
    }
    input.add(chunk);
  }
  token?.check();
  input.close();
  final value = output.value;
  return (value ?? hash.convert(const <int>[])).toString().toLowerCase();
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
    if (await entity.exists()) await entity.delete(recursive: true);
  } on Object {
    // Best effort cleanup.
  }
}

String _tarExecutable() {
  if (Platform.isWindows) {
    final root = Platform.environment['SystemRoot'];
    final base = root != null && root.isNotEmpty && p.windows.isAbsolute(root)
        ? root
        : r'C:\Windows';
    final path = p.windows.join(base, 'System32', 'tar.exe');
    if (File(path).existsSync()) return path;
    throw const PluginPackageException(
      PluginPackageFailure.extractionFailed,
      'tar was not found.',
    );
  }
  for (final candidate in const ['/usr/bin/tar', '/bin/tar']) {
    if (File(candidate).existsSync()) return candidate;
  }
  throw const PluginPackageException(
    PluginPackageFailure.extractionFailed,
    'tar was not found.',
  );
}

Map<String, String> _tarEnvironment() {
  if (!Platform.isWindows) return const {};
  final root = Platform.environment['SystemRoot'];
  final base = root != null && root.isNotEmpty && p.windows.isAbsolute(root)
      ? root
      : r'C:\Windows';
  return {'SystemRoot': base};
}
