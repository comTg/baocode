import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart'
    show AgentPaths, SessionStore, newUuid;
import 'package:bao_remote/acp.dart' show AcpProcessTransport, AcpTransport;
import 'package:bao_remote/local.dart' show AppPaths, ClaudeEnvironment;
import 'package:path/path.dart' as p;

import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart';
import 'qoder_edition.dart';
import 'qoder_transport_core.dart';
import 'qoder_usage_daemon.dart';

Future<ClaudeCodeTransport> startQoder(
  ClaudeLaunch launch,
  QoderEdition edition,
) async {
  _requireDesktop();
  if (!await Directory(launch.cwd).exists()) {
    throw ClaudeFolderGone(launch.cwd);
  }
  final cwd = p.normalize(p.absolute(launch.cwd));
  final env = await ClaudeEnvironment.of();
  final paths = AgentPaths.from({
    ...env,
    ...ClaudeEnvironment.stateDirectory(env),
  });
  final id = launch.resume ?? newUuid();
  if (launch.resume != null && !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
    throw ClaudeUnavailable('Invalid ${edition.label} conversation ID.');
  }
  final file =
      (launch.resume == null ? null : paths.findSession(id)) ??
      paths.sessionFile(cwd, id);
  final store = launch.resume != null && await File(file).exists()
      ? await SessionStore.resumeAsync(
          sessionId: id,
          cwd: cwd,
          file: file,
          persist: launch.persist,
        )
      : SessionStore(
          sessionId: id,
          cwd: cwd,
          file: launch.persist ? file : null,
        );
  final remoteId = QoderTransport.savedSessionId(store, edition);
  if (launch.resume != null && remoteId == null) {
    throw ClaudeUnavailable(
      'This conversation has no saved ${edition.label} session to continue.',
    );
  }
  final wire = await _start(cwd, edition, environment: env);
  return QoderTransport.start(
    wire,
    launch,
    store,
    edition: edition,
    resume: remoteId,
    personalAccessToken: _environmentValue(env, edition.tokenVariable),
  );
}

Future<List<RemoteModel>> listQoderModels(QoderEdition edition) =>
    _inScratch((cwd) async {
      final env = await ClaudeEnvironment.of();
      final adapter = await QoderTransport.start(
        await _start(cwd, edition, environment: env, noTools: true),
        ClaudeLaunch(cwd: cwd, persist: false),
        SessionStore(sessionId: newUuid(), cwd: cwd),
        edition: edition,
        denyPermissions: true,
        personalAccessToken: _environmentValue(env, edition.tokenVariable),
      );
      try {
        return adapter.models;
      } finally {
        await _close(adapter);
      }
    });

Future<QoderAccountData?> queryQoderAccount(QoderEdition edition) =>
    _inScratch((cwd) async {
      final environment = _editionEnvironment(
        await ClaudeEnvironment.of(),
        edition,
      );
      final wire = await _spawn(cwd, edition, environment, [
        '--sdk',
        '--tools',
        '',
        '--strict-mcp-config',
      ], sdk: true);
      return readQoderAccountUsage(
        wire,
        token: _environmentValue(environment, edition.tokenVariable),
      );
    });

Future<ClaudeTimedAnswer> timeQoderAnswer(
  QoderEdition edition,
  String system,
  String prompt, {
  required String model,
  Future<void>? cancel,
}) async {
  final cancelled = Completer<void>();
  if (cancel != null) {
    unawaited(
      cancel.then<void>(
        (_) => cancelled.complete(),
        onError: (Object _, StackTrace _) => cancelled.complete(),
      ),
    );
  }
  final answer = _inScratch((cwd) async {
    if (cancelled.isCompleted) throw const ClaudeHaikuCancelled();
    final env = await ClaudeEnvironment.of();
    final wire = await _start(cwd, edition, environment: env, noTools: true);
    if (cancelled.isCompleted) {
      wire.close();
      await wire.exited.timeout(const Duration(seconds: 5));
      throw const ClaudeHaikuCancelled();
    }
    final adapter = await QoderTransport.start(
      wire,
      ClaudeLaunch(
        cwd: cwd,
        model: model,
        persist: false,
        ownPrompt: true,
        instructions: system,
      ),
      SessionStore(sessionId: newUuid(), cwd: cwd),
      edition: edition,
      denyPermissions: true,
      cancel: cancel == null ? null : cancelled.future,
      personalAccessToken: _environmentValue(env, edition.tokenVariable),
    );
    try {
      if (cancelled.isCompleted) throw const ClaudeHaikuCancelled();
      if (cancel != null) {
        unawaited(
          cancelled.future.then((_) {
            adapter.interrupt();
            adapter.close();
          }),
        );
      }
      final timer = ClaudeAnswerTimer();
      final watch = Stopwatch()..start();
      await for (final message in _ask(adapter, prompt)) {
        if (cancelled.isCompleted) throw const ClaudeHaikuCancelled();
        timer.add(jsonEncode(message), watch.elapsed);
        if (message['type'] == 'result' && message['subtype'] != 'cancelled') {
          return timer.answer('', 0);
        }
        if (message['type'] == ClaudeExit.type ||
            message['subtype'] == 'cancelled') {
          break;
        }
      }
      if (cancelled.isCompleted) throw const ClaudeHaikuCancelled();
      throw ClaudeHaikuException('${edition.label} gave no answer.');
    } finally {
      await _close(adapter);
    }
  });
  if (cancel == null) return answer;
  return Future.any([
    answer,
    cancelled.future.then<ClaudeTimedAnswer>(
      (_) => throw const ClaudeHaikuCancelled(),
    ),
  ]);
}

Stream<Map<String, Object?>> _ask(
  QoderTransport adapter,
  String prompt,
) async* {
  // The adapter buffers startup output, so the timer sees init before text.
  adapter.write({
    'type': 'user',
    'message': {'role': 'user', 'content': prompt},
  });
  yield* adapter.messages;
}

Future<void> _close(QoderTransport adapter) async {
  adapter.close();
  try {
    await adapter.exited.timeout(const Duration(seconds: 5));
  } on TimeoutException {
    // The kill was already requested; do not hold the caller indefinitely.
  }
}

Future<T> _inScratch<T>(Future<T> Function(String cwd) use) async {
  _requireDesktop();
  final directory = await Directory.systemTemp.createTemp('baocode-qoder-');
  try {
    return await use(directory.path);
  } finally {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // Windows may still be releasing an open handle.
    }
  }
}

void _requireDesktop() {
  if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
    throw const ClaudeUnavailable('Qoder requires a local desktop CLI.');
  }
}

Future<AcpTransport> _start(
  String cwd,
  QoderEdition edition, {
  required Map<String, String> environment,
  bool noTools = false,
}) => _spawn(cwd, edition, qoderAcpEnvironment(environment, edition), [
  '--acp',
  '--permission-mode',
  'default',
  if (noTools) ...['--tools', '', '--strict-mcp-config'],
]);

/// The environment for an ACP child of [edition]: the other edition's
/// variables are left out, and token usage is exposed unless the user set
/// that variable themselves.
Map<String, String> qoderAcpEnvironment(
  Map<String, String> environment,
  QoderEdition edition, {
  bool? windows,
}) {
  final env = _editionEnvironment(environment, edition, windows: windows);
  final want = _environmentKey(edition.usageVariable, windows: windows);
  final configured = env.keys.any(
    (key) => _environmentKey(key, windows: windows) == want,
  );
  return configured ? env : {...env, edition.usageVariable: '1'};
}

Map<String, String> _editionEnvironment(
  Map<String, String> environment,
  QoderEdition edition, {
  bool? windows,
}) {
  final other = edition == QoderEdition.global
      ? QoderEdition.cn
      : QoderEdition.global;
  return {
    for (final entry in environment.entries)
      if (_environmentKey(entry.key, windows: windows) !=
              _environmentKey(other.tokenVariable, windows: windows) &&
          _environmentKey(entry.key, windows: windows) !=
              _environmentKey(other.usageVariable, windows: windows))
        entry.key: entry.value,
  };
}

Future<AcpTransport> _spawn(
  String cwd,
  QoderEdition edition,
  Map<String, String> environment,
  List<String> arguments, {
  bool sdk = false,
}) async {
  final executable = _locate(environment, edition);
  if (executable == null) {
    throw ClaudeUnavailable(
      '${edition.label} CLI (${edition.command}) is not installed or not on PATH.',
      detail: edition.acpDocs,
    );
  }
  final shim = Platform.isWindows && executable.toLowerCase().endsWith('.cmd');
  try {
    return AcpProcessTransport(
      await Process.start(
        executable,
        arguments,
        workingDirectory: cwd,
        environment: {...environment, if (sdk) 'QODER_AGENT_SDK_DAEMON': '1'},
        includeParentEnvironment: false,
        // Only the installed npm shim and constant arguments enter cmd.exe.
        // PAT stays in the environment; prompt and model go through ACP stdin.
        runInShell: shim,
      ),
    );
  } on ProcessException catch (error) {
    throw ClaudeUnavailable(
      'Could not start ${edition.label} CLI.',
      detail: error.message,
    );
  }
}

String _environmentKey(String key, {bool? windows}) =>
    (windows ?? Platform.isWindows) ? key.toUpperCase() : key;

String? _environmentValue(Map<String, String> env, String name) =>
    env[name] ??
    env.entries.where((e) => _environmentKey(e.key) == name).firstOrNull?.value;

String? _locate(Map<String, String> env, QoderEdition edition) {
  final home = AppPaths.home(env);
  final appData = _environmentValue(env, 'APPDATA');
  final dirs = [
    ...?_environmentValue(env, 'PATH')?.split(Platform.isWindows ? ';' : ':'),
    if (Platform.isWindows && appData != null) p.join(appData, 'npm'),
    if (!Platform.isWindows && home.isNotEmpty) p.join(home, '.local', 'bin'),
  ];
  final names = edition.executables(windows: Platform.isWindows);
  for (var dir in dirs) {
    if (Platform.isWindows && dir.startsWith('"') && dir.endsWith('"')) {
      dir = dir.substring(1, dir.length - 1);
    }
    if (!p.isAbsolute(dir)) continue;
    for (final name in names) {
      final file = p.join(dir, name);
      // cmd expands these even inside quotes. Do not let a PATH entry add
      // executable shell syntax; native binaries have no such restriction.
      if (name.endsWith('.cmd') && RegExp(r'["%!?&|<>^\r\n]').hasMatch(file)) {
        continue;
      }
      if (File(file).existsSync()) return file;
    }
  }
  return null;
}
