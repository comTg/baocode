import 'dart:convert';
import 'dart:io';

import 'package:bao_link/bao_link_io.dart';
import 'package:bao_remote/local.dart' show runCommandOnProcessIsolate;
import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/data_dir.dart';
import '../platform/event_log.dart';
import 'link_platform.dart';

LinkPlatform? currentLinkPlatform() => IoLinkPlatform();

/// This machine's: an iroh node, the data folder's `state/mobile.json`.
class IoLinkPlatform implements LinkPlatform {
  /// The file at [path] instead, e.g. under test.
  IoLinkPlatform({this.path}) {
    IrohLinkNode.onLog ??= (line) => appEvent('iroh', line);
  }

  final String? path;

  File get _file =>
      File(path ?? p.join(DataDirectory.current.stateDir, 'mobile.json'));

  @override
  Future<Map<String, Object?>> read() async {
    try {
      final file = _file;
      if (!await file.exists()) return const {};
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map<String, Object?> ? decoded : const {};
    } on Object {
      return const {};
    }
  }

  @override
  Future<void> write(Map<String, Object?> json) async {
    final file = _file;
    await file.parent.create(recursive: true);
    await writeFileAtomically(
      file,
      const JsonEncoder.withIndent('  ').convert(json),
    );
    if (!Platform.isWindows) {
      // The desktop's private key: the user's only.
      await Process.run('chmod', [
        '600',
        file.path,
      ]).catchError((Object _) => ProcessResult(0, 1, '', ''));
    }
  }

  @override
  Future<LinkNode> bind(
    LinkIdentity identity, {
    required List<String> relays,
    required int port,
    bool strictPort = false,
    bool portmap = true,
    List<String> externalAddrs = const [],
  }) => IrohLinkNode.bind(
    identity: identity,
    relays: relays,
    port: port,
    strictPort: strictPort,
    accept: true,
    portmap: portmap,
    externalAddrs: externalAddrs,
  );

  @override
  Future<LinkAdvertising?> advertise(LinkAdvert advert) async {
    try {
      final broadcast = BonsoirBroadcast(
        printLogs: false,
        service: BonsoirService(
          name: advert.name.isEmpty ? 'BaoCode' : advert.name,
          type: LinkDiscovery.type,
          port: advert.port,
          attributes: advert.attributes,
        ),
      );
      await broadcast.initialize();
      await broadcast.start();
      return _Advertising(broadcast);
    } on Object catch (error) {
      // Not found on the LAN, then: the addresses kept still work.
      debugPrint('Not advertised on the LAN: $error');
      return null;
    }
  }

  DeviceInfo? _device;

  @override
  Future<DeviceInfo> device() async => _device ??= DeviceInfo(
    name: await _name(),
    kind: Platform.isMacOS
        ? 'mac'
        : Platform.isWindows
        ? 'windows'
        : 'linux',
    system: await _system(),
    laptop: await _laptop(),
  );

  static Future<String?> _run(String command, List<String> arguments) async {
    try {
      final result = await runCommandOnProcessIsolate(command, arguments);
      if (result.exitCode != 0) return null;
      final out = '${result.stdout}'.trim();
      return out.isEmpty ? null : out;
    } on Object {
      return null;
    }
  }

  /// The name the user gave the computer: macOS's Computer Name (with its
  /// spaces and apostrophes), else the host's.
  static Future<String> _name() async {
    if (Platform.isMacOS) {
      if (await _run('scutil', ['--get', 'ComputerName']) case final name?) {
        return name;
      }
    }
    if (Platform.isWindows) {
      if (Platform.environment['COMPUTERNAME'] case final name?) return name;
    }
    final host = Platform.localHostname;
    return host.endsWith('.local')
        ? host.substring(0, host.length - '.local'.length)
        : host;
  }

  /// `macOS 26.1`, `Windows 11 Pro`, `Ubuntu 24.04 LTS`.
  static Future<String> _system() async {
    if (Platform.isMacOS) {
      final version = await _run('sw_vers', ['-productVersion']);
      return version == null ? 'macOS' : 'macOS $version';
    }
    final version = Platform.operatingSystemVersion;
    if (Platform.isWindows) {
      // `"Windows 10 Pro" 10.0 (Build 26100)`: 11 from build 22000.
      final name = RegExp(r'"([^"]+)"').firstMatch(version)?[1] ?? 'Windows';
      final build = int.tryParse(
        RegExp(r'Build (\d+)').firstMatch(version)?[1] ?? '',
      );
      return build != null && build >= 22000
          ? name.replaceFirst('Windows 10', 'Windows 11')
          : name;
    }
    try {
      for (final line in await File('/etc/os-release').readAsLines()) {
        if (line.startsWith('PRETTY_NAME=')) {
          return line.substring('PRETTY_NAME='.length).replaceAll('"', '');
        }
      }
    } on Object {
      // Not there.
    }
    return 'Linux';
  }

  static Future<bool> _laptop() async {
    if (Platform.isMacOS) {
      final model = await _run('sysctl', ['-n', 'hw.model']);
      return model?.contains('Book') ?? true;
    }
    return false;
  }

  final Map<String, (DateTime, String?)> _branches = {};

  @override
  Future<(int, Object?)> postJson(Uri url, Map<String, Object?> body) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.postUrl(url)
        ..headers.contentType = ContentType.json
        ..add(utf8.encode(jsonEncode(body)));
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final text = await response.transform(utf8.decoder).join();
      Object? json;
      try {
        json = text.isEmpty ? null : jsonDecode(text);
      } on FormatException {
        json = null;
      }
      return (response.statusCode, json);
    } finally {
      client.close();
    }
  }

  @override
  Future<bool> probeRelay(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(Uri.parse('$url/ping'));
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      await response.drain<void>();
      return response.statusCode == 200;
    } on Object {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  @override
  String? branchOf(String folder) {
    final now = DateTime.now();
    if (_branches[folder] case (final at, final branch)
        when now.difference(at) < const Duration(seconds: 20)) {
      return branch;
    }
    final branch = _readBranch(folder);
    _branches[folder] = (now, branch);
    return branch;
  }

  static String? _readBranch(String folder) {
    try {
      final git = _gitDirAt(folder);
      return git == null ? null : _headOf(git);
    } on FileSystemException {
      return null;
    }
  }

  /// The Git directory each followed conversation's HEAD is read from (null:
  /// no repository), by folder and work path, and when it was found.
  /// Finding it lists the repository's worktrees: done again only after a
  /// while, or once that HEAD is gone. HEAD itself is read on every call.
  final Map<(String, String?), (DateTime, String?)> _sessionGitDirs = {};

  @override
  String? sessionBranchOf(String folder, String? workPath) {
    final key = (folder, workPath);
    final now = DateTime.now();
    final String? git;
    if (_sessionGitDirs[key] case (final at, final found)
        when now.difference(at) < const Duration(seconds: 30)) {
      git = found;
    } else {
      // Work paths come and go as agents move: keep the recent ones.
      if (_sessionGitDirs.length >= 64) _sessionGitDirs.clear();
      try {
        git = _sessionGitDir(folder, workPath);
      } on FileSystemException {
        return null; // Not kept: tried again on the next call.
      }
      _sessionGitDirs[key] = (now, git);
    }
    if (git == null) return null;
    String? head;
    try {
      head = _headOf(git);
    } on FileSystemException {
      head = null;
    }
    // A worktree removed, say: found anew on the next call.
    if (head == null) _sessionGitDirs.remove(key);
    return head;
  }

  /// The Git directory of [folder]'s repository, or of its worktree that
  /// [workPath] is in. Throws [FileSystemException] when it cannot tell.
  static String? _sessionGitDir(String folder, String? workPath) {
    for (var root = p.normalize(folder); ;) {
      if (_gitDirAt(root) case final git?) {
        return _worktreeGitDir(git, workPath) ?? git;
      }
      final parent = p.dirname(root);
      if (parent == root) return null;
      root = parent;
    }
  }

  /// A worktree's `.git` is a pointer to its own Git directory.
  static String? _gitDirAt(String root) {
    final dotGit = p.join(root, '.git');
    if (Directory(dotGit).existsSync()) return dotGit;
    final pointer = File(dotGit);
    if (!pointer.existsSync()) return null;
    const prefix = 'gitdir:';
    final line = pointer.readAsStringSync().trim();
    if (!line.startsWith(prefix)) return null;
    return p.normalize(p.join(root, line.substring(prefix.length).trim()));
  }

  /// Only match paths against this repository's registered worktrees. The
  /// path from the conversation is never itself opened on the host.
  static String? _worktreeGitDir(String git, String? workPath) {
    if (workPath == null || !p.isAbsolute(workPath)) return null;
    final where = p.normalize(workPath);
    final common = _readPath(git, 'commondir') ?? git;
    final entries = Directory(p.join(common, 'worktrees'));
    String? best;
    var longest = -1;
    void match(String root, String admin, {String? marker}) {
      if (root.length > longest &&
          (p.equals(root, where) || p.isWithin(root, where)) &&
          (marker == null || File(marker).existsSync())) {
        best = admin;
        longest = root.length;
      }
    }

    if (p.basename(common) == '.git') match(p.dirname(common), common);
    if (entries.existsSync()) {
      for (final entry
          in entries.listSync(followLinks: false).whereType<Directory>()) {
        final dotGit = _readPath(entry.path, 'gitdir');
        if (dotGit == null || p.basename(dotGit) != '.git') continue;
        // Ignore registrations for worktrees already removed from disk.
        match(p.dirname(dotGit), entry.path, marker: dotGit);
      }
    }
    return best;
  }

  static String? _readPath(String dir, String name) {
    final file = File(p.join(dir, name));
    if (!file.existsSync()) return null;
    final value = file.readAsStringSync().trim();
    return value.isEmpty ? null : p.normalize(p.join(dir, value));
  }

  /// A checked-out branch, or the short commit when HEAD is detached.
  static String? _headOf(String git) {
    final head = File(p.join(git, 'HEAD'));
    if (!head.existsSync()) return null;
    final text = head.readAsStringSync().trim();
    const prefix = 'ref: refs/heads/';
    if (text.startsWith(prefix)) return text.substring(prefix.length);
    return _commitId.hasMatch(text) ? text.substring(0, 7) : null;
  }

  static final _commitId = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$');
}

class _Advertising implements LinkAdvertising {
  _Advertising(this._broadcast);

  final BonsoirBroadcast _broadcast;

  @override
  Future<void> stop() async {
    try {
      await _broadcast.stop();
    } on Object {
      // Gone already.
    }
  }
}
