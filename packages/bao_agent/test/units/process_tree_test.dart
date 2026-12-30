import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:flutter_test/flutter_test.dart';

ProcessEntry _entry(int pid, int parent, int started) =>
    (pid: pid, parent: parent, started: started);

List<int> _pids(List<ProcessEntry> entries) => [
  for (final entry in entries) entry.pid,
];

bool _runs(ProcessEntry entry) => ProcessTree.stillRunning([
  entry,
], ProcessTree.runningSync([entry.pid])).any((e) => e.pid == entry.pid);

Future<void> _untilGone(Iterable<ProcessEntry> entries) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (entries.any(_runs) && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// [script] run by a shell, with what it started once there are [count].
Future<(Process, List<ProcessEntry>)> _start(String script, int count) async {
  final process = await Process.start('/bin/sh', ['-c', script]);
  unawaited(process.stdout.drain<void>());
  unawaited(process.stderr.drain<void>());
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (true) {
    final tree = ProcessTree.of(
      process.pid,
      ProcessTree.runningSync([process.pid]),
    );
    if (tree.length >= count || DateTime.now().isAfter(deadline)) {
      expect(tree.length, greaterThanOrEqualTo(count));
      return (process, tree);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  group('what a process started', () {
    test('with what those started, each after what started it', () {
      final running = [
        _entry(40, 30, 4),
        _entry(30, 20, 3),
        _entry(20, 1000001, 2),
        _entry(99, 1, 1),
      ];
      expect(_pids(ProcessTree.of(20, running)), [20, 30, 40]);
      expect(ProcessTree.of(21, running), isEmpty);
    });

    test('never this process, nor those under it', () {
      final running = [
        _entry(pid, 20, 3),
        _entry(20, 1, 2),
        _entry(30, pid, 4),
      ];
      expect(_pids(ProcessTree.of(20, running)), [20]);
      expect(ProcessTree.of(1, [_entry(1, 0, 0), _entry(20, 1, 2)]), isEmpty);
    });

    test('not one older than it: its parent had the same id before', () {
      final running = [
        _entry(20, 1, 10),
        _entry(30, 20, 5),
        _entry(31, 20, 11),
      ];
      expect(_pids(ProcessTree.of(20, running)), [20, 31]);
    });

    test('processes that started each other, as ids given again have it', () {
      final running = [_entry(20, 30, 5), _entry(30, 20, 5)];
      expect(_pids(ProcessTree.of(20, running)), [20, 30]);
    });
  });

  group('those of a tree still running', () {
    final tree = [_entry(20, 1, 1), _entry(30, 20, 2)];

    test('what is left once its parent is gone', () {
      // Given to the system's first process, as POSIX does.
      expect(ProcessTree.stillRunning(tree, [_entry(30, 1, 2)]), [
        _entry(30, 1, 2),
      ]);
    });

    test('not another process given the same id', () {
      expect(ProcessTree.stillRunning(tree, [_entry(30, 1, 7)]), isEmpty);
    });

    test('what one that is gone had started, not its successor', () {
      // Windows' way: the id of a parent gone stays.
      final running = [
        _entry(20, 5, 10), // Another, with the root's id.
        _entry(40, 20, 3), // The root's.
        _entry(41, 20, 12), // The other's.
      ];
      expect(_pids(ProcessTree.stillRunning(tree, running)), [40]);
    });
  });

  test("ps' list: the ended left out, dates told apart", () {
    final entries = ProcessTree.parsePs(
      '    1     0 Ss   Tue Dec 30 09:15:02 2026    \n'
      '  345     1 S+   Tue Dec  1 09:15:02 2026\n'
      '  346   345 Z    Tue Dec 30 09:15:03 2026\n'
      'garbage\n',
    );
    expect(_pids(entries), [1, 345]);
    expect(entries.last.parent, 1);
    expect(entries.first.started - entries.last.started, 29 * 24 * 60 * 60);
  });

  test("Linux's list: a name with spaces and brackets, the ended", () {
    const rest = '7 7 0 -1 4194304 1 2 3 4 5 6 7 8 20 0 1 0 987654 1 2 3';
    expect(
      ProcessTree.parseStat('42 (a (b) c) S 7 $rest'),
      _entry(42, 7, 987654),
    );
    expect(ProcessTree.parseStat('42 (a) Z 7 $rest'), isNull);
    expect(ProcessTree.parseStat(''), isNull);
  });

  group('ended', () {
    // A server run by another program, as `npx` runs an MCP server.
    const nested = '/bin/sh -c "sleep 41 & wait"; :';

    test('with all it started', () async {
      final (process, tree) = await _start(nested, 3);
      await ProcessTree.kill(process.pid);
      await process.exitCode.timeout(const Duration(seconds: 5));
      await _untilGone(tree);
      expect(tree.where(_runs), isEmpty);
    });

    test('at once, by those who do not listen', () async {
      final (process, tree) = await _start(
        'trap "" TERM; /bin/sh -c "sleep 42 & wait; sleep 43"; :',
        3,
      );
      await ProcessTree.kill(process.pid, force: true);
      await process.exitCode.timeout(const Duration(seconds: 1));
      await _untilGone(tree);
      expect(tree.where(_runs), isEmpty);
    });

    test('in the end, by those who do not listen', () async {
      final (process, tree) = await _start(
        'trap "" TERM; while :; do sleep 0.05; done',
        1,
      );
      final watch = Stopwatch()..start();
      await ProcessTree.kill(process.pid);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      await process.exitCode.timeout(const Duration(seconds: 5));
      expect(watch.elapsed, greaterThan(const Duration(seconds: 1)));
      await _untilGone(tree);
      expect(tree.where(_runs), isEmpty);
    });

    test('what one that ended by itself left', () async {
      // Ends as its input does, not telling its server.
      final (process, tree) = await _start('sleep 44 & read line', 2);
      await ProcessTree.stop(
        process.pid,
        exited: process.exitCode,
        ask: () => unawaited(process.stdin.close()),
      );
      expect(tree.where(_runs), isEmpty);
    });

    test('one that ends as asked is not waited for longer', () async {
      final (process, _) = await _start('read line', 1);
      final watch = Stopwatch()..start();
      await ProcessTree.stop(
        process.pid,
        exited: process.exitCode,
        ask: () => unawaited(process.stdin.close()),
        patience: const Duration(seconds: 5),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('nothing, once it has ended', () async {
      final process = await Process.start('/bin/sh', ['-c', 'exit 0']);
      await process.exitCode;
      await ProcessTree.stop(
        process.pid,
        exited: process.exitCode,
        ask: () => fail('asked, though gone'),
      );
    });

    test('not what was started apart from it', () async {
      final folder = Directory.systemTemp.createTempSync('baocode-tree');
      addTearDown(() => folder.deleteSync(recursive: true));
      final file = File('${folder.path}/pid');
      // The shell that started it gone, it goes on by itself.
      final (process, _) = await _start(
        "/bin/sh -c 'nohup sleep 45 >/dev/null 2>&1 & "
        'echo \$! > ${file.path}\'; sleep 46; :',
        2,
      );
      final apart = int.parse(file.readAsStringSync().trim());
      addTearDown(() => Process.killPid(apart, ProcessSignal.sigkill));
      final entry = ProcessTree.of(
        apart,
        ProcessTree.runningSync([apart]),
      ).single;
      await ProcessTree.kill(process.pid);
      await process.exitCode.timeout(const Duration(seconds: 5));
      expect(_runs(entry), isTrue);
    });
  }, skip: Platform.isWindows);
}
