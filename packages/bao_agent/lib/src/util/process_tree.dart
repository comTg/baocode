import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'windows_processes_stub.dart'
    if (dart.library.ffi) 'windows_processes.dart';

/// A running process: its id, its parent's, and when it [started], which
/// tells it from a later one given the same id. [started] is only to be
/// compared: Windows' FILETIME, Linux's clock ticks since it booted, macOS's
/// seconds.
typedef ProcessEntry = ({int pid, int parent, int started});

/// Runs a program to its end, as [Process.run] does.
typedef RunProgram = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// A process and what it started, with what those started in turn: ended
/// together, as a system ends one process alone and leaves the rest.
///
/// What a process leaves running on purpose (its parent gone before: `nohup`
/// from a shell that ended) is not of its tree, and is let be.
abstract final class ProcessTree {
  /// How long a process asked to end (SIGTERM) has before it is made to.
  static const grace = Duration(seconds: 2);

  /// The processes running now: those of the ids [roots] and what was started
  /// under them, at least. Empty where they cannot be told. [run] runs macOS's
  /// `ps`.
  static Future<List<ProcessEntry>> running(
    Iterable<int> roots, {
    RunProgram run = Process.run,
  }) async {
    if (!Platform.isMacOS) return _aside([...roots]);
    try {
      return _told(await run(_ps.first, _ps.sublist(1)));
    } on Object {
      return const [];
    }
  }

  // An isolate of its own, given only what it needs: to list some hundred
  // processes takes Windows 20 ms, which the UI's has not.
  static Future<List<ProcessEntry>> _aside(List<int> roots) =>
      Isolate.run(() => runningSync(roots));

  static Future<void> _terminateAside(List<ProcessEntry> tree) =>
      Isolate.run(() => _terminate(tree));

  /// [running], waited for.
  static List<ProcessEntry> runningSync(Iterable<int> roots) {
    if (Platform.isWindows) return windowsProcesses(roots);
    if (!Platform.isMacOS) return _procfs();
    try {
      return _told(Process.runSync(_ps.first, _ps.sublist(1)));
    } on Object {
      return const [];
    }
  }

  // In the C locale: its dates read the same everywhere.
  static const _ps = [
    '/usr/bin/env',
    'LC_ALL=C',
    'ps',
    '-A',
    '-o',
    'pid=,ppid=,stat=,lstart=',
  ];

  static List<ProcessEntry> _told(ProcessResult result) =>
      result.exitCode == 0 ? parsePs('${result.stdout}') : const [];

  static final _psLine = RegExp(
    r'^\s*(\d+)\s+(\d+)\s+(\S+)\s+\w+\s+(\w+)\s+(\d+)\s+'
    r'(\d+):(\d+):(\d+)\s+(\d+)\s*$',
  );
  static const _months = [
    ...['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun'],
    ...['Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'],
  ];

  /// `ps -o pid=,ppid=,stat=,lstart=`'s [output].
  static List<ProcessEntry> parsePs(String output) => [
    for (final line in output.split('\n'))
      if (_psLine.firstMatch(line) case final match?)
        // Ended, only not yet waited for by its parent.
        if (!match[3]!.startsWith('Z'))
          (
            pid: int.parse(match[1]!),
            parent: int.parse(match[2]!),
            started:
                DateTime.utc(
                  int.parse(match[9]!),
                  _months.indexOf(match[4]!) + 1,
                  int.parse(match[5]!),
                  int.parse(match[6]!),
                  int.parse(match[7]!),
                  int.parse(match[8]!),
                ).millisecondsSinceEpoch ~/
                1000,
          ),
  ];

  /// Linux's own list, where `ps` may not be installed (a container).
  static List<ProcessEntry> _procfs() {
    final entries = <ProcessEntry>[];
    try {
      for (final folder in Directory('/proc').listSync(followLinks: false)) {
        final path = folder.path;
        if (int.tryParse(path.substring(path.lastIndexOf('/') + 1)) == null) {
          continue;
        }
        try {
          final stat = File('$path/stat').readAsStringSync();
          if (parseStat(stat) case final entry?) entries.add(entry);
        } on FileSystemException {
          // Ended meanwhile.
        }
      }
    } on FileSystemException {
      // No /proc.
    }
    return entries;
  }

  /// A process as `/proc/<pid>/stat` tells of it; null for one that ended
  /// and is only not yet waited for by its parent.
  static ProcessEntry? parseStat(String stat) {
    // `pid (name) state parent …`: the name may hold spaces and brackets.
    final name = stat.indexOf('(');
    final end = stat.lastIndexOf(')');
    if (name < 0 || end < name) return null;
    final fields = stat.substring(end + 1).trim().split(' ');
    if (fields.length < 20 || fields[0] == 'Z' || fields[0] == 'X') return null;
    final pid = int.tryParse(stat.substring(0, name).trim());
    final parent = int.tryParse(fields[1]);
    final started = int.tryParse(fields[19]);
    if (pid == null || parent == null || started == null) return null;
    return (pid: pid, parent: parent, started: started);
  }

  /// Process [root] and all it started, of those [running], each before what
  /// it started; empty where it does not run.
  static List<ProcessEntry> of(int root, List<ProcessEntry> running) {
    for (final entry in running) {
      if (entry.pid == root) return stillRunning([entry], running);
    }
    return const [];
  }

  /// Of [known], those still [running], with all that they (or those of them
  /// gone) started, each before what it started. Never this very process,
  /// nor the system's first.
  static List<ProcessEntry> stillRunning(
    List<ProcessEntry> known,
    List<ProcessEntry> running,
  ) {
    final now = <int, ProcessEntry>{};
    final startedBy = <int, List<ProcessEntry>>{};
    for (final entry in running) {
      now[entry.pid] = entry;
      (startedBy[entry.parent] ??= []).add(entry);
    }
    final live = <ProcessEntry>[];
    final seen = <int>{0, 1, pid};
    final queue = [...known];
    final left = <int>{};
    for (var i = 0; i < queue.length; i++) {
      final entry = queue[i];
      final current = now[entry.pid];
      final runs = current != null && current.started == entry.started;
      if (runs ? !seen.add(entry.pid) : !left.add(entry.pid)) continue;
      if (runs) live.add(current);
      for (final child in startedBy[entry.pid] ?? const <ProcessEntry>[]) {
        // Windows keeps the id of a parent long gone: a child older than
        // the process with that id now was not started by it, and one
        // younger than its successor was started by that.
        if (child.started < entry.started) continue;
        if (!runs && current != null && child.started >= current.started) {
          continue;
        }
        queue.add(child);
      }
    }
    return live;
  }

  /// Ends process [root] and all it started; at once with [force], else
  /// asked first and made to after [grace]. Done once they are told: what
  /// does not end by itself is seen to after.
  static Future<void> kill(
    int root, {
    bool force = false,
    RunProgram run = Process.run,
  }) async {
    final tree = _treeToEnd(root, await running([root], run: run), force);
    if (Platform.isWindows) return _terminateAside(tree);
    _signalled(tree, force: force, run: run);
  }

  /// [kill], told before this returns: holds up its isolate meanwhile.
  static void killSync(int root, {bool force = false}) {
    final tree = _treeToEnd(root, runningSync([root]), force);
    if (Platform.isWindows) return _terminate(tree);
    _signalled(tree, force: force, run: Process.run);
  }

  static List<ProcessEntry> _treeToEnd(
    int root,
    List<ProcessEntry> running,
    bool force,
  ) {
    if (running.isEmpty && !Platform.isWindows && root > 1 && root != pid) {
      // They cannot be told: it alone.
      Process.killPid(
        root,
        force ? ProcessSignal.sigkill : ProcessSignal.sigterm,
      );
    }
    return of(root, running);
  }

  static void _signalled(
    List<ProcessEntry> tree, {
    required bool force,
    required RunProgram run,
  }) {
    _signal(tree, force ? ProcessSignal.sigkill : ProcessSignal.sigterm);
    if (!force) unawaited(_seeTo(tree, run));
  }

  /// Has process [root] end by itself: [ask] asks it to (its input closed, a
  /// signal), and it has [patience] to, having seen to what it started. What
  /// is left then of it, and of all it had started, is ended as [kill] does,
  /// waited for. [exited] completes as it ends: nothing is done once it has,
  /// its id another's by then, maybe.
  static Future<void> stop(
    int root, {
    required Future<Object?> exited,
    required void Function() ask,
    Duration patience = const Duration(seconds: 1),
    RunProgram run = Process.run,
  }) async {
    var gone = false;
    final end = exited.then<void>(
      (_) => gone = true,
      onError: (Object _) => gone = true,
    );
    // Time for one that ended before to say so.
    await Future<void>.delayed(Duration.zero);
    if (gone) return;
    // Before it is asked: what it leaves is no longer told to be its own
    // once it is gone.
    final tree = of(root, await running([root], run: run));
    ask();
    await end.timeout(patience, onTimeout: () {});
    if (tree.isEmpty) {
      if (!gone) Process.killPid(root, ProcessSignal.sigkill);
      return;
    }
    if (gone && tree.length == 1) return;
    if (Platform.isWindows) return _terminateAside(tree);
    final left = await _left(tree, run);
    _signal(left, ProcessSignal.sigterm);
    await _seeTo(left, run);
  }

  /// [stillRunning] of [tree], now.
  static Future<List<ProcessEntry>> _left(
    List<ProcessEntry> tree,
    RunProgram run,
  ) async => stillRunning(
    tree,
    await running([for (final entry in tree) entry.pid], run: run),
  );

  /// Ends [tree] on Windows, which has no asking: what one of them starts
  /// meanwhile too.
  static void _terminate(List<ProcessEntry> tree) {
    var known = tree;
    final ended = <int>{};
    for (var round = 0; round < 5; round++) {
      final left = [
        for (final entry in stillRunning(
          known,
          windowsProcesses([for (final entry in known) entry.pid]),
        ))
          if (!ended.contains(entry.pid)) entry,
      ];
      if (left.isEmpty) return;
      for (final entry in left) {
        windowsTerminate(entry);
        ended.add(entry.pid);
      }
      known = [...known, ...left];
    }
  }

  /// The started before what started them, so that none is left without its
  /// parent to be found by.
  static void _signal(List<ProcessEntry> tree, ProcessSignal signal) {
    for (final entry in tree.reversed) {
      Process.killPid(entry.pid, signal);
    }
  }

  /// Waits for [tree], asked to end, to have; past [grace], what is left is
  /// made to.
  static Future<void> _seeTo(List<ProcessEntry> tree, RunProgram run) async {
    var left = tree;
    var waited = Duration.zero;
    var wait = const Duration(milliseconds: 100);
    while (left.isNotEmpty) {
      if (waited >= grace) return _signal(left, ProcessSignal.sigkill);
      await Future<void>.delayed(wait);
      waited += wait;
      wait *= 2;
      left = await _left(left, run);
    }
  }
}
