import 'dart:convert';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:bao_remote/search.dart';
import 'package:path/path.dart' as p;

import '../ide/file_service.dart';
import '../ide/host_paths.dart';

/// A project's files on a linked desktop, read through the link as the
/// phone reads them ([LinkMethods.folder], [LinkMethods.read],
/// [LinkMethods.download], [LinkMethods.files]): listed, read and saved
/// here, never changed there.
class LinkedProjectFiles implements IdeHostFiles {
  LinkedProjectFiles(this.peer, {required this.project, required this.root})
    : paths = hostPathsFor(root);

  /// The connection to the host, this one's only: gone, so are its files.
  final LinkPeer peer;

  /// The project's id on the host ([ProjectInfo.id]).
  final String project;

  /// Its folder there ([ProjectInfo.path]), the tree's root.
  final String root;

  /// How the host spells paths.
  final p.Context paths;

  /// The most read as text past the checks (Open Anyway), as this
  /// machine's files read.
  static const forcedLimit = 64 * 1024 * 1024;

  /// [path] as the host's requests name it: from the project's folder,
  /// `/`-separated, as the phone names its files (a workspace's folder
  /// first, by its name); a file elsewhere by its full path.
  String _named(String path) {
    if (paths.equals(path, root)) return '';
    if (paths.isWithin(root, path)) {
      return paths.relative(path, from: root).replaceAll(r'\', '/');
    }
    return path;
  }

  Future<Object?> _call(String method, String path) async {
    try {
      return await peer.call(method, {
        'project': project,
        'path': _named(path),
      });
    } on LinkRemoteException catch (error) {
      if (error.code == LinkErrors.notFound) {
        throw IdeFileNotFoundException(path);
      }
      rethrow;
    }
  }

  @override
  Future<List<IdeFile>> list(String directory) async {
    final reply = await _call(LinkMethods.folder, directory);
    if (reply is! Map) throw const FormatException('Invalid folder');
    List<String> names(Object? json) => [
      for (final name in json is List ? json : const [])
        if (name is String && name.isNotEmpty) name,
    ];
    return [
      for (final name in names(reply['folders']))
        IdeFile(paths.join(directory, name), name, isDirectory: true),
      for (final name in names(reply['files']))
        IdeFile(paths.join(directory, name), name, isDirectory: false),
    ];
  }

  @override
  Future<String> read(String path, {bool force = false}) async {
    if (force) {
      final pieces = await download(path);
      if (pieces.size > forcedLimit) {
        // Given up: the host stops sending them.
        pieces.bytes.listen(null).cancel().ignore();
        throw IdeFileTooLargeException(path, pieces.size);
      }
      return utf8.decode(await _collect(pieces), allowMalformed: true);
    }
    return switch (await _call(LinkMethods.read, path)) {
      {'text': final String text} => text,
      {'binary': true} => throw IdeBinaryFileException(path),
      {'tooLarge': true, 'size': final int size} =>
        throw IdeFileTooLargeException(path, size),
      _ => throw const FormatException('Invalid file'),
    };
  }

  /// [path]'s bytes as they come, however many ([LinkMethods.download]).
  Future<LinkPieces> download(String path) async {
    final Object? reply;
    try {
      reply = await peer.fetch(LinkMethods.download, {
        'project': project,
        'path': _named(path),
        'pieces': true,
      });
    } on LinkRemoteException catch (error) {
      if (error.code == LinkErrors.notFound) {
        throw IdeFileNotFoundException(path);
      }
      rethrow;
    }
    if (reply is LinkPieces) return reply;
    throw const FormatException('Invalid download');
  }

  @override
  Future<Uint8List> readBytes(String path) async =>
      _collect(await download(path));

  static Future<Uint8List> _collect(LinkPieces pieces) async {
    final bytes = BytesBuilder(copy: false);
    await for (final piece in pieces.bytes) {
      bytes.add(piece);
    }
    return bytes.takeBytes();
  }

  @override
  Future<IdeFileListing> listProject(String root, {int limit = 50000}) async {
    final reply = await peer.call(LinkMethods.files, {'project': project});
    if (reply is! Map) throw const FormatException('Invalid files');
    final listed = [
      for (final path in reply['paths'] is List ? reply['paths'] as List : [])
        if (path is String && path.isNotEmpty)
          paths.normalize(paths.join(this.root, path)),
    ];
    return IdeFileListing(
      listed.take(limit).toList(),
      truncated: reply['truncated'] == true || listed.length > limit,
    );
  }

  /// Not followed: the tree is read again as asked (its Refresh).
  @override
  Stream<void> watchDirectory(String directory) => const Stream.empty();

  /// The host searches no text for a desktop.
  @override
  Stream<Object> searchText(String root, IdeTextQuery query) =>
      Stream.error(UnsupportedError('Searching a linked desktop'));

  // Nothing of the host's is changed from here.

  @override
  Future<void> write(String path, String text, {String? expectedText}) =>
      Future.error(IdeFileAccessDeniedException(path));

  @override
  Future<void> create(String path, {bool directory = false}) =>
      Future.error(IdeFileAccessDeniedException(path));

  @override
  Future<void> rename(String from, String to) =>
      Future.error(IdeFileAccessDeniedException(from));

  @override
  Future<void> copy(String from, String to) =>
      Future.error(IdeFileAccessDeniedException(to));

  @override
  Future<void> delete(String path) =>
      Future.error(IdeFileAccessDeniedException(path));

  @override
  Future<void> writeBytes(String path, Uint8List bytes) =>
      Future.error(IdeFileAccessDeniedException(path));
}
