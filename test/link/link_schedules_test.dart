import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/schedule/scheduled_task.dart';
import 'package:baocode/schedule/task_lock.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/schedule/task_time.dart';
import 'package:baocode/schedule/tasks_folder.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:bao_link/bao_link.dart';
import 'package:flutter_test/flutter_test.dart';

import 'workspace_bridge_test.dart' show peers;

/// The scheduled tasks, as a paired phone lists and changes them.
void main() {
  late Workspace workspace;
  late TaskScheduler tasks;
  late WorkspaceBridge bridge;
  late LinkPeer phone;
  late _Runner runner;
  late List<Map<String, Object?>> told;

  ScheduledTask task(String id, {TaskTime? time, List<TaskRun>? runs}) =>
      ScheduledTask(
        id: id,
        name: 'Task $id',
        prompt: 'Check $id',
        time: time ?? CronAt.tryParse('0 9 * * *')!,
        project: '/p',
        runs: runs ?? const [],
      );

  Future<void> connect({TaskLock? lock, bool offered = true}) async {
    workspace = Workspace(projects: const [Project('p', '/p')]);
    addTearDown(workspace.dispose);
    runner = _Runner();
    tasks = TaskScheduler(
      store: MemoryPreferenceStore({
        'tasks': [
          task(
            'a',
            runs: [
              TaskRun(
                id: 'r',
                planned: DateTime(2026, 6, 3, 9),
                at: DateTime(2026, 6, 3, 9, 1),
                state: TaskRunState.failed,
                session: 'gone',
                reason: TaskReason.modelGone,
                detail: 'gpt-0',
              ),
            ],
          ).copyWith(nextAt: () => DateTime(2126)).toJson(),
        ],
      }),
      lock: lock,
    );
    addTearDown(tasks.dispose);
    await tasks.load();
    tasks.runner = runner;
    final LinkPeer desktop;
    (phone, desktop) = await peers();
    bridge = WorkspaceBridge(
      workspace: workspace,
      peer: desktop,
      device: () => const DeviceInfo(name: 'Mac', kind: 'mac', system: 'macOS'),
      schedule: offered ? tasks : null,
      throttle: const Duration(milliseconds: 10),
    )..start();
    addTearDown(bridge.dispose);
    told = [];
    final sub = phone.events
        .where((event) => event.name == LinkEvents.schedules)
        .listen((event) => told.add(event.data! as Map<String, Object?>));
    addTearDown(sub.cancel);
  }

  List<LinkSchedule> read(Object? json) => [
    for (final schedule in (json! as Map)['schedules'] as List)
      LinkSchedule.fromJson((schedule as Map).cast()),
  ];

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  Matcher refused(String code) =>
      throwsA(isA<LinkRemoteException>().having((e) => e.code, 'code', code));

  test('listed whole, times as times; a run whose agent is gone has none to '
      'open', () async {
    await connect();
    tasks.put(task('once', time: OnceAt(DateTime(2126, 1, 2, 3, 4))));
    final json = await bridge.handle(LinkMethods.schedules, {});
    expect(json, isNot(contains('elsewhere')));
    final [a, once] = read(json);
    expect((a.id, a.name, a.prompt), ('a', 'Task a', 'Check a'));
    expect((a.cron, a.once, a.enabled), ('0 9 * * *', null, true));
    expect(a.next, tasks['a']!.nextAt);
    expect((a.project, a.projectName, a.session), ('/p', 'p', null));
    final run = a.runs.single;
    expect((run.state, run.session), ('failed', null));
    expect(run.at, DateTime(2026, 6, 3, 9));
    expect(run.why, 'The model is unavailable · gpt-0');
    expect((once.cron, once.once), (null, DateTime(2126, 1, 2, 3, 4)));
    expect(LinkSchedule.fromJson(a.toJson()).toJson(), a.toJson());
  });

  test('one of no project is said to be', () async {
    TasksFolder.under = '/p';
    addTearDown(() => TasksFolder.under = null);
    await connect();
    final json = await bridge.handle(LinkMethods.schedules, {});
    expect(read(json).single.projectName, 'No folder');
  });

  test(
    'told of each change once asked for, not before, and once each',
    () async {
      await connect();
      tasks.setEnabled('a', false);
      await settle();
      expect(told, isEmpty);
      await bridge.handle(LinkMethods.schedules, {});
      await bridge.handle(LinkMethods.schedules, {});
      tasks
        ..setEnabled('a', true)
        ..put(task('b'));
      await settle();
      expect(told, hasLength(1));
      expect(read(told.single).map((s) => s.id), ['a', 'b']);

      bridge.dispose();
      tasks.remove('b');
      await settle();
      expect(told, hasLength(1));
    },
  );

  test('turned off and on, run, deleted', () async {
    await connect();
    Future<LinkSchedule> set(bool enabled) async => LinkSchedule.fromJson(
      (await bridge.handle(LinkMethods.setSchedule, {
        'schedule': 'a',
        'enabled': enabled,
      }) as Map).cast(),
    );
    expect(await set(false), _off);
    expect(tasks['a']!.enabled, isFalse);
    expect((await set(true)).next, isNotNull);

    await bridge.handle(LinkMethods.runSchedule, {'schedule': 'a'});
    await settle();
    expect(runner.started, ['a']);
    await expectLater(
      bridge.handle(LinkMethods.runSchedule, {'schedule': 'a'}),
      refused(LinkErrors.busy),
    );
    await bridge.handle(LinkMethods.deleteSchedule, {'schedule': 'a'});
    expect(tasks.tasks, isEmpty);
    await expectLater(
      bridge.handle(LinkMethods.runSchedule, {'schedule': 'a'}),
      refused(LinkErrors.notFound),
    );
  });

  test('run by another copy of the app: listed, not to be changed; none '
      'here, said so', () async {
    await connect(lock: _TakenLock());
    expect(
      await bridge.handle(LinkMethods.schedules, {}),
      containsPair('elsewhere', true),
    );
    for (final method in [
      LinkMethods.setSchedule,
      LinkMethods.runSchedule,
      LinkMethods.deleteSchedule,
    ]) {
      await expectLater(
        bridge.handle(method, {'schedule': 'a'}),
        refused(LinkErrors.unsupported),
      );
    }
    await connect(offered: false);
    await expectLater(
      bridge.handle(LinkMethods.schedules, {}),
      refused(LinkErrors.unsupported),
    );
  });
}

final _off = isA<LinkSchedule>()
    .having((s) => s.enabled, 'enabled', isFalse)
    .having((s) => s.next, 'next', isNull);

class _TakenLock implements TaskLock {
  @override
  Future<bool> acquire() async => false;

  @override
  Future<void> release() async {}
}

class _Runner implements TaskRunner {
  final List<String> started = [];

  @override
  Future<void> start(ScheduledTask task, TaskRun run, TaskReport report) async {
    started.add(task.id);
    report(TaskRunState.running);
  }
}
