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

const _missing = LinkRemoteException(LinkErrors.notFound, 'No file');

/// As the phone's file operations: a path relative to the project's folders
/// is looked for in them, a full path is any file of the machine.
Future<Map<String, Object?>> desktopFilePreview({
  required IdeFileService files,
  required p.Context paths,
  required List<(String name, String root)> roots,
  required String path,
  required bool stat,
  required Future<String> Function(Uint8List) encodeImage,
}) async {
  final file = await _find(files, paths, roots, path);
  if (stat) return const {'exists': true};

  final imageType = switch (paths.extension(file.path).toLowerCase()) {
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
      final part = await file.access.read(
        file.resolved,
        bytes.length,
        math.min(LinkLimits.piece, limit + 1 - bytes.length),
      );
      if (part.size > limit || bytes.length + part.bytes.length > limit) {
        return const {'tooLarge': true};
      }
      bytes.add(part.bytes);
      if (bytes.length == part.size) break;
      if (part.bytes.isEmpty || bytes.length > part.size) throw _missing;
    } while (true);
  } on Exception {
    throw _missing;
  }
  // Read the resolved path, not the original link. If the resolved path
  // itself moved while being read, don't return the bytes.
  if (await file.access.canonical(file.resolved) != file.resolved) {
    throw _missing;
  }
  final data = bytes.takeBytes();
  if (imageType != null) {
    if (!_hasBitmapHeader(imageType, data)) return const {'binary': true};
    return {
      'data': await encodeImage(data),
      'type': imageType,
      'path': file.path,
    };
  }
  if (data.contains(0)) return const {'binary': true};
  try {
    return {'text': utf8.decode(data), 'path': file.path};
  } on FormatException {
    return const {'binary': true};
  }
}

/// The file [desktopFilePreview] finds for [path], all of it however large
/// (an APK, a PDF, a video), [LinkLimits.piece] at a time as it is sent.
Future<LinkPieces> desktopFileDownload({
  required IdeFileService files,
  required p.Context paths,
  required List<(String name, String root)> roots,
  required String path,
}) async {
  final file = await _find(files, paths, roots, path);
  final ({Uint8List bytes, int size}) first;
  try {
    first = await file.access.read(file.resolved, 0, LinkLimits.piece);
  } on Exception {
    throw _missing;
  }
  final size = first.size;
  Stream<Uint8List> pieces() async* {
    var offset = first.bytes.length;
    if (offset > 0) yield first.bytes;
    while (offset < size) {
      final part = await file.access.read(
        file.resolved,
        offset,
        math.min(LinkLimits.piece, size - offset),
      );
      // Cut short while sent: the other end is told fewer came.
      if (part.bytes.isEmpty) throw _missing;
      offset += part.bytes.length;
      yield part.bytes;
    }
  }

  return LinkPieces(size, pieces());
}

/// How [desktopFilePreview] gets at the files of a project's machine.
class _Access {
  _Access(this.paths, this._realPath, this._hasType, this.read);

  final p.Context paths;
  final Future<String> Function(String) _realPath;
  final Future<bool> Function(String, {required bool directory}) _hasType;
  final Future<({Uint8List bytes, int size})> Function(String, int, int) read;

  Future<String?> canonical(String path) async {
    try {
      var resolved = await _realPath(path);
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
      return await _hasType(path, directory: directory);
    } on Exception {
      return false;
    }
  }
}

/// The file [path] names: where it was found, and that with its links
/// followed (what is read).
Future<({String path, String resolved, _Access access})> _find(
  IdeFileService files,
  p.Context paths,
  List<(String name, String root)> roots,
  String path,
) async {
  if (path.isEmpty) throw _missing;
  path = normalizeLocalShellPath(path, paths: paths);
  if (!_ordinaryPath(paths, path)) throw _missing;

  final _Access access;
  if (isLocalFileService(files)) {
    access = _Access(
      paths,
      (path) => File(path).resolveSymbolicLinks(),
      (path, {required directory}) async =>
          await FileSystemEntity.type(path) ==
          (directory
              ? FileSystemEntityType.directory
              : FileSystemEntityType.file),
      readFileRange,
    );
  } else if (files is RemoteIdeFileService) {
    // Use the same trusted SSH connection for resolution, stat and reads.
    final client = files.host.client;
    if (client == null) throw _missing;
    access = _Access(
      paths,
      client.realPath,
      (path, {required directory}) async =>
          await client.stat(path) == (directory ? 'directory' : 'file'),
      client.readRange,
    );
  } else {
    // Do not fall back to a file service that can't resolve links and bound
    // its reads, nor read its paths on this machine instead.
    throw _missing;
  }

  final candidates = <String>{};
  if (paths.isAbsolute(path)) {
    // Any file of the machine, as the phone opens: a screenshot an agent
    // left in the temporary folder, a log, a build elsewhere.
    candidates.add(paths.normalize(path));
  } else {
    final shared = <(String name, String root)>[];
    for (final (name, folder) in roots) {
      final root = normalizeLocalShellPath(folder, paths: paths);
      if (!paths.isAbsolute(root) || !_ordinaryPath(paths, root)) continue;
      final resolved = await access.canonical(root);
      if (resolved != null && await access.isType(resolved, directory: true)) {
        shared.add((name, root));
      }
    }

    void add(String root, String relative) {
      final candidate = paths.normalize(paths.join(root, relative));
      if (paths.isWithin(root, candidate)) candidates.add(candidate);
    }

    final parts = paths.split(path);
    if (parts.length > 1) {
      for (final (name, root) in shared) {
        if (name.isNotEmpty && paths.equals(name, parts.first)) {
          add(root, paths.joinAll(parts.skip(1)));
        }
      }
    }
    for (final (_, root) in shared) {
      add(root, path);
    }
  }

  for (final candidate in candidates) {
    final resolved = await access.canonical(candidate);
    if (resolved != null && await access.isType(resolved, directory: false)) {
      return (path: candidate, resolved: resolved, access: access);
    }
  }
  throw _missing;
}

/// Reject Windows device namespaces, drive-relative paths and alternate data
/// streams. Files in them aren't ordinary paths of the machine.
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
