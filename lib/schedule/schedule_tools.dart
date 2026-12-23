import 'dart:convert';

import 'package:flutter/material.dart' show Icons;

import '../chat/chat_models.dart' show ToolKind;
import '../chat/composer/kernel_option_text.dart';
import '../kernel/agent_kernel.dart';
import '../kernel/claude_code/claude_sdk_tools.dart';
import '../kernel/kernel_types.dart';
import '../l10n/l10n.dart';
import '../workspace/session_tools.dart';
import '../workspace/workspace.dart';
import 'schedule_text.dart';
import 'scheduled_task.dart';
import 'task_scheduler.dart';
import 'task_setup.dart';
import 'task_time.dart';
import 'tasks_folder.dart';

/// The user's scheduled tasks for their agents to make, change and list
/// (docs/scheduled-tasks.md): the user is asked before one is made,
/// changed or deleted, but not before one is paused.
///
/// A task an agent makes goes no further unasked than the conversation it
/// is made in, and never in full access: it runs later, again and again,
/// with no one looking.
abstract final class ScheduleTools {
  static const create = 'schedule_create';
  static const list = 'schedule_list';
  static const update = 'schedule_update';
  static const delete = 'schedule_delete';
  static const names = {create, list, update, delete};

  static const _feature = 'schedule';

  /// Given as the project, for a task of none.
  static const _noProject = 'none';

  static const _instructions =
      'The user\'s scheduled tasks (schedule_* tools): a prompt BaoCode '
      'itself sends to an agent, once at a time or again and again, while it '
      'is open, whether this conversation goes on or not. Use them only for '
      'what the user asks to have done at a time or regularly ("every '
      'morning…", "on Friday at 3…", "remind me tomorrow…"). Never to wait: '
      'for something you started, or to look again in a while in this '
      'conversation, wait as you otherwise would. The user is asked before '
      'one is made or changed.';

  static void register(TaskScheduler scheduler, Workspace workspace) {
    for (final tool in _tools(scheduler, workspace)) {
      ClaudeSdkTools.register(tool);
    }
    ClaudeSdkTools.instructFor(
      _feature,
      (cwd) => _offeredIn(scheduler, workspace, cwd) ? _instructions : null,
    );
  }

  static void unregister() {
    names.forEach(ClaudeSdkTools.unregister);
    ClaudeSdkTools.instruct(_feature, null);
  }

  /// A project's agent's, in the copy of the app that runs them; not a
  /// bot's, whose user is not at the computer to be asked.
  static bool _offeredIn(
    TaskScheduler scheduler,
    Workspace workspace,
    String cwd,
  ) => scheduler.leading && !workspace.isAppFolder(cwd);

  static const _when = {
    'cron': {
      'type': 'string',
      'description':
          'For again and again: five cron fields in the user\'s local time, '
          'minute hour day-of-month month day-of-week ("0 9 * * 1-5": '
          'weekdays at 9).',
    },
    'at': {
      'type': 'string',
      'description': 'For once: the user\'s local time, as 2026-10-27T09:00.',
    },
  };

  static const _how = {
    'conversation': {
      'type': 'string',
      'enum': ['new', 'this'],
      'description':
          'new: a new conversation each time, which knows nothing of this '
          'one (the default). this: goes on in this conversation.',
    },
    'worktree': {
      'type': 'boolean',
      'description':
          'With a new conversation, in a repository: each run works in a '
          'worktree of its own, on a new branch. For tasks that change '
          'files.',
    },
  };

  static const _id = {
    'type': 'string',
    'description': 'The task\'s id, as schedule_list gives it.',
  };

  static List<ClaudeSdkTool> _tools(
    TaskScheduler scheduler,
    Workspace workspace,
  ) {
    ClaudeSdkTool tool(
      String name,
      String description,
      Map<String, Object?> properties,
      Future<Object> Function(Map<String, Object?> input, ClaudeSdkCall call)
      run, {
      List<String> required = const [],
    }) => ClaudeSdkTool(
      name: name,
      description: description,
      inputSchema: {
        'type': 'object',
        'properties': properties,
        if (required.isNotEmpty) 'required': required,
      },
      run: run,
      kind: ToolKind.other,
      summary: (input, _) => switch (input['name'] ?? input['id']) {
        final String named
            when input['name'] == null && scheduler[named] != null =>
          scheduler[named]!.name,
        final Object? other => '${other ?? ''}',
      },
      offeredIn: (cwd) => _offeredIn(scheduler, workspace, cwd),
      // It asks what there is to ask; the rest (listing, pausing) is
      // nothing to ask leave for.
      asksItself: true,
    );

    AgentThread callerOf(ClaudeSdkCall call) =>
        workspace.threadOfSession(call.sessionId) ??
        (throw StateError('This conversation is not listed yet: try again.'));

    ScheduledTask taskOf(Object? id) =>
        scheduler[id is String ? id.trim() : ''] ??
        (throw ArgumentError('No task "$id". List them with $list.'));

    return [
      tool(
        create,
        'Makes a scheduled task: BaoCode sends [prompt] to an agent at its '
        'time or times, while it is open. The user is asked first. It '
        'runs on this conversation\'s model, and with no approvals '
        'beyond its own.',
        {
          'name': {
            'type': 'string',
            'description': 'A few words for the list.',
          },
          'prompt': {
            'type': 'string',
            'description':
                'What the agent is asked each time, in full: it knows '
                'nothing of this conversation (unless it goes on in it), '
                'and no one may be there to answer it.',
          },
          ..._when,
          ..._how,
          'project': {
            'type': 'string',
            'description':
                'Project name or folder; "$_noProject" for what is about no '
                'project, which works in a folder BaoCode keeps for such '
                'tasks. Defaults to this conversation\'s.',
          },
          'model': {
            'type': 'string',
            'description':
                'The id or name of the model it runs on; this '
                'conversation\'s if none. Only when the user names one.',
          },
        },
        (input, call) async {
          final caller = callerOf(call);
          final prompt = _text(input['prompt'], 'prompt');
          final time =
              _timeOf(input) ??
              (throw ArgumentError('Give cron, or at. ${_now()}'));
          if (time.next(DateTime.now()) == null) {
            throw ArgumentError('That time has gone by. ${_now()}');
          }
          final here = input['conversation'] == 'this';
          final project = _projectOf(workspace, input['project'], caller);
          if (here && project != caller.project) {
            throw ArgumentError(
              'This conversation is in ${caller.project.name}: a task in '
              'another project takes a new one.',
            );
          }
          final worktree = !here && input['worktree'] == true;
          if (worktree) _inRepository(project.path);
          final settings = TaskSetup.from(caller.session);
          if (_optional(input['model']) case final named?) {
            final model = SessionTools.modelNamed(
              caller.session.models?.options ?? const [],
              named,
            );
            settings
              ..removeWhere((key, _) => key != KernelChoiceKind.permission.name)
              ..[KernelChoiceKind.model.name] = model.id;
          }
          final task = ScheduledTask(
            id: scheduler.newId(),
            name: _optional(input['name']) ?? _firstLine(prompt),
            prompt: prompt,
            time: time,
            project: project.path,
            session: here ? caller.id : null,
            worktree: worktree,
            kernel: caller.kernel.id,
            settings: settings,
          );
          final l10n = workspace.l10n();
          await _ask(
            call,
            create,
            l10n.scheduleAskCreate,
            _card(task, workspace, l10n, caller),
          );
          return _put(scheduler, task, workspace, 'Scheduled');
        },
        required: ['prompt'],
      ),
      tool(
        list,
        'Lists the user\'s scheduled tasks: id | name | on or off | when | '
        'next time | project | where | approvals | how its last run went. '
        'With [id], one of them with its prompt whole.',
        {'id': _id},
        (input, call) async {
          if (_optional(input['id']) case final id?) {
            final task = taskOf(id);
            return '${_line(task, workspace)}\n\n${task.prompt}';
          }
          final tasks = scheduler.tasks;
          if (tasks.isEmpty) return 'None. ${_now()}';
          return [
            _now(),
            for (final task in tasks) _line(task, workspace),
          ].join('\n');
        },
      ),
      tool(
        update,
        'Changes a scheduled task: what is not given stays. enabled false '
        'pauses it, true has it go on. The user is asked first, but not '
        'to pause one.',
        {
          'id': _id,
          'name': {'type': 'string'},
          'prompt': {'type': 'string'},
          ..._when,
          ..._how,
          'enabled': {'type': 'boolean'},
        },
        (input, call) async {
          final task = taskOf(input['id']);
          final caller = callerOf(call);
          final time = _timeOf(input);
          if (time != null && time.next(DateTime.now()) == null) {
            throw ArgumentError('That time has gone by. ${_now()}');
          }
          final prompt = _optional(input['prompt']);
          final session = switch (input['conversation']) {
            'this' when caller.project.path != task.project =>
              throw ArgumentError(
                'The task is in another project than this conversation.',
              ),
            'this' => () => caller.id,
            'new' => () => null,
            _ => null,
          };
          final changed = task.copyWith(
            name: _optional(input['name']),
            prompt: prompt,
            time: time,
            session: session,
            worktree: input['worktree'] as bool?,
            // At another time, it is to run then: as on its page.
            enabled:
                input['enabled'] as bool? ??
                (time != null && time != task.time ? true : null),
          );
          final to = changed.session != null && changed.worktree
              ? changed.copyWith(worktree: false)
              : changed;
          if (to.worktree) _inRepository(to.project);
          // What it does is not to be had done with more than is allowed
          // here: the user's own task in full access, say.
          final does =
              to.prompt != task.prompt ||
              to.session != task.session ||
              to.worktree != task.worktree;
          if (does) _within(task, to, caller);
          final pauses =
              input['enabled'] == false &&
              !does &&
              time == null &&
              to.name == task.name;
          if (!pauses) {
            final l10n = workspace.l10n();
            await _ask(
              call,
              update,
              l10n.scheduleAskUpdate,
              _card(to, workspace, l10n, caller),
            );
          }
          // The user may have changed it on its page while they were asked.
          if (!_same(taskOf(task.id), task)) {
            throw StateError(
              'The user changed the task meanwhile: look at it again ($list) '
              'before changing it.',
            );
          }
          return _put(scheduler, to, workspace, 'Changed');
        },
        required: ['id'],
      ),
      tool(
        delete,
        'Deletes a scheduled task, its record of runs with it; the '
        'conversations it started stay. The user is asked first. To stop '
        'it for a while, pause it ($update).',
        {'id': _id},
        (input, call) async {
          final task = taskOf(input['id']);
          final caller = callerOf(call);
          final l10n = workspace.l10n();
          await _ask(
            call,
            delete,
            l10n.scheduleDeleteTitle(task.name),
            _card(task, workspace, l10n, caller),
          );
          scheduler.remove(task.id);
          return 'Deleted "${task.name}".';
        },
        required: ['id'],
      ),
    ];
  }

  // --- What is asked -----------------------------------------------------------

  /// Asks the user, on the conversation; throws unless they allow it.
  static Future<void> _ask(
    ClaudeSdkCall call,
    String tool,
    String title,
    String card,
  ) async {
    final decision = await call.ask?.call(
      ApprovalRequest(
        id: '',
        title: title,
        toolName: 'mcp__${ClaudeSdkTools.server}__$tool',
        preview: TextPreview(card),
      ),
    );
    switch (decision) {
      case ApprovalDecision.allowOnce || ApprovalDecision.allowAlways:
        return;
      case ApprovalDecision.deny:
        throw StateError(
          'The user did not allow it: do not try again unless they ask.',
        );
      case null:
        throw StateError(
          'The user is not asked in this conversation\'s approval mode, and '
          'this is theirs to allow: tell them they can do it on the '
          'Scheduled page in BaoCode\'s sidebar.',
        );
    }
  }

  /// [task] as the user reads it before they allow it: all that is run, and
  /// with what leave.
  static String _card(
    ScheduledTask task,
    Workspace workspace,
    AppLocalizations l10n,
    AgentThread caller,
  ) => [
    task.name,
    [
      task.time.label(l10n),
      TasksFolder.nameOf(workspace.projectAt(task.project), l10n),
      switch (task) {
        ScheduledTask(:final session?) =>
          workspace.threadOfSession(session)?.localizedTitle(l10n) ??
              l10n.scheduleReasonSessionGone,
        ScheduledTask(worktree: true) => l10n.scheduleNewWorktree,
        _ => l10n.scheduleNewChat,
      },
    ].join(' · '),
    // A conversation there is goes on with its own.
    if (task.session == null)
      [
        for (final MapEntry(:key, :value) in task.settings.entries)
          if (key == KernelChoiceKind.permission.name ||
              key.endsWith('.${KernelChoiceKind.permission.name}'))
            localizedKernelOption(
              l10n,
              task.kernel,
              KernelChoiceKind.permission,
              KernelOption(value, value, Icons.shield_outlined, ''),
            ).label,
        if (task.settings[KernelChoiceKind.model.name] case final model?)
          caller.session.models?.options
                  .where((option) => option.id == model)
                  .firstOrNull
                  ?.label ??
              model,
      ].join(' · '),
    '',
    task.prompt,
  ].join('\n');

  /// Throws where [to], [task] with something else to do, would do it with
  /// more than [caller]'s own conversation may.
  static void _within(
    ScheduledTask task,
    ScheduledTask to,
    AgentThread caller,
  ) {
    const page = 'the user can change it on the Scheduled page themselves.';
    if (to.session case final session?) {
      if (session == caller.id) return;
      throw StateError(
        'The task goes on in another conversation, on what that is '
        'allowed: $page',
      );
    }
    final own = TaskSetup.reachOf({
      KernelChoiceKind.permission.name:
          caller.session.selected(KernelChoiceKind.permission) ?? 'default',
    });
    if (TaskSetup.reachOf(to.settings) <= own) return;
    throw StateError(
      'The task runs with more approvals than this conversation has, so '
      'what it does is not changed from here: $page',
    );
  }

  /// Whether [a] and [b] say the same, their runs aside.
  static bool _same(ScheduledTask a, ScheduledTask b) {
    String said(ScheduledTask task) =>
        jsonEncode(task.copyWith(nextAt: () => null, runs: const []).toJson());
    return said(a) == said(b);
  }

  // --- What is said --------------------------------------------------------------

  static String _put(
    TaskScheduler scheduler,
    ScheduledTask task,
    Workspace workspace,
    String done,
  ) {
    scheduler.put(task);
    final kept = scheduler[task.id];
    if (kept == null) {
      throw StateError('Another copy of BaoCode runs the scheduled tasks now.');
    }
    return '$done: ${_line(kept, workspace)}\n'
        'It runs only while BaoCode is open. The user can see and change it, '
        'its approvals too, on the Scheduled page in BaoCode\'s sidebar.';
  }

  static String _line(ScheduledTask task, Workspace workspace) => [
    task.id,
    task.name,
    task.enabled ? 'on' : 'off',
    switch (task.time) {
      CronAt(:final source) => source,
      OnceAt(:final at) => 'once at ${_clock(at)}',
    },
    switch (task.nextAt) {
      final at? => 'next ${_clock(at)}',
      null => 'no next time',
    },
    TasksFolder.holds(task.project)
        ? 'no project'
        : workspace.projectAt(task.project).name,
    switch (task) {
      ScheduledTask(:final session?) => 'in conversation $session',
      ScheduledTask(worktree: true) => 'a new conversation and worktree each',
      _ => 'a new conversation each',
    },
    if (task.session == null)
      task.settings[KernelChoiceKind.permission.name] ?? 'its own approvals',
    switch (task.runs.firstOrNull) {
      final run? =>
        'last ${run.state.name} ${_clock(run.at)}'
            '${run.reason == null ? '' : ' (${run.reason!.name})'}',
      null => 'not run yet',
    },
  ].join(' | ');

  static String _now() => 'It is ${_clock(DateTime.now())} now.';

  static String _clock(DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }

  // --- What is given ---------------------------------------------------------------

  static String? _optional(Object? value) => switch (value) {
    final String text when text.trim().isNotEmpty => text.trim(),
    _ => null,
  };

  static String _text(Object? value, String name) =>
      _optional(value) ?? (throw ArgumentError('$name is empty'));

  static String _firstLine(String prompt) {
    final line = prompt.split('\n').first.trim();
    return line.length > 60 ? '${line.substring(0, 60)}…' : line;
  }

  /// The time [input] gives; null for none.
  static TaskTime? _timeOf(Map<String, Object?> input) {
    final cron = _optional(input['cron']);
    final at = _optional(input['at']);
    if (cron != null && at != null) {
      throw ArgumentError('Give cron or at, not both.');
    }
    if (cron != null) {
      return CronAt.tryParse(cron) ??
          (throw ArgumentError(
            '"$cron" is no cron expression of five fields, or never comes.',
          ));
    }
    if (at == null) return null;
    final time = DateTime.tryParse(at);
    if (time == null) {
      throw ArgumentError('"$at" is no time such as 2026-10-27T09:00.');
    }
    return OnceAt(time.toLocal());
  }

  /// Throws where [project] is none, for a worktree to be made of it.
  static void _inRepository(String project) {
    if (!TasksFolder.holds(project)) return;
    throw ArgumentError(
      'A task of no project has no repository to have a worktree of.',
    );
  }

  static Project _projectOf(
    Workspace workspace,
    Object? named,
    AgentThread caller,
  ) {
    final name = _optional(named);
    if (name == null) return caller.project;
    if (name == _noProject) {
      return workspace.projectAt(
        TasksFolder.path ??
            (throw StateError('There is no home folder for it to work in.')),
      );
    }
    final listed = workspace.sidebarProjects;
    return listed.where((project) => project.path == name).firstOrNull ??
        listed.where((project) => project.name == name).firstOrNull ??
        (throw ArgumentError(
          'No project "$name". Theirs: '
          '${listed.map((project) => '${project.name} (${project.path})').join(', ')}',
        ));
  }
}
