import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../kernel/agent_kernel.dart';
import '../remote/remote_location.dart';
import '../remote/ssh_host.dart';
import '../workspace/agent_worktree.dart';
import '../workspace/workspace.dart';
import 'scheduled_task.dart';
import 'task_scheduler.dart';
import 'task_setup.dart';
import 'tasks_folder.dart';

/// Runs the scheduled tasks as conversations of the workspace: each in a
/// new one of its project, on the task's own agent, model and approvals,
/// or in the conversation it names; then follows it to its turn's end.
class WorkspaceTaskRunner implements TaskRunner {
  WorkspaceTaskRunner(
    this.workspace, {
    this.reachWithin = const Duration(minutes: 1),
    this.listWithin = const Duration(seconds: 30),
    Future<void> Function(String host)? reach,
    DateTime Function()? clock,
  }) : _reach = reach ?? ((host) => SshHosts.instance[host].ready),
       _clock = clock ?? DateTime.now {
    workspace.addListener(_look);
  }

  final Workspace workspace;

  /// How long a remote project's host may take to be reached.
  final Duration reachWithin;

  /// How long an agent may take to list its models.
  final Duration listWithin;
  final Future<void> Function(String host) _reach;
  final DateTime Function() _clock;

  final Map<AgentThread, _Followed> _followed = Map.identity();

  /// How late a run is told to its agent.
  static const _late = Duration(minutes: 5);

  @override
  Future<void> start(ScheduledTask task, TaskRun run, TaskReport report) async {
    await workspace.loaded;
    if (RemoteLocation.hostOf(task.project) case final host?) {
      try {
        await _reach(host).timeout(reachWithin);
      } on Object catch (error) {
        throw TaskNotStarted(
          TaskReason.unreachable,
          detail: '$error',
          again: true,
        );
      }
    } else if (TasksFolder.holds(task.project)) {
      TasksFolder.make();
    } else if (!Directory(task.project).existsSync()) {
      throw const TaskNotStarted(TaskReason.projectGone);
    }
    final project = workspace.projectAt(task.project);
    final worktree = task.session == null && task.worktree
        ? await _worktree(task, project)
        : null;
    // The conversation made for it; its agent runs while its models are
    // awaited: not let go of before the prompt is with it.
    AgentThread? made;
    var attached = false;
    final AgentThread thread;
    final int from;
    try {
      thread = switch (task.session) {
        final session? => await _kept(task, session),
        null => made = _new(task, project, worktree),
      };
      final session = thread.session;
      if (made != null) {
        if (TaskSetup.modelOf(session, task.settings) == TaskModel.unknown &&
            session.models == null) {
          attached = true;
          session.attach();
          await TaskSetup.listed(session, within: listWithin);
        }
        _setModel(thread, task);
        // Its approvals are not to be had on every model: those that wait
        // on no one then, rather than on the user.
        workspace.pickFor(
          thread,
          () => TaskSetup.settleApprovals(
            session,
            wanted: task.settings[KernelChoiceKind.permission.name],
          ),
        );
      }
      from = session.lastTurnEndSeq;
      final sent = session.send(
        ComposerMessage(text: task.prompt),
        notes: [_note(task, run, worktree)],
      );
      if (sent == null) {
        throw TaskNotStarted(
          TaskReason.error,
          detail: session.health.message,
          again: true,
        );
      }
    } on Object {
      // Nothing was said in it: not left in the list, nor its worktree.
      if (made != null) workspace.delete(made);
      if (worktree != null) await clearAgentWorktree(project, worktree);
      rethrow;
    } finally {
      if (attached) made?.session.detach();
    }
    if (made != null) _putAwayLast(task, project);
    _followed[thread] = _Followed(from, report);
    report(TaskRunState.running, session: thread.id, worktree: worktree);
    if (thread.id == null) _awaitId(thread);
    _look();
  }

  Future<TaskWorktree> _worktree(ScheduledTask task, Project project) async {
    try {
      return await newAgentWorktree(
        workspace,
        project,
        branchOf(task, _clock()),
      );
    } on Object catch (error) {
      throw TaskNotStarted(TaskReason.worktree, detail: '$error');
    }
  }

  /// The branch a run of [task] at [at] works on: `task/<name>-<time>`, of
  /// letters and digits alone, whatever its name has.
  @visibleForTesting
  static String branchOf(ScheduledTask task, DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    final name = task.name
        .toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final short = String.fromCharCodes(name.runes.take(32));
    return 'task/${short.isEmpty ? 'run' : short}'
        '-${at.year}${two(at.month)}${two(at.day)}'
        '-${two(at.hour)}${two(at.minute)}${two(at.second)}';
  }

  /// Tells [thread]'s session as soon as it has one, for its run to open it
  /// while it goes on, and after a crash: not a change the workspace tells
  /// of.
  void _awaitId(AgentThread thread) {
    final session = thread.session;
    void look() {
      if (thread.id == null && _followed.containsKey(thread)) return;
      session.removeListener(look);
      _look();
    }

    session.addListener(look);
  }

  /// The conversation [session] names, its history read, free to be
  /// written to.
  Future<AgentThread> _kept(ScheduledTask task, String session) async {
    await workspace.listSessionsAt(task.project);
    final thread = workspace.threadOfSession(session);
    if (thread == null) throw const TaskNotStarted(TaskReason.sessionGone);
    final chat = thread.session;
    for (var i = 0; i < 300 && chat.loadingHistory; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (thread.status == ThreadStatus.needsInput) {
      throw const TaskNotStarted(
        TaskReason.waiting,
        state: TaskRunState.skipped,
      );
    }
    if (chat.isStreaming || chat.queued.isNotEmpty) {
      throw const TaskNotStarted(TaskReason.busy, state: TaskRunState.skipped);
    }
    return thread;
  }

  AgentThread _new(
    ScheduledTask task,
    Project project,
    TaskWorktree? worktree,
  ) {
    final thread = workspace.startAgentOn(
      project,
      kernel: task.kernel,
      settings: task.settings,
      reaches: [?worktree?.path],
    );
    if (thread == null) throw const TaskNotStarted(TaskReason.agentGone);
    workspace.rename(thread, task.name);
    return thread;
  }

  /// [thread] on [task]'s model: never sent on another, the one picked gone
  /// with the upstream it was of, say.
  void _setModel(AgentThread thread, ScheduledTask task) {
    final session = thread.session;
    switch (TaskSetup.modelOf(session, task.settings)) {
      case TaskModel.on:
        break;
      case TaskModel.offered:
        workspace.pickFor(
          thread,
          () => TaskSetup.pickModel(session, task.settings),
        );
      case TaskModel.unknown:
        // Claude Code takes it to start on, and says if it has none such;
        // native Codex did not come to list any.
        if (session.models != null) return;
        throw TaskNotStarted(
          TaskReason.error,
          detail: session.health.message,
          again: true,
        );
      case TaskModel.gone:
        throw TaskNotStarted(
          TaskReason.modelGone,
          detail: task.settings[KernelChoiceKind.model.name],
        );
    }
  }

  /// The conversation of [task]'s run before, done with and not kept in
  /// view: archived, for its runs not to fill the list, and its worktree
  /// with it as far as that has nothing to lose.
  void _putAwayLast(ScheduledTask task, Project project) {
    final last = task.runs
        .where((run) => !run.state.active && run.session != null)
        .firstOrNull;
    if (last == null || last.state != TaskRunState.done) return;
    if (workspace.threadOfSession(last.session) case final thread?) {
      if (thread.pinned ||
          workspace.isShown(thread) ||
          thread.shownStatus == ThreadStatus.running ||
          thread.status == ThreadStatus.needsInput) {
        return;
      }
      if (!thread.archived) workspace.setArchived(thread, true);
    }
    if (last.worktree case final worktree?) {
      unawaited(clearAgentWorktree(project, worktree));
    }
  }

  /// What the agent is told with the prompt, not shown.
  String _note(ScheduledTask task, TaskRun run, TaskWorktree? worktree) {
    final now = _clock();
    final late = now.difference(run.planned) > _late;
    return '<system-reminder>This message is sent by the user\'s scheduled '
        'task "${task.name}", not typed by them just now. It was due at '
        '${_time(run.planned)}'
        '${late ? '; it is sent only now, at ${_time(now)}, as the app was '
                  'closed or the computer asleep then: go by whichever time '
                  'the task means' : ''}'
        '. There may be no one at the computer: decide what you can '
        'yourself rather than ask, and say in your reply what you could not '
        'do.'
        '${switch (worktree) {
          (:final path, :final branch) => ' Work in $path (branch $branch, a worktree made for this run): read '
              'and edit the files and run the commands there, not in the '
              'project\'s own folder.',
          null => '',
        }}'
        '${TasksFolder.holds(task.project) ? ' The folder you are in is '
                  'shared by the user\'s tasks that are in no project. Files '
                  'you keep there stay for this task\'s next runs: name them '
                  'after it, and leave the others\' alone.' : ''}'
        '</system-reminder>';
  }

  static String _time(DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }

  /// Tells how those followed stand, as the workspace changes.
  void _look() {
    if (_followed.isEmpty) return;
    final listed = workspace.threads.toSet();
    for (final MapEntry(key: thread, value: followed) in [
      ..._followed.entries,
    ]) {
      if (!listed.contains(thread)) {
        _followed.remove(thread);
        followed.report(TaskRunState.stopped, reason: TaskReason.sessionGone);
        continue;
      }
      final session = thread.session;
      final error = _error(session);
      if (thread.status == ThreadStatus.needsInput) {
        followed.report(TaskRunState.waiting, session: thread.id);
      } else if (session.isStreaming || session.queued.isNotEmpty) {
        followed.report(TaskRunState.running, session: thread.id);
      } else if (session.lastTurnEndSeq > followed.from || error != null) {
        _followed.remove(thread);
        followed.report(
          error != null
              ? TaskRunState.failed
              : session.lastTurnInterrupted
              ? TaskRunState.stopped
              : TaskRunState.done,
          session: thread.id,
          reason: error == null ? null : TaskReason.error,
          detail: error,
        );
      }
    }
  }

  /// The error [session] stopped on, in a line; null for none.
  static String? _error(ChatSession session) {
    for (var i = session.itemCount - 1; i >= 0; i--) {
      switch (session.itemAt(i)) {
        case NoticeItem(kind: NoticeKind.error, :final text):
          final line = text.trim().split('\n').first;
          return line.length > 400 ? '${line.substring(0, 400)}…' : line;
        case UserMessageItem() || AssistantTextItem():
          return null;
        default:
      }
    }
    return null;
  }

  void dispose() => workspace.removeListener(_look);
}

/// A conversation a run is in: where its turns stood as the prompt was
/// sent, and who is told of it.
class _Followed {
  _Followed(this.from, this.report);

  final int from;
  final TaskReport report;
}
