import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show ProcessTree;

import 'process_isolate.dart';

/// Ends process [pid] and every process it started (see [ProcessTree.kill]):
/// at once with [force], else asked first. Done once they are told.
Future<void> killProcessTree(int pid, {bool force = false}) =>
    ProcessTree.kill(pid, force: force, run: _run);

/// Has [process] end, its input closed and, with [signal], asked to by
/// SIGTERM (Windows has none), and ends what is left of it after [patience],
/// and of all it started: a CLI's MCP servers go on without it where it did
/// not get to them. Nothing is done once it has ended.
///
/// By default it has the time to see to its own end where it knows it was
/// asked: Claude Code runs the hooks of a session's end.
Future<void> endProcess(
  Process process, {
  bool signal = true,
  Duration? patience,
}) => ProcessTree.stop(
  process.pid,
  exited: process.exitCode,
  ask: () {
    unawaited(process.stdin.close().catchError((Object _) {}));
    if (signal && !Platform.isWindows) process.kill();
  },
  patience: patience ?? Duration(seconds: Platform.isWindows ? 1 : 5),
  run: _run,
);

// Off the caller's isolate, which starting a process holds up.
Future<ProcessResult> _run(String executable, List<String> arguments) =>
    runCommandOnProcessIsolate(
      executable,
      arguments,
      timeout: const Duration(seconds: 3),
    );
