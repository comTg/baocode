import 'package:baocode/chat/composer/composer_picker.dart';
import 'package:baocode/chat/composer/session_model_picker.dart';
import 'package:baocode/chat/floating/floating_layer.dart';
import 'package:baocode/ide/ide_button.dart';
import 'package:baocode/ide/ide_hover.dart';
import 'package:baocode/ide/ide_switch.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/main.dart';
import 'package:baocode/schedule/schedule_editor.dart';
import 'package:baocode/schedule/schedule_view.dart';
import 'package:baocode/schedule/scheduled_task.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/schedule/task_time.dart';
import 'package:baocode/schedule/tasks_folder.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late TaskScheduler tasks;
  late Workspace workspace;
  late _Runner runner;

  const noProject = '/home/me/BaoCode/Tasks';

  setUp(() {
    TaskEditor.canWorktree = (_, _) async => false;
    TasksFolder.under = noProject;
  });
  tearDown(() => TasksFolder.under = null);

  /// The app, its scheduled tasks shown.
  Future<void> pump(
    WidgetTester tester, {
    List<ScheduledTask> kept = const [],
    Workspace? on,
  }) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    runner = _Runner();
    tasks = TaskScheduler.current = TaskScheduler(
      store: MemoryPreferenceStore({
        'tasks': [for (final task in kept) task.toJson()],
      }),
    );
    await tasks.load();
    tasks.runner = runner;
    workspace = on ?? Workspace.mock();
    await tester.pumpWidget(BaoCodeApp(workspace: workspace));
    await tester.pump();
    await tester.tap(find.text('Scheduled'));
    await tester.pump();
    expect(find.byType(ScheduleView), findsOneWidget);
  }

  /// The scheduler's timers gone with the test.
  void scheduled(String name, Future<void> Function(WidgetTester) body) =>
      testWidgets(name, (tester) async {
        try {
          await body(tester);
        } finally {
          tasks.dispose();
          TaskScheduler.current = null;
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 1));
        }
      });

  Finder button(String label) => find.widgetWithText(IdeButton, label);
  bool pressable(WidgetTester tester, String label) =>
      tester.widget<IdeButton>(button(label)).onPressed != null;
  Finder says(String hover) =>
      find.byWidgetPredicate((w) => w is IdeHover && w.message == hover);
  Finder field(String label) => find.descendant(
    of: find.bySemanticsLabel(label),
    matching: find.byType(TextField),
  );

  ScheduledTask task({
    String id = 'a',
    String name = 'Morning check',
    String cron = '0 9 * * 1-5',
    String project = 'x',
    bool enabled = true,
    List<TaskRun> runs = const [],
  }) => ScheduledTask(
    id: id,
    name: name,
    prompt: 'Check the build',
    time: CronAt.tryParse(cron)!,
    project: project,
    enabled: enabled,
    nextAt: enabled ? CronAt.tryParse(cron)!.next(DateTime.now()) : null,
    runs: runs,
  );

  scheduled('none yet: one is made, on approvals that wait on no one', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(button('New Task'));
    await tester.pump();
    expect(pressable(tester, 'Create'), isFalse);

    await tester.enterText(
      find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            w.decoration?.hintText == 'What should the agent do?',
      ),
      'Check the build\nand say what broke',
    );
    await tester.enterText(field('Time'), '8:05');
    await tester.pump();
    expect(find.byType(SessionModelPicker), findsOneWidget);
    expect(pressable(tester, 'Create'), isTrue);

    await tester.enterText(field('Time'), '25:00');
    await tester.pump();
    expect(pressable(tester, 'Create'), isFalse);
    await tester.enterText(field('Time'), '8:05');
    await tester.pump();
    final before = workspace
        .newAgentSetup(workspace.sidebarProjects.first)
        .settings;
    await tester.tap(button('Create'));
    await tester.pump();

    final made = tasks.tasks.single;
    // Named after what it asks, for want of a name.
    expect(made.name, 'Check the build');
    expect(made.time.toJson(), {'cron': '5 8 * * *'});
    expect(made.enabled, isTrue);
    expect(made.nextAt, isNotNull);
    expect(made.settings[KernelChoiceKind.model.name], isNotNull);
    expect(
      made.settings[KernelChoiceKind.permission.name],
      anyOf('auto', 'auto-review', 'dontAsk', 'sandbox-only'),
    );
    expect(made.settings.keys, isNot(contains(KernelChoiceKind.mode.name)));
    // Not what the user's own next conversation starts on.
    expect(
      workspace.newAgentSetup(workspace.sidebarProjects.first).settings,
      before,
    );
    // Back in the list, its switch, name and time.
    expect(find.text('Check the build'), findsOneWidget);
    expect(find.textContaining('08:05'), findsOneWidget);
  });

  scheduled('turned off and on in the list; its name opens it, the way it is '
      'kept', (tester) async {
    await pump(tester, kept: [task()]);
    await tester.tap(find.byType(IdeSwitch));
    await tester.pump();
    expect(tasks['a']!.enabled, isFalse);
    expect(find.textContaining('09:00'), findsNothing);
    await tester.tap(find.byType(IdeSwitch));
    await tester.pump();
    expect(tasks['a']!.nextAt, isNotNull);

    await tester.tap(find.text('Morning check'));
    await tester.pump();
    expect(find.text('Weekdays'), findsOneWidget);
    expect(find.text('09:00'), findsOneWidget);
    expect(find.text('Check the build'), findsOneWidget);
    await tester.enterText(field('Time'), '10:15');
    await tester.pump();
    await tester.tap(button('Save'));
    await tester.pump();
    expect(tasks['a']!.time.toJson(), {'cron': '15 10 * * 1-5'});
    expect(tasks['a']!.name, 'Morning check');
  });

  scheduled('run now, its run shows; why one did not go through is said; '
      'deleted, asked first', (tester) async {
    final at = DateTime.now().subtract(const Duration(days: 2));
    await pump(
      tester,
      kept: [
        task(
          runs: [
            TaskRun(
              id: 'r',
              planned: at,
              at: at,
              state: TaskRunState.failed,
              reason: TaskReason.modelGone,
              detail: 'gpt-0',
            ),
          ],
        ),
      ],
    );
    await tester.tap(find.text('Morning check'));
    await tester.pump();
    expect(find.text('The model is unavailable · gpt-0'), findsOneWidget);

    await tester.tap(button('Run Now'));
    await tester.pump();
    await tester.pump();
    expect(runner.started, ['a']);
    expect(says('Running'), findsOneWidget);
    expect(pressable(tester, 'Run Now'), isFalse);
    runner.report!(TaskRunState.done);
    await tester.pump();
    expect(says('Done'), findsOneWidget);

    await tester.tap(button('Delete'));
    await tester.pump();
    expect(find.text('Delete “Morning check”?'), findsOneWidget);
    expect(tasks['a'], isNotNull);
    await tester.tap(find.text('Delete').last);
    await tester.pump();
    await tester.pump();
    expect(tasks.tasks, isEmpty);
    expect(button('New Task'), findsOneWidget);
  });

  scheduled('in a conversation there is, it goes on on what that is on', (
    tester,
  ) async {
    final kernels = [
      KernelDescriptor(
        id: MockKernels.claudeCode.id,
        label: MockKernels.claudeCode.label,
        icon: MockKernels.claudeCode.icon,
        description: '',
        create: MockKernels.claudeCode.create,
        catalog: _Catalog(),
      ),
    ];
    final kept = Workspace(kernels: kernels);
    await tester.runAsync(kept.load);
    await pump(
      tester,
      on: kept,
      kept: [task(project: '/tmp/app')],
    );
    await tester.tap(find.text('Morning check'));
    await tester.pump();
    expect(find.byType(SessionModelPicker), findsOneWidget);
    await tester.tap(find.text('New chat each time'));
    await tester.pump();
    await tester.tap(
      find
          .descendant(
            of: find.byType(FloatingLayer),
            matching: find.text('Fix the tests'),
          )
          .last,
    );
    await tester.pump();
    // Nothing to pick then: it is on what it is on.
    expect(find.byType(SessionModelPicker), findsNothing);
    await tester.tap(button('Save'));
    await tester.pump();
    expect(tasks['a']!.session, 'session-1');
  });

  scheduled('in a repository, each run can have a worktree of its own', (
    tester,
  ) async {
    final here = Workspace(
      kernels: MockKernels.all,
      projects: const [Project('app', '/w/app'), Project('notes', '/w/notes')],
    );
    await tester.runAsync(here.load);
    TaskEditor.canWorktree = (_, project) async => project.name == 'app';
    await pump(
      tester,
      on: here,
      kept: [
        task(project: '/w/app'),
        task(id: 'b', name: 'Elsewhere', project: '/w/notes'),
      ],
    );
    Future<void> open(String name) async {
      await tester.tap(find.text(name));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('New chat each time'));
      await tester.pump();
    }

    final worktree = find.text('New chat and worktree each time');
    await open('Elsewhere');
    expect(worktree, findsNothing);
    await tester.tapAt(const Offset(1300, 800));
    await tester.pump();
    await tester.tap(button('Save'));
    await tester.pump();

    await open('Morning check');
    await tester.tap(worktree.last);
    await tester.pump();
    // On a model and approvals of the task's still.
    expect(find.byType(SessionModelPicker), findsOneWidget);
    await tester.tap(button('Save'));
    await tester.pump();
    expect(tasks['a']!.worktree, isTrue);
    expect(tasks['a']!.session, isNull);
    expect(tasks['b']!.worktree, isFalse);
  });

  scheduled('of no project: first in the menu, and no worktree for it', (
    tester,
  ) async {
    final here = Workspace(
      kernels: MockKernels.all,
      projects: const [
        Project('app', '/w/app'),
        // Listed, as after a run.
        Project('Tasks', noProject),
      ],
    );
    await tester.runAsync(here.load);
    TaskEditor.canWorktree = (_, _) async => true;
    await pump(
      tester,
      on: here,
      kept: [task(project: '/w/app')],
    );
    await tester.tap(find.text('Morning check'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('Project: app'));
    await tester.pump();
    // Not offered twice, by its folder's name too: that is the sidebar's.
    expect(find.text('Tasks'), findsOneWidget);
    await tester.tap(find.text('No folder'));
    // Picked once the menu has gone.
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.bySemanticsLabel('Project: No folder'), findsOneWidget);
    await tester.tap(find.text('New chat each time'));
    await tester.pump();
    expect(find.text('New chat and worktree each time'), findsNothing);
    await tester.tapAt(const Offset(1300, 800));
    await tester.pump();
    await tester.tap(button('Save'));
    await tester.pump();
    expect(tasks['a']!.project, noProject);
    expect(tasks['a']!.worktree, isFalse);
  });

  scheduled('with no projects at all, one can be made still', (tester) async {
    final none = Workspace(kernels: MockKernels.all);
    await tester.runAsync(none.load);
    await pump(tester, on: none);
    await tester.tap(button('New Task'));
    await tester.pump();
    expect(find.bySemanticsLabel('Project: No folder'), findsOneWidget);
    await tester.enterText(
      find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            w.decoration?.hintText == 'What should the agent do?',
      ),
      'Read the news',
    );
    await tester.pump();
    await tester.tap(button('Create'));
    await tester.pump();
    expect(tasks.tasks.single.project, noProject);
  });

  scheduled('each of its menus opens and closes', (tester) async {
    await pump(tester, kept: [task()]);
    await tester.tap(find.text('Morning check'));
    await tester.pump();
    final pickers = find.descendant(
      of: find.byType(ScheduleView),
      matching: find.byType(ComposerPicker),
    );
    expect(pickers, findsNWidgets(4));
    for (var i = 0; i < 4; i++) {
      await tester.tap(pickers.at(i));
      await tester.pump();
      expect(find.byType(FloatingLayer), findsWidgets);
      await tester.tapAt(const Offset(1300, 800));
      await tester.pump();
    }
  });

  scheduled('the conversations are back with another row, or its own again', (
    tester,
  ) async {
    await pump(tester, kept: [task()]);
    await tester.tap(find.text('Scheduled').first);
    await tester.pump();
    expect(find.byType(ScheduleView), findsNothing);
  });
}

class _Runner implements TaskRunner {
  final List<String> started = [];
  TaskReport? report;

  @override
  Future<void> start(ScheduledTask task, TaskRun run, TaskReport report) async {
    started.add(task.id);
    this.report = report;
    report(TaskRunState.running);
  }
}

/// A conversation kept, in a project of its own.
class _Catalog implements SessionCatalog {
  static final _kept = SessionRecord(
    id: 'session-1',
    title: 'Fix the tests',
    updatedAt: DateTime(2026, 6, 3, 14),
    cwd: '/tmp/app',
    path: '/tmp/app/session-1.jsonl',
  );

  @override
  Future<List<ProjectRecord>> projects() async => [
    ProjectRecord(path: '/tmp/app', sessions: [_kept]),
  ];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => const [];

  @override
  Future<void> delete(String id) async {}
}
