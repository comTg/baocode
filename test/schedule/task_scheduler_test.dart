import 'package:baocode/schedule/scheduled_task.dart';
import 'package:baocode/schedule/task_lock.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/schedule/task_time.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Wednesday.
final _start = DateTime(2026, 6, 3, 8);
const _minute = Duration(minutes: 1);
const _hour = Duration(hours: 1);
const _day = Duration(days: 1);

void main() {
  late DateTime now;

  /// How far the clock goes on each time it is read.
  late Duration creep;
  late _Store store;
  late _Runner runner;
  final made = <TaskScheduler>[];

  setUp(() {
    now = _start;
    creep = Duration.zero;
    store = _Store();
    runner = _Runner();
  });

  Future<TaskScheduler> make({TaskLock? lock, bool ready = true}) async {
    final scheduler = TaskScheduler(
      store: store,
      lock: lock,
      clock: () {
        final at = now;
        now = now.add(creep);
        return at;
      },
    );
    made.add(scheduler);
    await scheduler.load();
    if (ready) scheduler.runner = runner;
    return scheduler;
  }

  /// A test whose schedulers (and their timers) go with it.
  void scheduled(String name, Future<void> Function(WidgetTester) body) =>
      testWidgets(name, (tester) async {
        try {
          await body(tester);
        } finally {
          for (final scheduler in made) {
            scheduler.dispose();
          }
          made.clear();
        }
      });

  /// The clock on by [duration], as the test's timers are.
  Future<void> elapse(WidgetTester tester, Duration duration) async {
    now = now.add(duration);
    await tester.pump(duration);
    await tester.pump();
  }

  /// A minute at a time, as the app would see it go by.
  Future<void> live(WidgetTester tester, Duration duration) async {
    for (var gone = Duration.zero; gone < duration; gone += _minute) {
      await elapse(tester, _minute);
    }
  }

  /// The computer asleep: the clock goes on, no timer does.
  Future<void> sleep(WidgetTester tester, Duration duration) async {
    now = now.add(duration);
    await tester.pump(_minute);
    await tester.pump();
  }

  ScheduledTask task(
    String cron, {
    String id = 'a',
    TaskTime? time,
    bool enabled = true,
  }) => ScheduledTask(
    id: id,
    name: id,
    prompt: 'do $id',
    time: time ?? CronAt.tryParse(cron)!,
    project: '/p',
    enabled: enabled,
  );

  scheduled('runs at its time, once, and again the day after', (tester) async {
    final tasks = await make();
    tasks.put(task('0 9 * * *'));
    expect(tasks['a']!.nextAt, DateTime(2026, 6, 3, 9));
    await live(tester, _hour - _minute);
    expect(runner.started, isEmpty);
    await live(tester, _minute * 5);
    expect(runner.started, ['a']);
    expect(runner.runs.single.planned, DateTime(2026, 6, 3, 9));
    expect(tasks['a']!.nextAt, DateTime(2026, 6, 4, 9));
    runner.end();
    expect(tasks['a']!.runs.single.state, TaskRunState.done);
    await live(tester, _day);
    expect(runner.started, ['a', 'a']);
  });

  scheduled('come due just after it was looked for (a timer is a little '
      'early), it runs then, not a minute on', (tester) async {
    final tasks = await make();
    tasks.put(task('0 9 * * *'));
    await live(tester, _hour - _minute);
    // As the timer fires, its time is a moment off; as the next is set,
    // come.
    creep = const Duration(milliseconds: 1);
    now = DateTime(2026, 6, 3, 8, 59, 59, 998, 500);
    await tester.pump(_minute);
    creep = Duration.zero;
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
    expect(runner.started, ['a']);
  });

  scheduled('its next time is kept before its prompt is sent', (tester) async {
    final tasks = await make();
    tasks.put(task('0 9 * * *'));
    await tester.pump();
    Object? keptAtStart;
    runner.onStart = () => keptAtStart = store.task('a')['nextAt'];
    await live(tester, _hour);
    expect(runner.started, ['a']);
    expect(DateTime.parse('$keptAtStart').toLocal(), DateTime(2026, 6, 4, 9));
  });

  scheduled('not kept, its prompt is not sent; tried again', (tester) async {
    final tasks = await make();
    tasks.put(task('0 9 * * *'));
    await tester.pump();
    store.fails = true;
    await live(tester, _hour + _minute);
    expect(runner.started, isEmpty);
    expect(tasks['a']!.runs, isEmpty);
    store.fails = false;
    await live(tester, _minute);
    expect(runner.started, ['a']);
  });

  scheduled('the app gone as a run started: not run again, said to have '
      'been cut short', (tester) async {
    final before = await make();
    before.put(task('0 9 * * *'));
    await live(tester, _hour);
    expect(runner.started, ['a']);
    before.dispose();

    final after = await make();
    await live(tester, _hour);
    expect(runner.started, ['a']);
    expect(after['a']!.runs.single.state, TaskRunState.stopped);
    expect(after['a']!.runs.single.reason, TaskReason.quit);
    expect(after['a']!.nextAt, DateTime(2026, 6, 4, 9));
  });

  scheduled('asleep past several of its times, it makes up for the last', (
    tester,
  ) async {
    final tasks = await make();
    tasks.put(task('0 9 * * *'));
    await tester.pump();
    await sleep(tester, _day * 3 + _hour * 4);
    expect(runner.started, ['a']);
    expect(runner.runs.single.planned, DateTime(2026, 6, 6, 9));
    expect(tasks['a']!.nextAt, DateTime(2026, 6, 7, 9));
  });

  scheduled('closed past its time, it runs as the app opens; more than a '
      'week ago, it is let go', (tester) async {
    final before = await make();
    before
      ..put(task('0 9 * * *'))
      ..put(task('', id: 'once', time: OnceAt(DateTime(2026, 6, 3, 10))))
      ..put(task('0 9 4 * *', id: 'monthly'));
    await tester.pump();
    before.dispose();
    now = DateTime(2026, 6, 20, 12);

    final after = await make();
    await tester.pump();
    expect(runner.started, ['a']);
    expect(runner.runs.single.planned, DateTime(2026, 6, 20, 9));
    for (final id in ['once', 'monthly']) {
      expect(after[id]!.runs.single.state, TaskRunState.skipped);
      expect(after[id]!.runs.single.reason, TaskReason.missed);
    }
    expect(after['once']!.enabled, isFalse);
    expect(after['monthly']!.nextAt, DateTime(2026, 7, 4, 9));
  });

  scheduled('once, it is off after', (tester) async {
    final tasks = await make();
    tasks.put(task('', time: OnceAt(DateTime(2026, 6, 3, 8, 30))));
    await live(tester, _hour);
    expect(runner.started, ['a']);
    expect(tasks['a']!.enabled, isFalse);
    expect(tasks['a']!.nextAt, isNull);
    // Its time gone by: not to be turned on.
    tasks.setEnabled('a', true);
    expect(tasks['a']!.enabled, isFalse);
  });

  scheduled('its run before still at work, or waiting on the user, it is '
      'skipped, said once', (tester) async {
    final tasks = await make();
    tasks.put(task('*/10 * * * *'));
    await live(tester, _minute * 10);
    expect(runner.started, ['a']);
    await live(tester, _minute * 30);
    expect(runner.started, ['a']);
    expect(
      [for (final run in tasks['a']!.runs) (run.state, run.reason)],
      [(TaskRunState.skipped, TaskReason.busy), (TaskRunState.running, null)],
    );
    runner.tell(TaskRunState.waiting);
    await live(tester, _minute * 10);
    expect(tasks['a']!.runs.first.reason, TaskReason.waiting);
    runner.end();
    await live(tester, _minute * 10);
    expect(runner.started, ['a', 'a']);
  });

  scheduled('three at once, the others as one ends; one waiting on the '
      'user holds up none', (tester) async {
    final tasks = await make();
    for (final id in ['a', 'b', 'c', 'd', 'e']) {
      tasks.put(task('0 9 * * *', id: id));
    }
    await live(tester, _hour + _minute);
    expect(runner.started, ['a', 'b', 'c']);
    runner.end(at: 1);
    await tester.pump();
    expect(runner.started, ['a', 'b', 'c', 'd']);
    runner.tell(TaskRunState.waiting, at: 0);
    await tester.pump();
    expect(runner.started, ['a', 'b', 'c', 'd', 'e']);
    expect(runner.runs.last.planned, DateTime(2026, 6, 3, 9));
  });

  scheduled('one that could not start is tried again, five times, then '
      'told of', (tester) async {
    final told = <TaskReason?>[];
    final tasks = await make();
    tasks
      ..onFailed = ((_, run) => told.add(run.reason))
      ..put(task('0 9 * * *'));
    runner.refuse = const TaskNotStarted(TaskReason.unreachable, again: true);
    await live(tester, _hour);
    expect(runner.tries, 1);
    expect(tasks['a']!.runs.single.state, TaskRunState.starting);
    await live(tester, _minute * 3);
    expect(runner.tries, 4);
    expect(told, isEmpty);
    await live(tester, _minute * 10);
    expect(runner.tries, 5);
    expect(tasks['a']!.runs.single.state, TaskRunState.failed);
    expect(told, [TaskReason.unreachable]);
  });

  scheduled('one that cannot start fails at once; skipped, it is not told '
      'of', (tester) async {
    final told = <TaskReason?>[];
    final tasks = await make();
    tasks
      ..onFailed = ((_, run) => told.add(run.reason))
      ..put(task('0 9 * * *'));
    runner.refuse = const TaskNotStarted(TaskReason.modelGone);
    await tasks.runNow('a');
    await tester.pump();
    expect(told, [TaskReason.modelGone]);
    runner.refuse = const TaskNotStarted(
      TaskReason.busy,
      state: TaskRunState.skipped,
    );
    await tasks.runNow('a');
    await tester.pump();
    expect(told, [TaskReason.modelGone]);
    expect(tasks['a']!.runs.first.state, TaskRunState.skipped);
  });

  scheduled('run now, its times stay; not twice at once; off too', (
    tester,
  ) async {
    final tasks = await make();
    tasks
      ..put(task('0 9 * * *'))
      ..put(task('0 9 * * *', id: 'off', enabled: false));
    await tasks.runNow('a');
    await tasks.runNow('a');
    await tasks.runNow('off');
    await tester.pump();
    expect(runner.started, ['a', 'off']);
    expect(tasks['a']!.nextAt, DateTime(2026, 6, 3, 9));
    expect(tasks['off']!.enabled, isFalse);
    expect(tasks['off']!.nextAt, isNull);
  });

  scheduled('changed, its runs stay; its time too, unless that changed', (
    tester,
  ) async {
    final tasks = await make();
    tasks.put(task('0 9 * * *'));
    await tasks.runNow('a');
    tasks.put(task('0 9 * * *'));
    expect(tasks['a']!.runs, hasLength(1));
    tasks.put(task('30 8 * * *'));
    expect(tasks['a']!.nextAt, DateTime(2026, 6, 3, 8, 30));
    tasks.setEnabled('a', false);
    expect(tasks['a']!.nextAt, isNull);
    expect(tasks.waiting, 0);
    await live(tester, _hour * 2);
    expect(runner.started, ['a']);
    tasks.remove('a');
    expect(tasks.tasks, isEmpty);
    await tester.pump();
    expect((store.preferences['tasks']! as List), isEmpty);
  });

  scheduled('waits for the workspace, and for the copy of the app that '
      'runs them', (tester) async {
    final lock = _Lock()..free = false;
    final tasks = await make(lock: lock, ready: false);
    store.preferences = {
      'tasks': [
        task('0 9 * * *')
            .copyWith(nextAt: () => DateTime(2026, 6, 3, 9))
            .toJson(),
      ],
    };
    expect(tasks.leading, isFalse);
    // Not its to change.
    tasks.put(task('0 9 * * *', id: 'b'));
    expect(tasks['b'], isNull);
    tasks.runner = runner;
    await live(tester, _hour * 2);
    expect(runner.started, isEmpty);
    lock.free = true;
    await live(tester, _minute);
    expect(tasks.leading, isTrue);
    await tester.pump();
    expect(runner.started, ['a']);
  });

  scheduled('another copy\'s tasks come due are left to it, looked at once a '
      'minute', (tester) async {
    store.preferences = {
      'tasks': [
        task('0 9 * * *')
            .copyWith(nextAt: () => DateTime(2026, 6, 3, 7))
            .toJson(),
      ],
    };
    final lock = _Lock()..free = false;
    await make(lock: lock);
    final asked = lock.asked;
    await live(tester, _minute * 5);
    expect(lock.asked - asked, 5);
    expect(runner.started, isEmpty);
  });

  test('a task is kept and read as it was; what is none is left out', () {
    final kept = ScheduledTask(
      id: 'a',
      name: 'Name',
      prompt: 'Prompt',
      time: CronAt.tryParse('0 9 * * *')!,
      project: '/p',
      session: 's',
      kernel: 'codex',
      settings: const {'model': 'm'},
      nextAt: DateTime(2026, 6, 3, 9),
      runs: [
        TaskRun(
          id: 'r',
          planned: DateTime(2026, 6, 2, 9),
          at: DateTime(2026, 6, 2, 9, 1),
          state: TaskRunState.failed,
          session: 's',
          reason: TaskReason.error,
          detail: 'why',
        ),
      ],
    );
    expect(ScheduledTask.fromJson(kept.toJson())!.toJson(), kept.toJson());
    expect(ScheduledTask.fromJson({'id': 'a'}), isNull);
    expect(ScheduledTask.fromJson('a'), isNull);
  });
}

class _Store extends MemoryPreferenceStore {
  bool fails = false;

  Map<Object?, Object?> task(String id) => (preferences['tasks']! as List)
      .cast<Map<Object?, Object?>>()
      .firstWhere((task) => task['id'] == id);

  @override
  Future<void> write(Map<String, Object?> preferences) async {
    if (fails) throw StateError('disk full');
    await super.write(preferences);
  }
}

class _Lock implements TaskLock {
  bool free = true;
  int asked = 0;

  @override
  Future<bool> acquire() async {
    asked++;
    return free;
  }

  @override
  Future<void> release() async {}
}

class _Runner implements TaskRunner {
  final List<String> started = [];
  final List<TaskRun> runs = [];
  final List<TaskReport> reports = [];
  int tries = 0;
  TaskNotStarted? refuse;
  void Function()? onStart;

  @override
  Future<void> start(ScheduledTask task, TaskRun run, TaskReport report) async {
    tries++;
    if (refuse case final refused?) throw refused;
    onStart?.call();
    started.add(task.id);
    runs.add(run);
    reports.add(report);
    report(TaskRunState.running, session: 'session-${runs.length}');
  }

  void tell(TaskRunState state, {int? at}) =>
      reports[at ?? reports.length - 1](state);

  void end({int? at}) => tell(TaskRunState.done, at: at);
}
