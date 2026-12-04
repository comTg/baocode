import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:bao_remote/local.dart' show readFileRange;
import 'package:path/path.dart' as p;

import '../ide/file_service.dart';
import '../platform/native_path.dart';
import '../remote/remote_services.dart' show RemoteIdeFileService;

/// Unlike the phone's file operations, this only opens files in project roots.
Future<Map<String, Object?>> desktopFilePreview({
  required IdeFileService files,
  required p.Context paths,
  required List<(String name, String root)> roots,
  required String path,
  required bool stat,
  required Future<String> Function(Uint8List) encodeImage,
}) async {
  const missing = LinkRemoteException(LinkErrors.notFound, 'No file');
  if (path.isEmpty) throw missing;
  path = normalizeLocalShellPath(path, paths: paths);
  if (!_ordinaryPath(paths, path)) throw missing;

  final Future<String> Function(String) realPath;
  final Future<bool> Function(String, {required bool directory}) hasType;
  final Future<({Uint8List bytes, int size})> Function(String, int, int) read;
  if (isLocalFileService(files)) {
    realPath = (path) => File(path).resolveSymbolicLinks();
    hasType = (path, {required directory}) async =>
        await FileSystemEntity.type(path) ==
        (directory
            ? FileSystemEntityType.directory
            : FileSystemEntityType.file);
    read = readFileRange;
  } else if (files is RemoteIdeFileService) {
    // Use the same trusted SSH connection for resolution, stat and reads.
    final client = files.host.client;
    if (client == null) throw missing;
    realPath = client.realPath;
    hasType = (path, {required directory}) async =>
        await client.stat(path) == (directory ? 'directory' : 'file');
    read = client.readRange;
  } else {
    // Do not fall back to a file service that can't resolve links and bound
    // its reads, nor read its paths on this machine instead.
    throw missing;
  }

  Future<String?> canonical(String path) async {
    try {
      var resolved = await realPath(path);
      // Windows may return an extended DOS path. Accept only its ordinary
      // drive and UNC spellings; volume/device namespaces stay forbidden.
      if (paths.style == p.Style.windows) {
        if (resolved.startsWith(r'\\?\UNC\')) {
          resolved = r'\\' + resolved.substring(8);
        } else if (resolved.startsWith(r'\\?\') &&
            _drive.hasMatch(resolved.substring(4))) {
          resolved = resolved.substring(4);
        }
      }
      if (!paths.isAbsolute(resolved) || !_ordinaryPath(paths, resolved)) {
        return null;
      }
      return paths.normalize(resolved);
    } on Exception {
      return null;
    }
  }

  Future<bool> isType(String path, {required bool directory}) async {
    try {
      return await hasType(path, directory: directory);
    } on Exception {
      return false;
    }
  }

  final shared = <(String name, String root, String canonical)>[];
  for (final (name, folder) in roots) {
    final root = normalizeLocalShellPath(folder, paths: paths);
    if (!paths.isAbsolute(root) || !_ordinaryPath(paths, root)) continue;
    final resolved = await canonical(root);
    if (resolved != null && await isType(resolved, directory: true)) {
      shared.add((name, root, resolved));
    }
  }

  // Compare the physical component names exactly, including on Windows:
  // GetFinalPathNameByHandle normalizes their spelling, and NTFS directories
  // can be case-sensitive even though package:path's Windows style isn't.
  bool inside(String root, String file) {
    final parent = paths.split(root);
    final child = paths.split(file);
    return child.length > parent.length &&
        parent.indexed.every((part) => child[part.$1] == part.$2);
  }

  final candidates = <String>{};
  if (paths.isAbsolute(path)) {
    // Don't probe arbitrary absolute paths (in particular arbitrary shares).
    if (shared.any(
      (root) => paths.isWithin(root.$2, path) || paths.isWithin(root.$3, path),
    )) {
      candidates.add(path);
    }
  } else {
    void add(String root, String relative) {
      final candidate = paths.normalize(paths.join(root, relative));
      if (paths.isWithin(root, candidate)) candidates.add(candidate);
    }

    final parts = paths.split(path);
    if (parts.length > 1) {
      for (final (name, root, _) in shared) {
        if (name.isNotEmpty && paths.equals(name, parts.first)) {
          add(root, paths.joinAll(parts.skip(1)));
        }
      }
    }
    for (final (_, root, _) in shared) {
      add(root, path);
    }
  }

  for (final candidate in candidates) {
    final resolved = await canonical(candidate);
    if (resolved == null ||
        !shared.any((root) => inside(root.$3, resolved)) ||
        !await isType(resolved, directory: false)) {
      continue;
    }
    if (stat) return const {'exists': true};

    final imageType = switch (paths.extension(candidate).toLowerCase()) {
      '.png' => 'image/png',
      '.jpg' || '.jpeg' || '.jpe' => 'image/jpeg',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      '.bmp' => 'image/bmp',
      _ => null,
    };
    final limit = imageType == null ? LinkLimits.file : LinkLimits.image;
    final bytes = BytesBuilder(copy: false);
    try {
      do {
        final part = await read(
          resolved,
          bytes.length,
          math.min(LinkLimits.piece, limit + 1 - bytes.length),
        );
        if (part.size > limit || bytes.length + part.bytes.length > limit) {
          return const {'tooLarge': true};
        }
        bytes.add(part.bytes);
        if (bytes.length == part.size) break;
        if (part.bytes.isEmpty || bytes.length > part.size) throw missing;
      } while (true);
    } on Exception {
      throw missing;
    }
    // Read the resolved path, not the original link. If the resolved path
    // itself moved while being read, don't return the bytes.
    if (await canonical(resolved) != resolved) throw missing;
    final data = bytes.takeBytes();
    if (imageType != null) {
      if (!_hasBitmapHeader(imageType, data)) return const {'binary': true};
      return {
        'data': await encodeImage(data),
        'type': imageType,
        'path': candidate,
      };
    }
    if (data.contains(0)) return const {'binary': true};
    try {
      return {'text': utf8.decode(data), 'path': candidate};
    } on FormatException {
      return const {'binary': true};
    }
  }
  throw missing;
}

/// Reject Windows device namespaces, drive-relative paths and alternate data
/// streams. Files in them aren't ordinary paths under the project's folders.
bool _ordinaryPath(p.Context paths, String path) {
  if (path.contains('\u0000')) return false;
  if (paths.style != p.Style.windows) return true;
  if (paths.isRootRelative(path)) return false;
  final rest = _drive.hasMatch(path) ? path.substring(2) : path;
  return !rest.contains(':') &&
      !rest.startsWith(r'\\?\') &&
      !rest.startsWith(r'\\.\') &&
      !paths
          .split(rest)
          .any(
            (part) =>
                part != '.' &&
                part != '..' &&
                (part.endsWith('.') ||
                    part.endsWith(' ') ||
                    _device.hasMatch(part)),
          );
}

final _drive = RegExp(r'^[a-zA-Z]:[\\/]');
final _device = RegExp(
  r'^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³]) *(?:\.|$)',
  caseSensitive: false,
);

bool _hasBitmapHeader(String type, Uint8List bytes) {
  bool header(List<int> signature, [int offset = 0]) =>
      offset + signature.length <= bytes.length &&
      signature.indexed.every((byte) => bytes[offset + byte.$1] == byte.$2);
  return switch (type) {
    'image/png' => header(const [137, 80, 78, 71, 13, 10, 26, 10]),
    'image/jpeg' => header(const [255, 216, 255]),
    'image/gif' => header('GIF87a'.codeUnits) || header('GIF89a'.codeUnits),
    'image/webp' => header('RIFF'.codeUnits) && header('WEBP'.codeUnits, 8),
    'image/bmp' => header('BM'.codeUnits),
    _ => false,
  };
}
