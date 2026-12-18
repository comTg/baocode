import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart'
    show AgentPaths, SessionStore, newUuid;
import 'package:bao_remote/acp.dart' show AcpProcessTransport, AcpTransport;
import 'package:bao_remote/local.dart' show AppPaths, ClaudeEnvironment;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart';
import 'grok_edition.dart';
import 'grok_transport_core.dart';

/// Replaces the real CLI process with a fake ACP wire in tests.
@visibleForTesting
Future<AcpTransport> Function(String cwd, Map<String, String> environment)?
grokSpawnOverride;

Future<ClaudeCodeTransport> startGrok(ClaudeLaunch launch) async {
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
    throw ClaudeUnavailable('Invalid ${GrokEdition.label} conversation ID.');
  }
  final file =
      (launch.resume == null ? null : paths.findSession(id)) ??
      paths.sessionFile(cwd, id);
  final hasFile = launch.resume != null && await File(file).exists();
  if (launch.resume != null && !hasFile) {
    throw ClaudeUnavailable(
      'This conversation has no local history file to continue in '
      '${GrokEdition.label}.',
    );
  }
  final store = hasFile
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
  final remoteId = GrokTransport.savedSessionId(store);
  final wire = await _spawn(cwd, env);
  return GrokTransport.start(wire, launch, store, resume: remoteId);
}

Future<List<RemoteModel>> listGrokModels() => _inScratch((cwd) async {
  final env = await ClaudeEnvironment.of();
  final wire = await _spawn(cwd, env);
  try {
    return await GrokTransport.discoverModels(wire);
  } finally {
    await _closeWire(wire);
  }
});

Future<ClaudeTimedAnswer> timeGrokAnswer(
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
    final wire = await _spawn(cwd, env);
    if (cancelled.isCompleted) {
      await _closeWire(wire);
      throw const ClaudeHaikuCancelled();
    }
    final adapter = await GrokTransport.start(
      wire,
      ClaudeLaunch(
        cwd: cwd,
        model: model,
        persist: false,
        ownPrompt: true,
        instructions: system,
      ),
      SessionStore(sessionId: newUuid(), cwd: cwd),
      denyPermissions: true,
      cancel: cancel == null ? null : cancelled.future,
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
      throw ClaudeHaikuException('${GrokEdition.label} gave no answer.');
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
  ClaudeCodeTransport adapter,
  String prompt,
) async* {
  adapter.write({
    'type': 'user',
    'message': {'role': 'user', 'content': prompt},
  });
  yield* adapter.messages;
}

Future<void> _close(ClaudeCodeTransport adapter) async {
  adapter.close();
  try {
    await adapter.exited.timeout(const Duration(seconds: 5));
  } on TimeoutException {
    // The kill was already requested; do not hold the caller indefinitely.
  }
}

Future<void> _closeWire(AcpTransport wire) async {
  wire.close();
  try {
    await wire.exited.timeout(const Duration(seconds: 5));
  } on TimeoutException {
    // The kill was already requested; do not hold the caller indefinitely.
  }
}

Future<T> _inScratch<T>(Future<T> Function(String cwd) use) async {
  _requireDesktop();
  final directory = await Directory.systemTemp.createTemp('baocode-grok-');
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
    throw const ClaudeUnavailable('Grok Build requires a local desktop CLI.');
  }
}

Future<AcpTransport> _spawn(String cwd, Map<String, String> environment) async {
  final override = grokSpawnOverride;
  if (override != null) return override(cwd, environment);
  final executable = _locate(environment);
  if (executable == null) {
    throw ClaudeUnavailable(
      'Grok Build CLI (${GrokEdition.command}) is not installed or not on '
      'PATH.',
      detail: 'Run ${GrokEdition.loginHint} to sign in after installing.',
    );
  }
  final shim = Platform.isWindows && executable.toLowerCase().endsWith('.cmd');
  try {
    return AcpProcessTransport(
      await Process.start(
        executable,
        GrokEdition.arguments,
        workingDirectory: cwd,
        environment: {...environment},
        includeParentEnvironment: false,
        // Only the installed shim and constant arguments enter cmd.exe.
        runInShell: shim,
      ),
    );
  } on ProcessException catch (error) {
    throw ClaudeUnavailable(
      'Could not start ${GrokEdition.label} CLI.',
      detail: error.message,
    );
  }
}

String _environmentKey(String key) =>
    Platform.isWindows ? key.toUpperCase() : key;

String? _environmentValue(Map<String, String> env, String name) =>
    env[name] ??
    env.entries
        .where((entry) => _environmentKey(entry.key) == name)
        .firstOrNull
        ?.value;

String? _locate(Map<String, String> env) {
  final home = AppPaths.home(env);
  final dirs = [
    ...?_environmentValue(env, 'PATH')?.split(Platform.isWindows ? ';' : ':'),
    if (home.isNotEmpty) p.join(home, '.grok', 'bin'),
  ];
  final names = GrokEdition.executables(windows: Platform.isWindows);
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
