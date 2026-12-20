import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'model_plugin_transport.dart';

const pluginAccountMetadataVersion = 1;
const pluginAccountMaxMetadataBytes = 1024;
const _lockRetryInterval = Duration(milliseconds: 10);

enum PluginAccountCoordinationFailure {
  unsafePath,
  invalidMetadata,
  readFailed,
  writeFailed,
  lockFailed,
}

class PluginAccountCoordinationException implements Exception {
  const PluginAccountCoordinationException(this.failure, this.message);

  final PluginAccountCoordinationFailure failure;
  final String message;

  @override
  String toString() => message;
}

/// Persistent coordination metadata for one site. It never holds account
/// identities, credentials or messages.
class PluginAccountMetadata {
  const PluginAccountMetadata({
    required this.revision,
    required this.pendingRotation,
    required this.disconnected,
  });

  final String revision;
  final bool pendingRotation;
  final bool disconnected;

  PluginAccountMetadata copyWith({
    String? revision,
    bool? pendingRotation,
    bool? disconnected,
  }) => PluginAccountMetadata(
    revision: revision ?? this.revision,
    pendingRotation: pendingRotation ?? this.pendingRotation,
    disconnected: disconnected ?? this.disconnected,
  );
}

/// Cross-process coordination for community plugin accounts.
///
/// Each site has its own short-lived exclusive file lock and its own metadata
/// file under an explicitly supplied shared absolute root directory. Lock
/// files are persistent and never deleted; lock acquisition retries without
/// blocking beyond [lockTimeout] and fails closed. Metadata is written through
/// a same-volume temporary file and atomically replaced. Any unsafe path,
/// link, corrupt metadata or lock failure is rejected; there is no lock-free
/// fallback.
class PluginAccountCoordination {
  PluginAccountCoordination({
    required String rootDirectory,
    this.lockTimeout = const Duration(seconds: 2),
  }) : rootDirectory = _requireAbsoluteRoot(rootDirectory) {
    if (lockTimeout <= Duration.zero) {
      throw ArgumentError.value(lockTimeout, 'lockTimeout', 'must be positive');
    }
  }

  final String rootDirectory;
  final Duration lockTimeout;
  final Random _random = Random.secure();

  static final Map<String, Future<void>> _mutexTails = <String, Future<void>>{};

  String get _baseDirectory =>
      p.join(rootDirectory, 'model-plugins', 'plugin-accounts');

  String metadataPathFor(ModelPluginSite site) =>
      p.join(_baseDirectory, '${site.wireName}.json');

  String lockPathFor(ModelPluginSite site) =>
      p.join(_baseDirectory, '${site.wireName}.lock');

  String lockKeyFor(ModelPluginSite site) {
    final path = lockPathFor(site);
    return Platform.isWindows ? path.toLowerCase() : path;
  }

  String newRevision() {
    final bytes = <int>[for (var i = 0; i < 16; i++) _random.nextInt(256)];
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<PluginAccountMetadata?> readMetadata(ModelPluginSite site) =>
      withSiteLock(site, (lock) => lock.readMetadata());

  Future<T> withSiteLock<T>(
    ModelPluginSite site,
    Future<T> Function(PluginAccountCoordinationLock lock) action,
  ) {
    final key = lockKeyFor(site);
    return _withMutex(key, () async {
      try {
        await _ensureBaseDirectory();
        final lockPath = lockPathFor(site);
        _requireReplaceableFile(lockPath, 'lock');
        final RandomAccessFile handle;
        try {
          handle = await File(lockPath).open(mode: FileMode.append);
        } on FileSystemException {
          throw const PluginAccountCoordinationException(
            PluginAccountCoordinationFailure.lockFailed,
            'Plugin account coordination lock could not be opened.',
          );
        }
        var locked = false;
        try {
          final stopwatch = Stopwatch()..start();
          while (true) {
            try {
              await handle.lock(FileLock.exclusive);
              locked = true;
              break;
            } on FileSystemException {
              if (stopwatch.elapsed >= lockTimeout) {
                throw const PluginAccountCoordinationException(
                  PluginAccountCoordinationFailure.lockFailed,
                  'Plugin account coordination lock could not be acquired.',
                );
              }
              await Future<void>.delayed(_lockRetryInterval);
            }
          }
          _requireSafeDirectoryChain();
          return await action(PluginAccountCoordinationLock._(this, site));
        } finally {
          if (locked) {
            try {
              await handle.unlock();
            } on Object {
              // Closing the handle releases it.
            }
          }
          try {
            await handle.close();
          } on Object {
            // Already closed.
          }
        }
      } on PluginAccountCoordinationException {
        rethrow;
      } on Object {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.lockFailed,
          'Plugin account coordination lock failed.',
        );
      }
    });
  }

  static Future<T> _withMutex<T>(
    String key,
    Future<T> Function() action,
  ) async {
    final previous = _mutexTails[key] ?? Future<void>.value();
    final gate = Completer<void>();
    final gateFuture = gate.future;
    _mutexTails[key] = gateFuture;
    try {
      await previous;
      return await action();
    } finally {
      gate.complete();
      if (identical(_mutexTails[key], gateFuture)) {
        _mutexTails.remove(key);
      }
    }
  }

  void _requireSafeDirectoryChain() {
    if (!_checkDirectoryChain(_baseDirectory)) {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.unsafePath,
        'Plugin account coordination directory is not safe.',
      );
    }
  }

  void _requireReplaceableFile(String path, String kind) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.unsafePath,
        'Plugin account coordination $kind file is not safe.',
      );
    }
  }

  Future<void> _ensureBaseDirectory() async {
    if (!_checkDirectoryChain(rootDirectory)) {
      try {
        await Directory(rootDirectory).create(recursive: true);
      } on FileSystemException {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.unsafePath,
          'Plugin account coordination root is unavailable.',
        );
      }
      if (!_checkDirectoryChain(rootDirectory)) {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.unsafePath,
          'Plugin account coordination root is not safe.',
        );
      }
    }
    var current = rootDirectory;
    for (final part in const ['model-plugins', 'plugin-accounts']) {
      current = p.join(current, part);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        try {
          await Directory(current).create();
        } on FileSystemException {
          throw const PluginAccountCoordinationException(
            PluginAccountCoordinationFailure.unsafePath,
            'Plugin account coordination directory is unavailable.',
          );
        }
        if (FileSystemEntity.typeSync(current, followLinks: false) !=
            FileSystemEntityType.directory) {
          throw const PluginAccountCoordinationException(
            PluginAccountCoordinationFailure.unsafePath,
            'Plugin account coordination directory is not safe.',
          );
        }
      } else if (type != FileSystemEntityType.directory) {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.unsafePath,
          'Plugin account coordination directory is not safe.',
        );
      }
    }
    _requireSafeDirectoryChain();
  }

  Future<PluginAccountMetadata?> _readMetadataLocked(
    ModelPluginSite site,
  ) async {
    _requireSafeDirectoryChain();
    final path = metadataPathFor(site);
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.unsafePath,
        'Plugin account metadata path is not safe.',
      );
    }
    try {
      final file = File(path);
      final length = await file.length();
      if (length <= 0 || length > pluginAccountMaxMetadataBytes) {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.invalidMetadata,
          'Plugin account metadata is invalid.',
        );
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in file.openRead(
        0,
        pluginAccountMaxMetadataBytes + 1,
      )) {
        builder.add(chunk);
        if (builder.length > pluginAccountMaxMetadataBytes) {
          throw const PluginAccountCoordinationException(
            PluginAccountCoordinationFailure.invalidMetadata,
            'Plugin account metadata is invalid.',
          );
        }
      }
      final String text;
      try {
        text = utf8.decode(builder.takeBytes());
      } on FormatException {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.invalidMetadata,
          'Plugin account metadata is invalid.',
        );
      }
      return _decodeMetadata(text);
    } on PluginAccountCoordinationException {
      rethrow;
    } on FileSystemException {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.readFailed,
        'Plugin account metadata could not be read.',
      );
    } on Object {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.readFailed,
        'Plugin account metadata could not be read.',
      );
    }
  }

  Future<void> _writeMetadataLocked(
    ModelPluginSite site,
    PluginAccountMetadata metadata,
  ) async {
    if (!_revisionPattern.hasMatch(metadata.revision)) {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.invalidMetadata,
        'Plugin account metadata is invalid.',
      );
    }
    final Uint8List payload;
    try {
      payload = utf8.encode(
        '${jsonEncode(<String, Object?>{'version': pluginAccountMetadataVersion, 'revision': metadata.revision, 'pendingRotation': metadata.pendingRotation, 'disconnected': metadata.disconnected})}\n',
      );
    } on Object {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.invalidMetadata,
        'Plugin account metadata is invalid.',
      );
    }
    if (payload.isEmpty || payload.length > pluginAccountMaxMetadataBytes) {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.invalidMetadata,
        'Plugin account metadata is invalid.',
      );
    }
    _requireSafeDirectoryChain();
    final path = metadataPathFor(site);
    _requireReplaceableFile(path, 'metadata');
    Directory? staging;
    try {
      staging = await Directory(_baseDirectory).createTemp('.plugin-account-');
      final staged = File(p.join(staging.path, 'metadata.json'));
      final handle = await staged.open(mode: FileMode.writeOnly);
      try {
        await handle.writeFrom(payload);
        await handle.flush();
      } finally {
        await handle.close();
      }
      _requireSafeDirectoryChain();
      _requireReplaceableFile(path, 'metadata');
      if (FileSystemEntity.typeSync(staged.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const PluginAccountCoordinationException(
          PluginAccountCoordinationFailure.writeFailed,
          'Plugin account metadata could not be saved.',
        );
      }
      await staged.rename(path);
    } on PluginAccountCoordinationException {
      rethrow;
    } on Object {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.writeFailed,
        'Plugin account metadata could not be saved.',
      );
    } finally {
      if (staging != null) {
        try {
          await staging.delete(recursive: true);
        } on Object {
          // Only this call's staging folder; best effort.
        }
      }
    }
  }
}

class PluginAccountCoordinationLock {
  PluginAccountCoordinationLock._(this._coordination, this._site);

  final PluginAccountCoordination _coordination;
  final ModelPluginSite _site;

  Future<PluginAccountMetadata?> readMetadata() =>
      _coordination._readMetadataLocked(_site);

  Future<void> writeMetadata(PluginAccountMetadata metadata) =>
      _coordination._writeMetadataLocked(_site, metadata);

  String newRevision() => _coordination.newRevision();
}

final RegExp _revisionPattern = RegExp(r'^[0-9a-f]{32}$');

PluginAccountMetadata _decodeMetadata(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    throw const PluginAccountCoordinationException(
      PluginAccountCoordinationFailure.invalidMetadata,
      'Plugin account metadata is invalid.',
    );
  }
  if (decoded is! Map<String, dynamic>) {
    throw const PluginAccountCoordinationException(
      PluginAccountCoordinationFailure.invalidMetadata,
      'Plugin account metadata is invalid.',
    );
  }
  if (decoded.length != _metadataKeys.length ||
      !_metadataKeys.every(decoded.containsKey)) {
    throw const PluginAccountCoordinationException(
      PluginAccountCoordinationFailure.invalidMetadata,
      'Plugin account metadata is invalid.',
    );
  }
  final version = decoded['version'];
  final revision = decoded['revision'];
  final pendingRotation = decoded['pendingRotation'];
  final disconnected = decoded['disconnected'];
  if (version is! int ||
      version != pluginAccountMetadataVersion ||
      revision is! String ||
      !_revisionPattern.hasMatch(revision) ||
      pendingRotation is! bool ||
      disconnected is! bool) {
    throw const PluginAccountCoordinationException(
      PluginAccountCoordinationFailure.invalidMetadata,
      'Plugin account metadata is invalid.',
    );
  }
  return PluginAccountMetadata(
    revision: revision,
    pendingRotation: pendingRotation,
    disconnected: disconnected,
  );
}

const _metadataKeys = <String>{
  'version',
  'revision',
  'pendingRotation',
  'disconnected',
};

String _requireAbsoluteRoot(String rootDirectory) {
  if (rootDirectory.isEmpty ||
      rootDirectory.contains('\x00') ||
      rootDirectory.contains('\n') ||
      rootDirectory.contains('\r')) {
    throw ArgumentError.value(
      rootDirectory,
      'rootDirectory',
      'must be an absolute path',
    );
  }
  final bool absolute;
  if (Platform.isWindows) {
    absolute = RegExp(r'^([A-Za-z]:[\\/]|\\\\)').hasMatch(rootDirectory);
  } else {
    absolute = rootDirectory.startsWith('/');
  }
  if (!absolute) {
    throw ArgumentError.value(
      rootDirectory,
      'rootDirectory',
      'must be an absolute path',
    );
  }
  return p.normalize(rootDirectory);
}

bool _checkDirectoryChain(String path) {
  final normalized = p.normalize(path);
  final parts = p.split(normalized);
  if (parts.isEmpty) {
    throw const PluginAccountCoordinationException(
      PluginAccountCoordinationFailure.unsafePath,
      'Plugin account coordination directory is not safe.',
    );
  }
  var current = parts.first;
  for (var index = 0; index < parts.length; index++) {
    if (index > 0) current = p.join(current, parts[index]);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.directory) {
      throw const PluginAccountCoordinationException(
        PluginAccountCoordinationFailure.unsafePath,
        'Plugin account coordination directory is not safe.',
      );
    }
  }
  return true;
}
