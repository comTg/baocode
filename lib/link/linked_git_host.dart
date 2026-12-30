import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:bao_remote/local.dart' show readFileRange, runGit;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../ide/git/git_service.dart';
import '../platform/native_path.dart';
import '../remote/project_host.dart';
import '../remote/ssh_host.dart';
import '../workspace/agent_work_path.dart';
import '../workspace/workspace.dart';

const _missing = LinkRemoteException(LinkErrors.notFound, 'No Git change');
const _unavailable = LinkRemoteException(
  LinkErrors.notFound,
  'Git unavailable',
);
const _maxRoots = 16;
const _maxRows = 1500;
const _statusBudget = LinkLimits.file;
const _sideLimit = LinkLimits.file ~/ 2;
// An object missing from a partial clone must not be fetched. Apply this to
// object reads, not to record-limited calls (the runner takes another path
// when given a custom environment).
const _gitEnvironment = {'GIT_NO_LAZY_FETCH': '1'};

/// Changed files of the conversation's checkout(s), without host paths or
/// object names in the response.
Future<Map<String, Object?>> linkedGitStatus(
  Workspace workspace,
  AgentThread thread, {
  bool countOnly = false,
}) async {
  final selection = _Selection(workspace, thread);
  var count = 0;
  final repositories = <Map<String, Object?>>[];
  var rowsLeft = _maxRows;
  // Leave space for the bounded repository labels, branches and envelopes.
  var bytesLeft = _statusBudget - 64 * 1024;
  try {
    for (final repo in await selection.repositories()) {
      final snapshot = await repo.status();
      if (countOnly) {
        count += snapshot.changes.length;
        continue;
      }
      final changes = <Map<String, Object?>>[];
      var truncated = snapshot.truncated;
      for (final change in snapshot.changes) {
        final row = change.toJson();
        final size = utf8.encode(jsonEncode(row)).length + 1;
        if (rowsLeft == 0 || size > bytesLeft) {
          truncated = true;
          break;
        }
        changes.add(row);
        rowsLeft--;
        bytesLeft -= size;
      }
      repositories.add({
        'id': repo.id,
        'label': repo.label,
        'branch': ?snapshot.branch,
        if (truncated) 'truncated': true,
        'changes': changes,
      });
    }
  } on Exception {
    throw _unavailable;
  }
  selection.check();
  return countOnly ? {'count': count} : {'repositories': repositories};
}

/// HEAD → index, index → working file, empty → untracked, or ours → working
/// file for conflicts. Only a row in the current status can select either side,
/// and neither side of a [sensitive] file is given.
Future<Map<String, Object?>> linkedGitDiff(
  Workspace workspace,
  AgentThread thread, {
  required String repository,
  required String path,
  required String group,
  bool Function(String path)? sensitive,
}) async {
  final selection = _Selection(workspace, thread);
  if (!_oid.hasMatch(repository) ||
      !_portable(path) ||
      !_Group.values.any((value) => value.name == group)) {
    throw _missing;
  }
  try {
    final repo = (await selection.repositories())
        .where((repo) => repo.id == repository)
        .firstOrNull;
    if (repo == null || !repo.accepts(path)) throw _missing;
    final change = (await repo.status()).changes
        .where((change) => change.path == path && change.group.name == group)
        .firstOrNull;
    if (change == null) throw _missing;
    for (final file in [path, ?change.oldPath]) {
      final full = repo.host.paths.joinAll([repo.root, ...file.split('/')]);
      if (sensitive?.call(full) ?? false) throw _missing;
    }
    selection.check();
    if (change.nonBlob) throw _PreviewUnavailable.binary;
    final original = await repo.blob(change.before);
    final modified = change.working
        ? await repo.workingFile(path)
        : await repo.blob(change.after);
    selection.check();
    final result = {'original': original, 'modified': modified};
    // JSON can expand otherwise small text (for example, control characters).
    if (utf8.encode(jsonEncode(result)).length > LinkLimits.piece) {
      return const {'tooLarge': true};
    }
    return result;
  } on _PreviewUnavailable catch (error) {
    selection.check();
    return error == _PreviewUnavailable.binary
        ? const {'binary': true}
        : const {'tooLarge': true};
  } on Exception {
    throw _missing;
  }
}

/// The only inputs to checkout discovery are the session's registered folders
/// and the agent's position among *those repositories'* Git worktrees.
class _Selection {
  _Selection(this.workspace, this.thread) : project = thread.project {
    if (!workspace.threads.contains(thread) ||
        !workspace.projects.contains(project)) {
      throw _missing;
    }
    folders = _folders().toList();
    workPath = _workPath();
  }

  final Workspace workspace;
  final AgentThread thread;
  final Project project;
  late final List<String> folders;
  late final String? workPath;

  Iterable<String> _folders() =>
      workspace.multiRootAt(project.path)?.folders.take(_maxRoots) ??
      [project.root];

  String? _workPath() =>
      (thread.isOpen ? agentWorkPathOf(thread.session) : null) ??
      thread.record?.cwd;

  void check() {
    if (thread.project != project ||
        !workspace.threads.contains(thread) ||
        !workspace.projects.contains(project) ||
        _workPath() != workPath ||
        !_sameFolders()) {
      throw _missing;
    }
  }

  bool _sameFolders() {
    final current = _folders().toList();
    return current.length == folders.length &&
        current.indexed.every((entry) => folders[entry.$1] == entry.$2);
  }

  Future<List<_Repository>> repositories() async {
    final host = ProjectHost.of(project.path);
    final _Host io;
    if (host is SshHost) {
      // Use one connection for resolution, Git and reads. Never fall back to
      // running a remote checkout's paths on the local computer.
      final client = await host.ready;
      io = _Host(
        host.name,
        host.paths,
        client.realPath,
        client.stat,
        client.readRange,
        (root, args, limit) => client.git(
          args,
          cwd: root,
          limit: limit,
          environment: limit == null ? _gitEnvironment : null,
        ),
      );
    } else {
      io = _Host(
        null,
        host.paths,
        (path) => File(path).resolveSymbolicLinks(),
        (path) async => switch (await FileSystemEntity.type(path)) {
          FileSystemEntityType.file => 'file',
          FileSystemEntityType.directory => 'directory',
          _ => '',
        },
        readFileRange,
        (root, args, limit) => runGit(
          args,
          workingDirectory: root,
          limit: limit,
          environment: limit == null ? _gitEnvironment : null,
        ),
      );
    }
    final paths = io.paths;
    final agentPath = switch (workPath) {
      final path? => io.absolute(path),
      _ => null,
    };
    final repos = <_Repository>[];
    for (final folder in folders) {
      final registered = await io.canonical(folder);
      if (registered == null || await io.type(registered) != 'directory') {
        continue;
      }
      final git = io.service(registered);
      final top = await git.repositoryRoot();
      if (top == null) continue;
      final root = await io.canonical(top);
      if (root == null || !_contains(paths, root, registered)) continue;
      final scope = paths.relative(registered, from: root);
      var checkout = root;
      if (agentPath != null) {
        final worktrees = await git.worktrees();
        final target = agentShownWorktree(
          root: root,
          worktrees: worktrees.where((w) => !w.prunable).toList(),
          paths: paths,
          agentPath: agentPath,
        );
        if (target != null) {
          final resolved = await io.canonical(target);
          // The registered linked checkout may have moved or been replaced
          // with an unrelated repository. Check its root and common Git dir.
          if (resolved == null || !paths.equals(resolved, target)) continue;
          final targetTop = await io.service(resolved).repositoryRoot();
          final common = await io.commonDirectory(root);
          final targetCommon = await io.commonDirectory(resolved);
          if (targetTop == null ||
              !paths.equals(targetTop, resolved) ||
              common == null ||
              targetCommon == null ||
              !paths.equals(common, targetCommon)) {
            continue;
          }
          checkout = resolved;
        }
      }
      final relative = scope == '.' ? '' : paths.split(scope).join('/');
      if (relative.isNotEmpty && !io.safePath(relative)) continue;
      final repo = repos
          .where((r) => paths.equals(r.root, checkout))
          .firstOrNull;
      if (repo == null) {
        repos.add(_Repository(io, checkout, relative));
      } else {
        repo.scopes.add(relative);
      }
    }
    check();
    return repos;
  }
}

bool _contains(p.Context paths, String root, String path) =>
    paths.equals(root, path) || paths.isWithin(root, path);

final _drive = RegExp(r'^[a-zA-Z]:[\\/]');
final _device = RegExp(
  r'^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³]) *(?:\.|$)',
  caseSensitive: false,
);
final _oid = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$');

bool _portable(String path) =>
    path.isNotEmpty &&
    path.length <= 4096 &&
    !path.contains(RegExp(r'[\\\x00]')) &&
    path
        .split('/')
        .every(
          (part) =>
              part.isNotEmpty &&
              part != '.' &&
              part != '..' &&
              part.toLowerCase() != '.git',
        );

class _Host {
  _Host(this.name, this.paths, this.realPath, this.type, this.read, this._run);

  final String? name;
  final p.Context paths;
  final Future<String> Function(String) realPath;
  final Future<String?> Function(String) type;
  final Future<({Uint8List bytes, int size})> Function(String, int, int) read;
  final Future<IdeGitOutput> Function(String, List<String>, int?) _run;

  bool get windows => paths.style == p.Style.windows;

  bool _ordinaryPart(String part) =>
      !part.contains(':') &&
      !part.endsWith('.') &&
      !part.endsWith(' ') &&
      !_device.hasMatch(part);

  bool safePath(String path) =>
      _portable(path) && (!windows || path.split('/').every(_ordinaryPart));

  String? absolute(String path) {
    if (path.contains('\x00')) return null;
    if (windows) {
      if (path.startsWith(r'\\?\UNC\')) {
        path = r'\\' + path.substring(8);
      } else if (path.startsWith(r'\\?\') &&
          _drive.hasMatch(path.substring(4))) {
        path = path.substring(4);
      }
      path = nativePath(path, paths);
      if (path.startsWith('//')) path = path.replaceAll('/', r'\');
      final rest = _drive.hasMatch(path) ? path.substring(3) : path;
      if (rest.startsWith(r'\\.\') ||
          rest.startsWith(r'\\?\') ||
          paths.isRootRelative(path) ||
          paths
              .split(rest)
              .any(
                (part) => part != '.' && part != '..' && !_ordinaryPart(part),
              )) {
        return null;
      }
    }
    return paths.isAbsolute(path) ? paths.normalize(path) : null;
  }

  Future<String?> canonical(String path) async {
    final full = absolute(path);
    if (full == null) return null;
    try {
      return absolute(await realPath(full));
    } on Exception {
      return null;
    }
  }

  Future<IdeGitOutput> git(String root, List<String> args, {int? limit}) =>
      _run(root, [
        '--no-replace-objects', '-c', 'protocol.allow=never',
        // A protocol-specific setting can override the default above.
        '-c', 'protocol.file.allow=never', '-c', 'protocol.http.allow=never',
        '-c', 'protocol.https.allow=never', '-c', 'protocol.ssh.allow=never',
        '-c', 'protocol.git.allow=never', '-c', 'protocol.ext.allow=never',
        ...args,
      ], limit);

  IdeGitService service(String folder) => IdeGitService(
    folder,
    pathContext: paths,
    runner: (args, {required workingDirectory, limit, stdin, environment}) =>
        git(workingDirectory, args, limit: limit),
  );

  Future<String?> commonDirectory(String root) async {
    final result = await git(root, ['rev-parse', '--git-common-dir']);
    if (result.exitCode != 0) return null;
    return canonical(paths.join(root, _line(result.stdout)));
  }
}

String _line(String output) => output.replaceFirst(RegExp(r'\r?\n$'), '');

class _Repository {
  _Repository(this.host, this.root, String scope) : scopes = {scope};

  final _Host host;
  final String root;
  final Set<String> scopes;

  String get id =>
      sha256.convert(utf8.encode(jsonEncode([host.name, root]))).toString();
  String get label => _short(host.paths.basename(root), fallback: 'Git');

  bool accepts(String path) =>
      host.safePath(path) &&
      scopes.any((scope) => scope.isEmpty || host.paths.isWithin(scope, path));

  Future<_Snapshot> status() async {
    // status may run a configured clean/process filter when comparing a
    // working file. The link must not invoke it, including for same-size
    // edits. Override configured drivers, and skip submodule status commands.
    final configured = await host.git(root, [
      'config',
      '-z',
      '--name-only',
      '--get-regexp',
      r'^filter\..*\.(clean|process|required)$',
    ], limit: 128);
    if (configured.truncated || configured.exitCode > 1) throw _unavailable;
    final disabled = <String>{};
    if (configured.exitCode == 0) {
      for (final key in configured.stdout.split('\x00')) {
        if (key.isEmpty) continue;
        if (!RegExp(r'^filter\.[^=\x00-\x1f]*\.(?:clean|process|required)$')
            .hasMatch(key)) {
          throw _unavailable;
        }
        disabled.add(key.substring(0, key.lastIndexOf('.')));
      }
    }
    final output = await host.git(root, [
      '--literal-pathspecs',
      for (final filter in disabled) ...[
        '-c',
        '$filter.clean=',
        '-c',
        '$filter.process=',
        '-c',
        '$filter.required=false',
      ],
      '-c',
      'status.submoduleSummary=false',
      '-c',
      'status.renameLimit=$_maxRows',
      'status',
      '--porcelain=v2',
      '--branch',
      '-z',
      '--untracked-files=all',
      '--ignore-submodules=all',
      '--renames',
      '--',
      if (!scopes.contains('')) ...scopes,
    ], limit: _maxRows + 8);
    if (output.exitCode != 0) throw _unavailable;
    return _parse(output);
  }

  _Snapshot _parse(IdeGitOutput output) {
    String? branch;
    final changes = <_Change>[];
    final fields = output.stdout.split('\x00');
    for (var index = 0; index < fields.length; index++) {
      final record = fields[index];
      if (record.startsWith('# branch.head ')) {
        final head = record.substring('# branch.head '.length);
        if (head != '(detached)') branch = _short(head);
        continue;
      }
      if (record.isEmpty || record.startsWith('#')) continue;
      final kind = record[0];
      final count = switch (kind) {
        '1' => 8,
        '2' => 9,
        'u' => 10,
        '?' => 1,
        _ => 0,
      };
      if (count == 0) continue;
      // Split only the fixed prefix. A path may itself contain arbitrary
      // spaces or newlines, and rename sources are another NUL record.
      final info = <String>[];
      var offset = 0;
      while (info.length < count) {
        final at = record.indexOf(' ', offset);
        if (at < 0) break;
        info.add(record.substring(offset, at));
        offset = at + 1;
      }
      if (info.length != count) continue;
      final path = record.substring(offset);
      final oldPath = kind == '2' ? fields.elementAtOrNull(++index) : null;
      if (oldPath == '' && output.truncated) break;
      if (!accepts(path)) continue;
      switch (kind) {
        case '?':
          changes.add(_Change(path, _Group.untracked, '?', working: true));
        case 'u':
          changes.add(
            _Change(
              path,
              _Group.conflict,
              info[1],
              before: info[8],
              working: info[6] != '000000',
              nonBlob: info[2].startsWith('S'),
            ),
          );
        case '1' || '2':
          final code = info[1];
          if (code.length != 2) continue;
          final rename = oldPath != null && accepts(oldPath) ? oldPath : null;
          final submodule = info[2].startsWith('S');
          if (code[0] != '.') {
            changes.add(
              _Change(
                path,
                _Group.staged,
                oldPath != null && rename == null ? 'A' : code[0],
                oldPath: rename,
                before: oldPath != null && rename == null ? null : info[6],
                after: info[7],
                nonBlob: submodule,
              ),
            );
          }
          if (code[1] != '.') {
            changes.add(
              _Change(
                path,
                _Group.unstaged,
                code[0] == '.' && oldPath != null && rename == null
                    ? 'A'
                    : code[1],
                oldPath: code[0] == '.' ? rename : null,
                before: code[0] == '.' && oldPath != null && rename == null
                    ? null
                    : info[7],
                working: code[1] != 'D',
                nonBlob: submodule,
              ),
            );
          }
      }
    }
    return (branch: branch, changes: changes, truncated: output.truncated);
  }

  Future<String> blob(String? oid) async {
    if (oid == null) return '';
    if (!_oid.hasMatch(oid)) throw _missing;
    if (!oid.contains(RegExp(r'[1-9a-f]'))) return '';
    final size = await host.git(root, ['cat-file', '-s', oid]);
    final length = int.tryParse(_line(size.stdout));
    if (size.exitCode != 0 || length == null || length < 0) throw _missing;
    if (length > _sideLimit) throw _PreviewUnavailable.tooLarge;
    final IdeGitOutput data;
    try {
      data = await host.git(root, ['cat-file', 'blob', oid]);
    } on FormatException {
      // Not UTF-8, here or on a remote host.
      throw _PreviewUnavailable.binary;
    } on IdeGitException catch (error) {
      if (error.message == 'Git returned text that is not UTF-8.') {
        throw _PreviewUnavailable.binary;
      }
      rethrow;
    }
    if (data.exitCode != 0 || utf8.encode(data.stdout).length != length) {
      throw _missing;
    }
    if (data.stdout.contains('\x00')) throw _PreviewUnavailable.binary;
    return data.stdout;
  }

  Future<String> workingFile(String path) async {
    final paths = host.paths;
    final full = paths.joinAll([root, ...path.split('/')]);
    // Reject symlinks and junctions in any component after the canonical
    // checkout root. Recheck after the bounded read to catch replacements.
    Future<void> check() async {
      final resolved = await host.canonical(full);
      if (resolved == null ||
          !paths.equals(full, resolved) ||
          !paths.isWithin(root, resolved) ||
          await host.type(resolved) != 'file') {
        throw _missing;
      }
    }

    await check();
    final part = await host.read(full, 0, _sideLimit + 1);
    await check();
    if (part.size > _sideLimit || part.bytes.length > _sideLimit) {
      throw _PreviewUnavailable.tooLarge;
    }
    if (part.size != part.bytes.length) throw _missing;
    if (part.bytes.contains(0)) throw _PreviewUnavailable.binary;
    try {
      return utf8.decode(part.bytes);
    } on FormatException {
      throw _PreviewUnavailable.binary;
    }
  }
}

String _short(String text, {String fallback = ''}) =>
    text.isEmpty ? fallback : String.fromCharCodes(text.runes.take(256));

typedef _Snapshot = ({String? branch, List<_Change> changes, bool truncated});

enum _Group { staged, unstaged, untracked, conflict }

enum _PreviewUnavailable implements Exception { binary, tooLarge }

class _Change {
  const _Change(
    this.path,
    this.group,
    this.status, {
    this.oldPath,
    this.before,
    this.after,
    this.working = false,
    this.nonBlob = false,
  });

  final String path;
  final _Group group;
  final String status;
  final String? oldPath;
  final String? before;
  final String? after;
  final bool working;
  final bool nonBlob;

  Map<String, Object?> toJson() => {
    'path': path,
    'group': group.name,
    'status': status,
    'oldPath': ?oldPath,
  };
}
