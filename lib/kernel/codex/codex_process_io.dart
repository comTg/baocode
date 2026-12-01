import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show FileIndex;
import 'package:bao_remote/acp.dart' show AcpProcessTransport, AcpTransport;
import 'package:bao_remote/local.dart' show AppPaths, ClaudeEnvironment;
import 'package:path/path.dart' as p;

bool get localCodexSupported =>
    Platform.isLinux || Platform.isMacOS || Platform.isWindows;

Future<AcpTransport?> startLocalCodex(String? cwd) async {
  if (!localCodexSupported) return null;
  final environment = await ClaudeEnvironment.of();
  final home = AppPaths.home(environment);
  final executable =
      FileIndex(environment).which('codex') ??
      (home.isEmpty ? null : _installedInHome(home));
  if (executable == null) return null;
  final process = await Process.start(
    executable,
    const ['app-server'],
    workingDirectory: cwd,
    environment: environment,
    runInShell: Platform.isWindows && executable.toLowerCase().endsWith('.cmd'),
  );
  return AcpProcessTransport(process);
}

String? _installedInHome(String home) {
  final directory = p.join(home, '.local', 'bin');
  return FileIndex({'PATH': directory}).which('codex');
}
