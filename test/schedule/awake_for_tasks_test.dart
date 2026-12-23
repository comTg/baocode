import 'dart:io';

import 'package:baocode/platform/stay_awake.dart';
import 'package:baocode/platform/stay_awake_io.dart';
import 'package:baocode/schedule/awake_for_tasks.dart';
import 'package:baocode/schedule/scheduled_task.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/schedule/task_time.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('awake while a task is at work; not while it waits on the user, '
      'nor for ever', (tester) async {
    final awake = _Awake();
    final runner = _Runner();
    final tasks = TaskScheduler(store: MemoryPreferenceStore());
    final follower = AwakeForTasks(tasks, awake);
    await tasks.load();
    tasks.runner = runner;
    for (final id in ['a', 'b']) {
      tasks.put(
        ScheduledTask(
          id: id,
          name: id,
          prompt: 'x',
          time: CronAt.tryParse('0 0 1 1 *')!,
          project: '/p',
        ),
      );
    }
    expect(awake.log, isEmpty);

    await tasks.runNow('a');
    await tester.pump();
    expect(awake.log, ['start']);
    await tasks.runNow('b');
    await tester.pump();
    runner.reports['a']!(TaskRunState.done);
    expect(awake.log, ['start']);
    runner.reports['b']!(TaskRunState.waiting);
    expect(awake.log, ['start', 'stop']);
    runner.reports['b']!(TaskRunState.running);
    expect(awake.log, ['start', 'stop', 'start']);

    // One that hangs.
    await tester.pump(const Duration(hours: 6));
    expect(awake.log, ['start', 'stop', 'start', 'stop']);
    runner.reports['b']!(TaskRunState.done);
    await tasks.runNow('a');
    await tester.pump();
    expect(awake.log.last, 'start');

    follower.dispose();
    expect(awake.log.last, 'stop');
    tasks.dispose();
  });

  test('a command is run for as long as it is on', () async {
    final folder = Directory.systemTemp.createTempSync('awake');
    addTearDown(() => folder.deleteSync(recursive: true));
    final alive = File('${folder.path}/alive');
    final awake = ProcessStayAwake([
      'sh',
      '-c',
      'echo \$\$ > "${alive.path}"; exec sleep 30',
    ]);
    Future<bool> running() async {
      if (!alive.existsSync()) return false;
      final pid = alive.readAsStringSync().trim();
      if (pid.isEmpty) return false;
      return (await Process.run('kill', ['-0', pid])).exitCode == 0;
    }

    Future<void> until(bool wanted) async {
      for (var i = 0; i < 250 && await running() != wanted; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(await running(), wanted);
    }

    awake
      ..start()
      ..start();
    await until(true);
    awake.stop();
    await until(false);
    // Off before it came up: not left running.
    alive.deleteSync();
    awake
      ..start()
      ..stop();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await running(), isFalse);
  }, skip: Platform.isWindows ? 'No sh' : null);

  test('one that is not there is done without', () async {
    ProcessStayAwake(['no-such-command'])
      ..start()
      ..stop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });
}

class _Awake implements StayAwake {
  final List<String> log = [];

  @override
  void start() => log.add('start');

  @override
  void stop() => log.add('stop');
}

class _Runner implements TaskRunner {
  final Map<String, TaskReport> reports = {};

  @override
  Future<void> start(ScheduledTask task, TaskRun run, TaskReport report) async {
    reports[task.id] = report;
    report(TaskRunState.running);
  }
}
