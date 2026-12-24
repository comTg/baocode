import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/codex/codex_kernel.dart';
import 'package:baocode/kernel/codex/mock_codex_transport.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/schedule/scheduled_task.dart';
import 'package:baocode/schedule/task_runner.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/schedule/task_time.dart';
import 'package:baocode/schedule/tasks_folder.dart';
import 'package:baocode/workspace/agent_worktree.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show FakeCli;

void main() {
  late Directory folder;
  late ModelProviders providers;
  late List<(ClaudeLaunch, FakeCli)> clis;
  late List<_Codex> codexes;
  late Workspace workspace;
  late WorkspaceTaskRunner runner;
  late List<(TaskRunState, String?, TaskReason?, String?)> told;
  late List<TaskWorktree> worktrees;
  final planned = DateTime(2026, 6, 3, 9);

  setUp(() async {
    folder = Directory.systemTemp.createTempSync('schedule');
    clis = [];
    codexes = [];
    told = [];
    worktrees = [];
    providers = ModelProviders.memory();
    late final KernelDescriptor claude;
    claude = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      icon: Icons.auto_awesome_rounded,
      description: '',
      create: (context) => ClaudeCodeKernel(
        claude,
        context,
        providers: providers,
        start: (launch) async {
          final cli = FakeCli();
          clis.add((launch, cli));
          return cli;
        },
      ),
    );
    late final KernelDescriptor codex;
    codex = KernelDescriptor(
      id: 'codex',
      label: 'Codex',
      icon: Icons.data_object_rounded,
      description: '',
      create: (context) => CodexKernel(
        codex,
        context,
        start: (_) async {
          final server = _Codex();
          codexes.add(server);
          return server;
        },
      ),
    );
    workspace = Workspace(
      kernels: [claude, codex],
      projects: [Project('app', folder.path)],
    );
    await workspace.load();
    runner = WorkspaceTaskRunner(
      workspace,
      clock: () => planned.add(const Duration(seconds: 3)),
      reach: (host) async => throw StateError('$host is away'),
    );
  });

  tearDown(() {
    runner.dispose();
    workspace.dispose();
    folder.deleteSync(recursive: true);
  });

  ScheduledTask task({
    String? session,
    String? project,
    String kernel = 'claude-code',
    bool worktree = false,
    String name = 'Morning check',
    Map<String, String> settings = const {
      'model': 'haiku',
      'permission': 'dontAsk',
    },
    List<TaskRun> runs = const [],
  }) => ScheduledTask(
    id: 't',
    name: name,
    prompt: 'Check the build',
    time: CronAt.tryParse('0 9 * * *')!,
    project: project ?? folder.path,
    session: session,
    worktree: worktree,
    kernel: kernel,
    settings: settings,
    runs: runs,
  );

  TaskRun run([DateTime? at]) => TaskRun(
    id: 'r',
    planned: at ?? planned,
    at: planned,
    state: TaskRunState.starting,
  );

  void report(
    TaskRunState state, {
    String? session,
    TaskWorktree? worktree,
    TaskReason? reason,
    String? detail,
  }) {
    told.add((state, session, reason, detail));
    if (worktree != null) worktrees.add(worktree);
  }

  /// The states told, each once as it came.
  List<TaskRunState> states() => [
    for (final (i, (state, _, _, _)) in told.indexed)
      if (i == 0 || told[i - 1].$1 != state) state,
  ];

  AgentThread titled(String title) =>
      workspace.threads.firstWhere((thread) => thread.title == title);

  void begins(FakeCli cli, String session) =>
      cli.push({'type': 'system', 'subtype': 'init', 'session_id': session});

  void ends(FakeCli cli, {String? error}) => cli.push({
    'type': 'result',
    'subtype': error == null ? 'success' : 'error_during_execution',
    'is_error': error != null,
    'result': ?error,
  });

  /// A conversation of the user's, its first turn over.
  Future<AgentThread> mine({String title = 'Mine'}) async {
    final thread = workspace.startAgent(workspace.projectAt(folder.path));
    workspace.rename(thread, title);
    thread.session.send(const ComposerMessage(text: 'hello'));
    await pumpEventQueue();
    begins(clis.last.$2, 'mine');
    ends(clis.last.$2);
    await pumpEventQueue();
    return thread;
  }

  Future<Object?> refused(ScheduledTask task) async {
    try {
      await runner.start(task, run(), report);
    } on TaskNotStarted catch (error) {
      return error;
    }
    return null;
  }

  test('a new conversation, on the task\'s own model and approvals, and told '
      'it is a scheduled one; done as its turn ends', () async {
    final before = workspace
        .newAgentSetup(workspace.projectAt(folder.path))
        .settings;
    final shown = workspace.current;
    await runner.start(task(), run(), report);
    await pumpEventQueue();

    final thread = titled('Morning check');
    expect(workspace.current, shown);
    expect(thread.session.selected(KernelChoiceKind.model), 'haiku');
    expect(thread.session.selected(KernelChoiceKind.permission), 'dontAsk');
    final (_, cli) = clis.last;
    final sent = '${cli.users.single['message']}';
    expect(sent, contains('Check the build'));
    expect(sent, contains('scheduled task "Morning check"'));
    expect(sent, contains('due at 2026-06-03 09:00.'));
    expect(
      (thread.session.itemAt(0) as UserMessageItem).text,
      'Check the build',
    );

    begins(cli, 'run-1');
    await pumpEventQueue();
    ends(cli);
    await pumpEventQueue();
    expect(states(), [TaskRunState.running, TaskRunState.done]);
    expect(told.last.$2, 'run-1');

    // The user's next conversation starts as it would have; so too after
    // something is picked in the task's.
    final approvals = thread.session.permissions!;
    approvals.onSelected(
      approvals.options.firstWhere((o) => o.id == 'bypassPermissions'),
    );
    await pumpEventQueue();
    expect(
      workspace.newAgentSetup(workspace.projectAt(folder.path)).settings,
      before,
    );
  });

  test('Codex, which takes no model to start on, is put on the task\'s '
      'before it is sent anything', () async {
    await runner.start(
      task(
        kernel: 'codex',
        settings: const {
          'model': 'gpt-5.5',
          'effort': 'high',
          'permission': 'auto-review',
        },
      ),
      run(),
      report,
    );
    await pumpEventQueue();
    final turn = codexes.single.sent('turn/start').single;
    expect(turn['model'], 'gpt-5.5');
    expect(turn['effort'], 'high');
    expect('${turn['input']}', contains('Check the build'));
    expect(
      titled('Morning check').session.selected(KernelChoiceKind.permission),
      'auto-review',
    );
    workspace.delete(titled('Morning check'));

    final error = await refused(
      task(kernel: 'codex', settings: const {'model': 'gpt-0'}),
    ) as TaskNotStarted;
    expect(error.reason, TaskReason.modelGone);
  });

  test('sent late, its agent is told so', () async {
    await runner.start(
      task(),
      run(planned.subtract(const Duration(hours: 3))),
      report,
    );
    await pumpEventQueue();
    expect(
      '${clis.last.$2.users.single['message']}',
      allOf(
        contains('due at 2026-06-03 06:00; it is sent only now'),
        contains('at 2026-06-03 09:00'),
      ),
    );
  });

  test('it waits on the user, then goes on; an error is told', () async {
    await runner.start(task(), run(), report);
    await pumpEventQueue();
    final (_, cli) = clis.last;
    begins(cli, 'run-1');
    cli.push({
      'type': 'control_request',
      'request_id': 'q1',
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'AskUserQuestion',
        'tool_use_id': 'toolu_1',
        'input': {
          'questions': [
            {
              'question': 'Which?',
              'header': 'Pick',
              'multiSelect': false,
              'options': [
                {'label': 'A', 'description': ''},
                {'label': 'B', 'description': ''},
              ],
            },
          ],
        },
      },
    });
    await pumpEventQueue();
    expect(states(), [TaskRunState.running, TaskRunState.waiting]);
    ends(cli, error: 'Out of credit');
    await pumpEventQueue();
    expect(told.last.$1, TaskRunState.failed);
    expect(told.last.$4, contains('Out of credit'));
  });

  test(
    'stopped by the user, or its conversation deleted, it is cut short',
    () async {
      await runner.start(task(), run(), report);
      await pumpEventQueue();
      begins(clis.last.$2, 'run-1');
      await pumpEventQueue();
      titled('Morning check').session.stop();
      await pumpEventQueue();
      ends(clis.last.$2);
      await pumpEventQueue();
      expect(states().last, TaskRunState.stopped);

      told.clear();
      await runner.start(task(), run(), report);
      await pumpEventQueue();
      workspace.delete(workspace.threads.last);
      await pumpEventQueue();
      expect(states().last, TaskRunState.stopped);
    },
  );

  test('in a conversation there is: on what that is on; not while it is at '
      'work', () async {
    final thread = await mine();
    final model = thread.session.selected(KernelChoiceKind.model);
    final count = workspace.threads.length;
    await runner.start(task(session: 'mine'), run(), report);
    await pumpEventQueue();
    expect(workspace.threads, hasLength(count));
    expect(thread.title, 'Mine');
    expect(thread.session.selected(KernelChoiceKind.model), model);
    expect(
      '${clis.last.$2.users.last['message']}',
      contains('Check the build'),
    );

    final busy = await refused(task(session: 'mine')) as TaskNotStarted;
    expect((busy.reason, busy.state), (TaskReason.busy, TaskRunState.skipped));
    ends(clis.last.$2);
    await pumpEventQueue();
    expect(states().last, TaskRunState.done);
  });

  test(
    'a held queue item neither keeps a task running nor blocks its next run',
    () async {
      final thread = await mine();
      await runner.start(task(session: 'mine'), run(), report);
      await pumpEventQueue();
      final chat = thread.session;
      final first = chat.send(const ComposerMessage(text: 'first'))!;
      final held = chat.send(const ComposerMessage(text: 'wait here'))!;
      await pumpEventQueue();
      expect(await chat.setQueuedHeld(held, held: true), isTrue);
      final cli = clis.last.$2;
      ends(cli);
      cli.push({
        'type': 'command_lifecycle',
        'command_uuid': first,
        'state': 'started',
      });
      await pumpEventQueue();
      ends(cli);
      await pumpEventQueue();
      expect(chat.queued.single.$2.held, isTrue);
      expect(states().last, TaskRunState.done);
      await runner.start(task(session: 'mine'), run(), report);
      await pumpEventQueue();
      expect(chat.queued.single.$2.held, isTrue);
      expect(states().last, TaskRunState.running);
    },
  );

  test('the conversation, folder, agent or model gone, it says which and '
      'leaves nothing behind', () async {
    final count = workspace.threads.length;
    Future<void> gone(ScheduledTask task, TaskReason reason) async {
      final error = await refused(task) as TaskNotStarted;
      expect((error.reason, error.again), (reason, false));
      expect(workspace.threads, hasLength(count));
    }

    await gone(task(session: 'nope'), TaskReason.sessionGone);
    await gone(task(project: '${folder.path}/x'), TaskReason.projectGone);
    await gone(task(kernel: 'other'), TaskReason.agentGone);
    await gone(
      task(settings: const {'model': '@gone/gpt-0'}),
      TaskReason.modelGone,
    );
    expect(clis.where((cli) => cli.$2.users.isNotEmpty), isEmpty);
  });

  test('of no project, it works in the folder kept for such, made for it; '
      'on its own approvals still', () async {
    final under = TasksFolder.under = '${folder.path}/BaoCode/Tasks';
    addTearDown(() => TasksFolder.under = null);
    await runner.start(task(project: under), run(), report);
    await pumpEventQueue();

    expect(Directory(under).existsSync(), isTrue);
    final (launch, cli) = clis.last;
    expect(launch.cwd, under);
    expect('${cli.users.single['message']}', contains('in no project'));
    final thread = titled('Morning check');
    expect(thread.session.selected(KernelChoiceKind.permission), 'dontAsk');
    expect(workspace.projects, contains(thread.project));

    // What a run left is there for the next.
    ends(cli);
    await pumpEventQueue();
    final left = File('$under/morning-check.md')..writeAsStringSync('ok');
    await runner.start(task(project: under), run(), report);
    expect(left.readAsStringSync(), 'ok');
  });

  test('its host away, it is to be tried again', () async {
    final error =
        await refused(task(project: 'ssh://box/srv/app')) as TaskNotStarted;
    expect(error.reason, TaskReason.unreachable);
    expect(error.again, isTrue);
  });

  test('the conversation of the run before is archived; pinned, or failed, '
      'it stays', () async {
    final last = await mine();
    TaskRun before(TaskRunState state) => TaskRun(
      id: 'before',
      planned: planned,
      at: planned,
      state: state,
      session: 'mine',
    );
    Future<bool> archivedAfter(TaskRunState state) async {
      await runner.start(task(runs: [run(), before(state)]), run(), report);
      return last.archived;
    }

    workspace.setPinned(last, true);
    expect(await archivedAfter(TaskRunState.done), isFalse);
    workspace.setPinned(last, false);
    expect(await archivedAfter(TaskRunState.failed), isFalse);
    expect(await archivedAfter(TaskRunState.done), isTrue);
  });

  test(
    'on a model that has no such approvals, on those that wait on no one',
    () async {
      providers.save(
        const ModelProvider(
          id: 'gw',
          name: 'Gateway',
          protocol: ProviderProtocol.openaiChat,
          baseUrl: 'https://gw.example.com/v1',
          models: [ProviderModel(id: 'gpt-5', contextWindow: 400000)],
        ),
      );
      await runner.start(
        task(settings: const {'model': '@gw/gpt-5', 'permission': 'auto'}),
        run(),
        report,
      );
      expect(
        titled('Morning check').session.selected(KernelChoiceKind.permission),
        'dontAsk',
      );
    },
  );

  group('in a worktree of its own', () {
    String git(List<String> arguments, {String? at}) {
      final result = Process.runSync('git', [
        '-c',
        'user.name=t',
        '-c',
        'user.email=t@t',
        ...arguments,
      ], workingDirectory: at ?? folder.path);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return '${result.stdout}'.trim();
    }

    setUp(() {
      git(['init', '-q', '-b', 'main']);
      File('${folder.path}/a.txt').writeAsStringSync('one\n');
      git(['add', '.']);
      git(['commit', '-qm', 'one']);
      addTearDown(() {
        for (final (:path, branch: _) in worktrees) {
          final made = Directory(path);
          if (made.existsSync()) made.deleteSync(recursive: true);
        }
      });
    });

    test('its agent may work there as in the project, and is told to; its '
        'run keeps which', () async {
      await runner.start(task(worktree: true), run(), report);
      await pumpEventQueue();
      final (:path, :branch) = worktrees.single;
      expect(branch, 'task/morning-check-20260603-090003');
      expect(File('$path/a.txt').existsSync(), isTrue);
      expect(git(['branch', '--show-current'], at: path), branch);
      final (launch, cli) = clis.last;
      expect(launch.cwd, folder.path);
      expect(launch.directories, [path]);
      expect(launch.folderInstructions, isFalse);
      expect(
        '${cli.users.single['message']}',
        contains('Work in $path (branch $branch'),
      );
    });

    test('Codex may write there too', () async {
      await runner.start(
        task(
          kernel: 'codex',
          worktree: true,
          settings: const {'permission': 'sandbox-only'},
        ),
        run(),
        report,
      );
      await pumpEventQueue();
      expect(codexes.single.sent('turn/start').single['sandboxPolicy'], {
        'type': 'workspaceWrite',
        'writableRoots': [worktrees.single.path],
      });
    });

    test(
      'put away with the conversation before it: with nothing to lose, '
      'gone; with files not committed, kept; committed, its branch is',
      () async {
        Future<TaskWorktree> after(void Function(String path) work) async {
          await runner.start(task(worktree: true), run(), report);
          await pumpEventQueue();
          final id = 'run-${worktrees.length}';
          begins(clis.last.$2, id);
          final made = worktrees.last;
          work(made.path);
          ends(clis.last.$2);
          await pumpEventQueue();
          final before = TaskRun(
            id: 'before',
            planned: planned,
            at: planned,
            state: TaskRunState.done,
            session: id,
            worktree: made,
          );
          // Its next run, which needs none of its own here.
          await runner.start(task(runs: [run(), before]), run(), report);
          expect(workspace.threadOfSession(id)!.archived, isTrue);
          for (var i = 0; i < 100 && Directory(made.path).existsSync(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return made;
        }

        bool there(TaskWorktree made) => Directory(made.path).existsSync();
        bool branch(TaskWorktree made) =>
            git(['branch', '--list', made.branch]).isNotEmpty;

        final idle = await after((_) {});
        expect((there(idle), branch(idle)), (false, false));
        // Its name of the second, free again.
        final busy = await after(
          (path) => File('$path/new.txt').writeAsStringSync('work'),
        );
        expect((there(busy), branch(busy)), (true, true));
        Directory(busy.path).deleteSync(recursive: true);
        git(['worktree', 'prune']);
        git(['branch', '-D', busy.branch]);
        final kept = await after((path) {
          File('$path/a.txt').writeAsStringSync('two\n');
          git(['commit', '-qam', 'two'], at: path);
        });
        expect((there(kept), branch(kept)), (false, true));
      },
    );

    test('not to be made, the run fails and leaves nothing', () async {
      final elsewhere = Directory.systemTemp.createTempSync('no-repo');
      addTearDown(() => elsewhere.deleteSync(recursive: true));
      final count = workspace.threads.length;
      final error = await refused(
        task(project: elsewhere.path, worktree: true),
      ) as TaskNotStarted;
      expect(error.reason, TaskReason.worktree);
      expect(workspace.threads, hasLength(count));
      // Made, but no conversation to have it.
      await refused(task(kernel: 'other', worktree: true));
      expect(git(['worktree', 'list']).split('\n'), hasLength(1));
      expect(git(['branch', '--list', 'task/*']), isEmpty);
    });

    test('only a project in a repository can have one', () async {
      Future<bool> can(String path) =>
          canHaveAgentWorktree(workspace, workspace.projectAt(path));
      expect(await can(folder.path), isTrue);
      final inner = Directory('${folder.path}/packages/a')
        ..createSync(recursive: true);
      expect(await can(inner.path), isTrue);
      final elsewhere = Directory.systemTemp.createTempSync('no-repo');
      addTearDown(() => elsewhere.deleteSync(recursive: true));
      expect(await can(elsewhere.path), isFalse);
      expect(await can('${elsewhere.path}/gone'), isFalse);
    });

    test('its branch is of letters and digits, whatever the name', () {
      String branch(String name) => WorkspaceTaskRunner.branchOf(
        task(name: name),
        DateTime(2026, 6, 3, 9, 5, 7),
      );
      expect(branch('Fix: a/b ~ [c]?'), 'task/fix-a-b-c-20260603-090507');
      expect(branch('每日 构建？'), 'task/每日-构建-20260603-090507');
      expect(branch('??'), 'task/run-20260603-090507');
    });
  });

  test('from its time to its conversation\'s end, kept as it goes', () async {
    final store = MemoryPreferenceStore({
      'tasks': [task().copyWith(nextAt: () => planned).toJson()],
    });
    final tasks = TaskScheduler(
      store: store,
      clock: () => planned.add(const Duration(seconds: 3)),
    );
    addTearDown(tasks.dispose);
    await tasks.load();
    expect(workspace.threads.where((t) => t.title == 'Morning check'), isEmpty);
    tasks.runner = runner;
    await pumpEventQueue();
    begins(clis.last.$2, 'run-1');
    await pumpEventQueue();
    expect(tasks['t']!.activeRun!.session, 'run-1');
    ends(clis.last.$2);
    await pumpEventQueue();

    final kept = ScheduledTask.fromJson(
      (store.preferences['tasks']! as List).single,
    )!;
    expect(kept.runs.single.state, TaskRunState.done);
    expect(kept.runs.single.session, 'run-1');
    expect(kept.nextAt, planned.add(const Duration(days: 1)));
    expect(workspace.threadOfSession('run-1')!.title, 'Morning check');
  });
}

/// Codex, what it is asked kept.
class _Codex extends MockCodexTransport {
  final List<Map<String, Object?>> written = [];

  List<Map<Object?, Object?>> sent(String method) => [
    for (final message in written)
      if (message['method'] == method)
        message['params']! as Map<Object?, Object?>,
  ];

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    super.write(message);
  }
}
