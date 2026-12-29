import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../bots/bot.dart';
import '../bots/bot_group_prompt.dart' show BotGroup;
import '../bots/bot_groups.dart';
import '../bots/bots.dart';
import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../chat/composer/composer_files.dart'
    show codeAppendix, fileReferenceText;
import '../chat/composer/composer_images.dart' show compactImage;
import '../chat/composer/paste_store.dart';
import '../chat/composer/remote_drops.dart';
import '../chat/panels/context_usage_panel.dart' show ContextUsagePanel;
import '../chat/panels/goal_panel.dart' show GoalPanel;
import '../chat/rewind_files_setting.dart';
import '../images/picture_bytes.dart';
import '../customize/customization_store.dart';
import '../customize/customizations.dart';
import '../ide/file_service.dart';
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/kernel_types.dart';
import '../kernel/qoder/qoder_edition.dart';
import '../platform/native_path.dart';
import '../remote/project_host.dart';
import '../remote/ssh_host.dart';
import '../stash/stash_actions.dart' show stashReferenceOf;
import '../stash/stash_note.dart' show StashStatus;
import '../stash/stash_store.dart';
import '../usage/usage_ledger.dart';
import '../usage/usage_record.dart';
import '../schedule/schedule_text.dart';
import '../schedule/scheduled_task.dart';
import '../schedule/task_scheduler.dart';
import '../schedule/task_time.dart';
import '../schedule/tasks_folder.dart';
import '../workspace/agent_work_path.dart';
import '../workspace/session_tools.dart';
import '../workspace/workspace.dart';
import 'chat_codec.dart';
import 'desktop_file_preview_stub.dart'
    if (dart.library.io) 'desktop_file_preview.dart';
import 'desktop_task_output_stub.dart'
    if (dart.library.io) 'desktop_task_output.dart';
import 'interaction_codec.dart';
import 'link_quota.dart';
import 'linked_git_host_stub.dart' if (dart.library.io) 'linked_git_host.dart';
import 'screen_host_service.dart';

/// A project's files, on its host, and how it spells their paths.
typedef ProjectFiles = ({IdeFileService files, p.Context paths});

/// [project]'s files on its host: this machine's, or one over SSH.
ProjectFiles hostFilesOf(Project project) {
  final host = ProjectHost.of(project.path);
  return (files: host.files(host.pathOf(project.path)), paths: host.paths);
}

/// Where the files the phone sends for [project]'s agent go
/// ([LinkMethods.upload]), on its host through [files]: a remote one's
/// drops folder, as files let go on its composer; here, by the long
/// pastes. Its agent reads both without asking (see
/// [ClaudeLaunch.readable]). Null where there is none (the web).
String? phoneUploadsOf(Project project, IdeFileService files) {
  if (ProjectHost.of(project.path) is SshHost) {
    return RemoteDrops.folderOf(files);
  }
  return switch (PasteStore.directory) {
    final pastes? => p.join(pastes, 'phone'),
    null => null,
  };
}

/// [project]'s host connected, if it is one over SSH: as a window opened on
/// it would, one that failed tried again (the phone asking is the user
/// asking). Throws what connecting failed with.
Future<void> reachProjectHost(Project project) async {
  if (ProjectHost.of(project.path) case final SshHost host) {
    try {
      await host.ready;
    } on Object {
      await host.reconnect();
    }
  }
}

/// A paired phone's view of the [Workspace], over its [LinkPeer]: the
/// projects and agents, as the sidebar lists them; the agents it follows,
/// item by item as they change; the projects' files, and Claude Code's
/// customizations; and what it asks (send, stop, answer, …), done as the
/// window would.
class WorkspaceBridge {
  WorkspaceBridge({
    required this.workspace,
    required this.peer,
    required this.device,
    this.branchOf,
    this.sessionBranchOf,
    this.filesOf = hostFilesOf,
    this.reachHost = reachProjectHost,
    this.uploadsOf = phoneUploadsOf,
    this.customizations,
    this.bots,
    this.quota,
    this.screenHost,
    this.schedule,
    this.desktop = false,
    this.throttle = const Duration(milliseconds: 150),
    this.outputEvery = const Duration(milliseconds: 500),
    this.acks = false,
    this.maxInFlight = 2,
  });

  final Workspace workspace;
  final LinkPeer peer;

  /// This desktop, as the phone lists it.
  final DeviceInfo Function() device;

  /// A project's Git branch, if it is a repository and it can be told.
  final String? Function(Project project)? branchOf;

  /// The checkout below a linked desktop conversation, read on the host.
  final String? Function(String folder, String? workPath)? sessionBranchOf;

  /// A project's files: none but the projects listed are given out.
  final ProjectFiles Function(Project project) filesOf;

  /// A project's host connected before its files are asked of it.
  final Future<void> Function(Project project) reachHost;

  /// Where a project's agent finds the phone's files ([phoneUploadsOf]).
  final String? Function(Project project, IdeFileService files) uploadsOf;

  /// [project]'s host reached ([reachHost]); one that cannot be, said to
  /// the phone as such ([LinkErrors.unreachable]), not as files missing.
  Future<void> _reach(Project project) async {
    try {
      await reachHost(project);
    } on Object catch (error) {
      throw LinkRemoteException(LinkErrors.unreachable, '$error');
    }
  }

  /// Claude Code's customizations on this machine; none told without.
  final CustomizationStore? customizations;

  /// The user's bots; none told without.
  final Bots? bots;

  /// The conversations' quota; none told without.
  final LinkQuota? quota;

  /// Remote screen host service; none told without.
  final ScreenHostService? screenHost;

  /// The scheduled tasks; none told without.
  final TaskScheduler? schedule;
  final bool desktop;

  /// How often a phone hears of changes at most: a turn's text streams in
  /// many more times than that.
  final Duration throttle;

  /// How often a watched task's output is looked at.
  final Duration outputEvery;

  /// Whether the phone acknowledges [LinkEvents.session] updates
  /// ([LinkEvents.ack]), letting the desktop cap in-flight updates.
  final bool acks;

  /// Unacknowledged session updates allowed in flight per followed session
  /// when [acks] is enabled.
  final int maxInFlight;

  /// How many agents the phone gets listed, the most recent first.
  static const maxSessions = 300;

  @visibleForTesting
  static int get base64EncodeCount => _base64Cache.encodeCount;

  @visibleForTesting
  static int get isolateOffloadCount => _isolateOffloadCount;

  @visibleForTesting
  static void resetSerializationStatsForTest() {
    _base64Cache.resetForTest();
    _isolateOffloadCount = 0;
  }

  final Map<String, _Follow> _follows = {};

  /// The groups the phone has open, each the last of its messages sent.
  final Map<String, int> _groupsOpen = {};

  /// Task outputs the phone watches, by session and task.
  final Map<String, OutputWatch> _watches = {};
  StreamSubscription<LinkEvent>? _events;
  Timer? _stateTimer;
  Map<String, Object?>? _stateSent;
  bool _stateSending = false;
  bool _stateDirty = false;
  bool _disposed = false;

  /// Starts telling the phone of changes; what it asks goes to [handle].
  void start() {
    workspace.addListener(_stateChanged);
    bots?.addListener(_stateChanged);
    bots?.groups.addListener(_groupsChanged);
    screenHost?.addListener(_stateChanged);
    _events = peer.events.listen(_event);
    unawaited(peer.done.then((_) => dispose()));
  }

  void _event(LinkEvent event) {
    if (_disposed || event.name != LinkEvents.ack) return;
    if (event.data case {'session': final String id, 'seq': final int seq}) {
      _follows[id]?.ack(seq);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    workspace.removeListener(_stateChanged);
    bots?.removeListener(_stateChanged);
    bots?.groups.removeListener(_groupsChanged);
    screenHost?.removeListener(_stateChanged);
    schedule?.removeListener(_schedulesChanged);
    _schedulesTimer?.cancel();
    unawaited(_events?.cancel());
    _events = null;
    _stateTimer?.cancel();
    for (final follow in _follows.values) {
      follow.dispose();
    }
    _follows.clear();
    for (final watch in _watches.values) {
      watch.dispose();
    }
    _watches.clear();
  }

  /// A command task's output as it is now; null when there is none.
  Future<String?> _outputOf(Object? session, Object? task) async {
    final thread = _thread(session);
    final path = _task(thread.session, task)?.outputFile;
    if (path == null) return null;
    try {
      return await _filesOf(thread.project).files.read(path, force: true);
    } on Object {
      return null;
    }
  }

  static String _tail(String text) => text.length <= LinkLimits.output
      ? text
      : text.substring(text.length - LinkLimits.output);

  // --- Ids ------------------------------------------------------------------

  /// Each agent's id for the phones: its session's, else one given here
  /// (a new agent's, until it has one), kept for the run. Those given here
  /// are this run's alone: a phone keeps what it had of the last run's
  /// `new-0`, not to be shown as this one's.
  static final Expando<String> _ids = Expando('link id');
  // Keep access to a requested draft across reconnects. The workspace owns
  // the thread, so the grant goes away with the draft.
  static final Expando<Set<String>> _desktopDrafts = Expando('desktop drafts');
  static int _nextId = 0;
  static final _run = DateTime.now().millisecondsSinceEpoch.toRadixString(36);

  static String idOf(AgentThread thread) =>
      _ids[thread] ??= thread.id ?? 'new-$_run-${_nextId++}';

  /// [thread]'s session's own id, when the phones know it by another
  /// ([idOf]: given before it had a session, and kept for the run). That
  /// is what the agents' tools call it ([SessionTools.idOf]), and so what
  /// a bot writes in a card of its chat: the phone takes either.
  static String? _aliasOf(AgentThread thread) => switch (thread.id) {
    final id? when id != idOf(thread) => id,
    _ => null,
  };

  /// A conversation's id ([SessionTools.idOf]: its session's, kept across
  /// runs) as the phones know it ([idOf]): a new agent's, given here, until
  /// the run ends.
  String _phoneSession(String id) =>
      switch (SessionTools.threadOf(workspace, id)) {
        final thread? => idOf(thread),
        null => id,
      };

  /// The index of [thread]'s user message that [params] names by its
  /// `index` (counted from the phone's first item, as its updates are).
  int _messageAt(AgentThread thread, Map<String, Object?> params) {
    final session = thread.session;
    if (!session.canEditMessages) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'This agent cannot go back',
      );
    }
    final index =
        (_follows[idOf(thread)]?.from ?? 0) + (params['index'] as int? ?? -1);
    if (index < 0 ||
        index >= session.itemCount ||
        session.itemAt(index) is! UserMessageItem) {
      throw const LinkRemoteException(LinkErrors.notFound, 'No message there');
    }
    return index;
  }

  AgentThread _thread(Object? id) {
    if (id is String) {
      for (final thread in workspace.threads) {
        if (idOf(thread) != id) continue;
        if (!desktop) return thread;
        if (thread.archived ||
            !workspace.sidebarProjects.contains(thread.project)) {
          continue;
        }
        final ownDraft =
            thread.untouched &&
            _desktopDrafts[thread]?.contains(peer.remote) == true;
        if (ownDraft || workspace.listsInSidebar(thread)) {
          return thread;
        }
      }
    }
    throw LinkRemoteException(LinkErrors.notFound, 'No agent $id');
  }

  /// The project [id] (its path), one of those the phone is told of: no
  /// other folder of the machine is.
  Project _project(Object? id) {
    if (id is String) {
      for (final project in workspace.sidebarProjects) {
        if (project.path == id) return project;
      }
    }
    throw LinkRemoteException(LinkErrors.notFound, 'No project $id');
  }

  /// Where the files [params] ask for are: a project's, or a bot's (its
  /// folder, where its agent works; any file by its full path).
  Project _filesProject(Map<String, Object?> params) => switch (params['bot']) {
    final Object id => workspace.projectAt(_bot(id).folder),
    _ => _project(params['project']),
  };

  final Map<String, ProjectFiles> _files = {};

  ProjectFiles _filesOf(Project project) =>
      _files[project.path] ??= filesOf(project);

  // --- State ----------------------------------------------------------------

  String? _sessionBranch(Project project, String? workPath) {
    final read = sessionBranchOf;
    if (read == null || project.host != null) return null;
    final folders = workspace.multiRootAt(project.path)?.folders;
    if (folders == null) return read(project.root, workPath);
    final branches = {
      for (final folder in folders) folder: ?read(folder, workPath),
    };
    if (branches.isEmpty) return null;
    final labels = branches.values.toSet();
    return labels.length == 1
        ? labels.first
        : branches.entries
              .map((e) => '${p.basename(e.key)}: ${e.value}')
              .join(', ');
  }

  LinkState state() {
    final projects = workspace.sidebarProjects;
    final listed = projects.toSet();
    final threads = [
      for (final thread in workspace.threads)
        if (!thread.archived &&
            listed.contains(thread.project) &&
            workspace.listsInSidebar(thread))
          thread,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final activity = desktop ? workspace.sidebarProjectActivity() : null;
    final sessions = threads.take(maxSessions);
    final order = <AgentThread, int>{};
    final asides = <AgentThread, ({String parentId, int asideOrder})>{};
    if (desktop) {
      final byProject = <Project, List<AgentThread>>{};
      for (final thread in sessions) {
        if (!thread.pinned && workspace.isManuallyOrdered(thread.project)) {
          (byProject[thread.project] ??= []).add(thread);
        }
      }
      order.addAll({
        for (final (index, thread)
            in workspace
                .inPinnedOrder(sessions.where((thread) => thread.pinned))
                .indexed)
          thread: index,
        for (final entry in byProject.entries)
          for (final (index, thread)
              in workspace.inProjectOrder(entry.key, entry.value).indexed)
            thread: index,
      });
      final listed = sessions.toSet();
      for (final MapEntry(key: parent, value: children)
          in workspace.asidesByParent.entries) {
        if (!listed.contains(parent)) continue;
        final parentId = idOf(parent);
        var asideOrder = 0;
        for (final child in children) {
          if (!listed.contains(child) || identical(child, parent)) continue;
          asides[child] = (parentId: parentId, asideOrder: asideOrder++);
        }
      }
    }
    final l10n = workspace.l10n();
    return LinkState(
      device: device(),
      projects: [
        for (final project in projects)
          ProjectInfo(
            id: project.path,
            name: project.name,
            path: project.root,
            branch: branchOf?.call(project),
            icon: workspace.iconOf(project)?.toJson(),
            pinned: workspace.isPinnedProject(project),
            lastActivity: activity?[project],
          ),
      ],
      sessions: [
        for (final thread in sessions)
          SessionSummary(
            id: idOf(thread),
            sidebarOrder: order[thread],
            parentId: asides[thread]?.parentId,
            asideOrder: asides[thread]?.asideOrder,
            alias: _aliasOf(thread),
            project: thread.project.path,
            title: thread.localizedTitle(l10n),
            updatedAt: thread.updatedAt,
            status: switch (thread.shownStatus) {
              ThreadStatus.needsInput => LinkSessionStatus.needsInput,
              ThreadStatus.running => LinkSessionStatus.running,
              ThreadStatus.unread ||
              ThreadStatus.idle => LinkSessionStatus.idle,
            },
            unread: thread.status == ThreadStatus.unread,
            pinned: thread.pinned,
            model: thread.isOpen
                ? thread.session.selected(KernelChoiceKind.model)
                : null,
            mode: thread.isOpen
                ? thread.session.selected(KernelChoiceKind.mode)
                : null,
            permission: thread.isOpen
                ? thread.session.selected(KernelChoiceKind.permission)
                : null,
          ),
      ],
      bots: [
        if (bots case final bots?)
          for (final bot in bots.bots) _linkBot(bots, bot),
      ],
      groups: [
        if (bots?.groups case final groups?)
          for (final group in groups.groups) _linkGroup(groups, group),
      ],
      screen: screenHost?.capability(),
    );
  }

  LinkGroup _linkGroup(BotGroups groups, BotGroup group) {
    final last = groups.messages(group.id).lastOrNull;
    return LinkGroup(
      id: group.id,
      name: group.name,
      members: group.members,
      typing: groups.typing(group.id),
      unread: groups.unread(group.id),
      last: last,
      updatedAt: last?.at ?? group.created,
      holder: groups.relay(group.id).holder,
      passesLeft: groups.relay(group.id).left,
      passes: group.passes,
      rules: group.rules,
      gap: group.gap,
    );
  }

  /// The groups changed: what came of those open sent, read as it comes;
  /// the state told.
  void _groupsChanged() {
    if (_disposed) return;
    final groups = bots?.groups;
    if (groups != null) {
      for (final MapEntry(key: id, value: sent) in [..._groupsOpen.entries]) {
        final fresh = [
          for (final message in groups.messages(id))
            if (message.seq > sent) message,
        ];
        if (fresh.isEmpty) continue;
        _groupsOpen[id] = fresh.last.seq;
        groups.seen(id);
        peer.emit(LinkEvents.group, {
          'group': id,
          'messages': [for (final message in fresh) message.toJson()],
        });
      }
    }
    _stateChanged();
  }

  BotGroups _groups() => _bots().groups;

  BotGroup _group(Object? id) =>
      switch (id) {
        final String id => _groups().byId(id),
        _ => null,
      } ??
      (throw LinkRemoteException(LinkErrors.notFound, 'No group $id'));

  /// [group]'s messages, [count] at most, before the [before]th if given.
  Map<String, Object?> _groupPage(
    BotGroup group, {
    int? before,
    int count = 50,
  }) {
    final all = [
      for (final message in _groups().messages(group.id))
        if (before == null || message.seq < before) message,
    ];
    final from = all.length > count ? all.length - count : 0;
    return {
      'messages': [for (final message in all.skip(from)) message.toJson()],
      'more': from > 0,
    };
  }

  LinkBot _linkBot(Bots bots, Bot bot) {
    final thread = bots.threadOf(bot);
    final session = thread == null ? null : idOf(thread);
    // Read as it comes, while the phone follows it.
    if (session != null && _follows.containsKey(session)) bots.seen(bot);
    return LinkBot(
      id: bot.id,
      name: bot.name,
      avatar: bot.avatar,
      gender: bot.gender,
      signature: bot.signature,
      identity: bot.identity,
      style: bot.style,
      abilities: bot.abilities,
      proactive: bot.proactive,
      model: bots.modelOf(bot),
      assistant: bot.assistant,
      chatOnly: bot.chatOnly,
      writesFirst: bot.writesFirst,
      session: session,
      status: bots.typing(bot) ? BotStatus.typing : BotStatus.idle,
      unread: bots.unread(bot),
      last: bots.lastLine(bot),
      // Its chat's, not its groups'.
      updatedAt: bots.chattedAt(bot),
      notices: bots.notices(bot),
    );
  }

  Bots _bots() =>
      bots ??
      (throw const LinkRemoteException(LinkErrors.unsupported, 'No bots'));

  Bot _bot(Object? id) =>
      switch (id) {
        final String id => _bots().byId(id),
        _ => null,
      } ??
      (throw LinkRemoteException(LinkErrors.notFound, 'No bot $id'));

  void _stateChanged() {
    if (_disposed) return;
    _refollow();
    if (_stateSending) {
      _stateDirty = true;
      return;
    }
    if (_stateTimer != null) return;
    _stateTimer = Timer(throttle, _sendState);
  }

  void _sendState() {
    _stateTimer = null;
    if (_disposed || _stateSending) return;
    final json = state().toJson();
    if (_stateSent != null && _jsonEquals(json, _stateSent)) return;
    _stateSent = json;
    _stateSending = true;
    _stateDirty = false;
    unawaited(
      peer.emit(LinkEvents.state, json).whenComplete(() {
        _stateSending = false;
        if (_stateDirty && !_disposed) {
          _stateDirty = false;
          _stateChanged();
        }
      }),
    );
  }

  /// Follows anew the agents whose conversation was opened again (see
  /// [Workspace.reload]): the phone sent all of it, as when it opened it.
  void _refollow() {
    for (final MapEntry(key: id, value: follow) in [..._follows.entries]) {
      final AgentThread thread;
      try {
        thread = _thread(id);
      } on LinkRemoteException {
        if (desktop) _follows.remove(id)?.dispose();
        continue;
      }
      if (!thread.isOpen || identical(thread.session, follow.session)) {
        continue;
      }
      follow.dispose();
      final fresh = _follows[id] = follow.over(thread.session);
      peer.emit(LinkEvents.session, fresh.start());
    }
  }

  // --- Requests -------------------------------------------------------------

  /// The phones' messages taken, by phone and message id, with what they
  /// were answered: for the last [_takenKept], whatever the connection.
  static final Map<String, Future<Object?>> _taken = {};
  static const _takenKept = 200;

  /// Where the user writes to [thread] from, as its agent is told: the
  /// phone; for a bot, nothing (its prompt has it so already).
  UserPlace? _from(AgentThread thread) => desktop
      ? UserPlace.computer
      : bots?.botAt(thread.project.path) == null
      ? UserPlace.phone
      : null;

  /// Sends [params]' message ([LinkMethods.send]).
  Future<Object?> _send(Map<String, Object?> params) async {
    final text = (params['text'] as String? ?? '').trim();
    final pictures = _images(
      params['images'],
      numbered: desktop && params['imageRefs'] is List,
    );
    if (text.isEmpty && pictures.isEmpty) return null;
    final images = await Future.wait(pictures.map(compactImage));
    final AgentThread thread;
    var notes = const <String>[];
    if (params['bot'] case final Object id) {
      // Its conversation, whichever it is now: the last run's, once
      // listed, not another started.
      if (workspace.loading) await workspace.loaded;
      final bot = _bot(id);
      thread = _bots().threadFor(bot);
      // What the user might say next, as the phone's switch has it.
      notes = _bots().suggestionNotes(bot, wanted: params['suggest'] == true);
    } else if (params['session'] case final Object id) {
      thread = _thread(id);
    } else if (params['project'] case final String path) {
      thread = workspace.startAgent(_project(path));
    } else {
      throw const LinkRemoteException(
        LinkErrors.notFound,
        'No agent nor project',
      );
    }
    final session = thread.session;
    if (desktop && images.isNotEmpty && !session.acceptsImages) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'The agent does not accept images',
      );
    }
    if (!session.canSend) {
      throw const LinkRemoteException('busy', 'The agent is at work');
    }
    final turnId = session.send(
      _message(thread, params, images),
      now: params['now'] == true,
      from: _from(thread),
      notes: notes,
      fromUser: true,
      suggestReplies: switch (params['suggest']) {
        final bool wanted when desktop => wanted,
        _ => null,
      },
    );
    return {'session': idOf(thread), 'turn': ?turnId};
  }

  // --- The scheduled tasks ----------------------------------------------------

  Timer? _schedulesTimer;
  String? _schedulesSent;

  TaskScheduler _schedules() =>
      schedule ??
      (throw const LinkRemoteException(
        LinkErrors.unsupported,
        'No scheduled tasks here',
      ));

  (TaskScheduler, ScheduledTask) _scheduleToChange(
    Map<String, Object?> params,
  ) {
    final tasks = _schedules();
    if (!tasks.leading) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'Another BaoCode runs them',
      );
    }
    final id = params['schedule'];
    final task = id is String ? tasks[id] : null;
    if (task == null) {
      throw LinkRemoteException(LinkErrors.notFound, 'No schedule $id');
    }
    return (tasks, task);
  }

  void _schedulesChanged() {
    if (_disposed || (_schedulesTimer?.isActive ?? false)) return;
    _schedulesTimer = Timer(throttle, () {
      final tasks = schedule;
      if (_disposed || tasks == null) return;
      final json = _schedulesJson(tasks);
      final text = jsonEncode(json);
      if (text == _schedulesSent) return;
      _schedulesSent = text;
      unawaited(peer.emit(LinkEvents.schedules, json));
    });
  }

  Map<String, Object?> _schedulesJson(TaskScheduler tasks) => {
    'schedules': [for (final task in tasks.tasks) _linkSchedule(task).toJson()],
    if (!tasks.leading) 'elsewhere': true,
  };

  LinkSchedule _linkSchedule(ScheduledTask task) {
    final l10n = workspace.l10n();
    String? listed(String? session) =>
        switch (workspace.threadOfSession(session)) {
          final thread? => idOf(thread),
          null => null,
        };
    return LinkSchedule(
      id: task.id,
      name: task.name,
      prompt: task.prompt,
      enabled: task.enabled,
      cron: switch (task.time) {
        CronAt(:final source) => source,
        OnceAt() => null,
      },
      once: switch (task.time) {
        OnceAt(:final at) => at,
        CronAt() => null,
      },
      next: task.nextAt,
      project: task.project,
      projectName: TasksFolder.nameOf(workspace.projectAt(task.project), l10n),
      session: listed(task.session) ?? task.session,
      worktree: task.worktree,
      runs: [
        for (final run in task.runs.take(maxScheduleRuns))
          LinkScheduleRun(
            id: run.id,
            at: run.planned,
            state: run.state.name,
            session: listed(run.session),
            why: run.why(l10n),
          ),
      ],
    );
  }

  /// How many of a task's runs a phone is told of.
  static const maxScheduleRuns = 20;

  Future<Object?> handle(String method, Map<String, Object?> params) async {
    switch (method) {
      case LinkMethods.state:
        final json = state().toJson();
        _stateSent = json;
        return json;
      case LinkMethods.open:
        final thread = _thread(params['session']);
        final id = idOf(thread);
        if (bots?.botAt(thread.project.path) case final bot?) {
          bots!.seen(bot);
        }
        _follows.remove(id)?.dispose();
        final follow = _follows[id] = _Follow(
          id: id,
          session: thread.session,
          peer: peer,
          throttle: throttle,
          window: params['window'] as int?,
          pathOf: (full) => _phonePath(thread.project, full),
          sessionOf: _phoneSession,
          quota: quota,
          acks: acks,
          maxInFlight: maxInFlight,
          desktop: desktop,
          branchOf:
              desktop && sessionBranchOf != null && thread.project.host == null
              ? (workPath) => _sessionBranch(thread.project, workPath)
              : null,
        );
        return follow.startAsync(
          have: [
            for (final digest in (params['have'] as List?) ?? const [])
              if (digest is String) digest,
          ],
        );
      case LinkMethods.earlier:
        final follow = _follows[params['session']];
        if (follow == null) {
          throw LinkRemoteException(
            LinkErrors.notFound,
            'No agent ${params['session']} followed',
          );
        }
        return follow.earlier(params['count'] as int? ?? 50);
      case LinkMethods.quota:
        final thread = _thread(params['session']);
        if (desktop && params['models'] == true) {
          await quota?.refreshQoderModels(thread.session);
        } else {
          await quota?.refresh(thread.session, includeQoder: desktop);
        }
        return null;
      case LinkMethods.close:
        if (params['session'] case final String id) {
          _follows.remove(id)?.dispose();
        }
        return null;
      case LinkMethods.markSeen when desktop:
        final thread = _thread(params['session']);
        final follow = _follows[idOf(thread)];
        if (params['readToken'] case final String token
            when follow != null &&
                token == follow.readToken &&
                identical(follow.session, thread.session)) {
          workspace.markThreadSeen(thread);
        }
        return null;
      case LinkMethods.send:
        // Sent again (its answer lost on the way, the connection dropped):
        // answered as it was, not taken twice.
        final key = switch (params['id']) {
          final String id => '${peer.remote}/$id',
          _ => null,
        };
        if (key == null) return _send(params);
        if (_taken[key] case final taken?) return taken;
        final taking = _taken[key] = _send(params);
        if (_taken.length > _takenKept) _taken.remove(_taken.keys.first);
        try {
          return await taking;
        } on Object {
          // Not taken (the agent busy…): it may be sent again.
          _taken.remove(key);
          rethrow;
        }
      case LinkMethods.edit:
        final thread = _thread(params['session']);
        final index = _messageAt(thread, params);
        final images = await Future.wait(
          _images(
            params['images'],
            numbered: desktop && params['imageRefs'] is List,
          ).map(compactImage),
        );
        final message = _message(thread, params, images);
        if (message.isEmpty) return null;
        thread.session.editMessage(
          index,
          message,
          from: _from(thread),
          revertFiles: params['revertFiles'] == true,
        );
        return null;
      case LinkMethods.rewindPlan:
        final thread = _thread(params['session']);
        final index = _messageAt(thread, params);
        final files = await thread.session.rewindPlanAt(index);
        return {
          'files': [
            for (final file in files)
              {'name': file.name, 'outcome': file.outcome.name},
          ],
          'setting': RewindFilesSetting.current().name,
        };
      case LinkMethods.stop:
        _thread(params['session']).session.stop();
        return null;
      case LinkMethods.chatMentions when desktop:
        final from = _thread(params['session']);
        final l10n = workspace.l10n();
        return {
          'sessions': [
            for (final group in workspace.mentionable(from))
              for (final thread in group.threads)
                {
                  'id': thread.id!,
                  'title': thread.localizedTitle(l10n),
                  'project': group.project.name,
                },
          ],
          'stashes': [
            if (StashStore.current case final store?)
              for (final note in store.notes)
                if (!note.isBlank && note.status != StashStatus.done)
                  {'id': note.id, 'title': note.displayTitle},
          ],
        };
      case LinkMethods.chatCommand when desktop:
        final session = _thread(params['session']).session;
        final command = params['command'];
        if (!session.canSend ||
            !session.commands.any((c) => c.name == command)) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'Command unavailable',
          );
        }
        switch (command) {
          case 'goal':
            if (params['condition'] case final String condition
                when condition.trim().isNotEmpty &&
                    condition.length <= GoalPanel.maxLength) {
              session.setGoal(condition);
            } else if (!params.containsKey('condition') &&
                session.goal != null) {
              session.clearGoal();
            } else {
              throw const LinkRemoteException('bad', 'Invalid goal');
            }
          case 'compact':
            session.send(
              const ComposerMessage(text: '/compact'),
              fromUser: true,
            );
          default:
            throw const LinkRemoteException(
              LinkErrors.unsupported,
              'Unknown command',
            );
        }
        return null;
      case LinkMethods.editQueued when desktop:
        final thread = _thread(params['session']);
        if (params case {'id': final String id, 'text': final String text}
            when text.trim().isNotEmpty) {
          final replaced = await thread.session.replaceQueuedText(
            id,
            text.trim(),
            from: _from(thread),
          );
          if (replaced) return null;
        }
        throw const LinkRemoteException(
          LinkErrors.notFound,
          'No longer queued',
        );
      case LinkMethods.cancelQueued:
        final session = _thread(params['session']).session;
        final id = params['id'];
        if (id is! String) {
          throw const LinkRemoteException('bad', 'No queued message id');
        }
        return {'cancelled': await session.cancelQueued(id)};
      case LinkMethods.sendQueuedNow:
        final session = _thread(params['session']).session;
        final id = params['id'];
        if (id is! String) {
          throw const LinkRemoteException('bad', 'No queued message id');
        }
        session.sendQueuedNow(id);
        return null;
      case LinkMethods.moveQueued:
        final session = _thread(params['session']).session;
        final id = params['id'];
        final index = params['index'];
        if (id is! String || index is! int) {
          throw const LinkRemoteException('bad', 'Bad queued move');
        }
        session.moveQueued(id, index);
        return null;
      case LinkMethods.setQueuedHeld:
        final session = _thread(params['session']).session;
        final id = params['id'];
        final held = params['held'];
        if (id is! String || held is! bool) {
          throw const LinkRemoteException('bad', 'Bad queued hold');
        }
        return {'changed': await session.setQueuedHeld(id, held: held)};
      case LinkMethods.answer:
        final session = _thread(params['session']).session;
        final pending = session.pendingInteraction;
        if (pending == null || pending.id != params['request']) {
          throw const LinkRemoteException(
            LinkErrors.notFound,
            'Nothing is asked',
          );
        }
        final answer = InteractionCodec.decodeAnswer(params['answer']);
        switch ((pending, answer)) {
          case (QuestionRequest(:final questions), final QuestionAnswer answer)
              when !desktop ||
                  answer.skipped ||
                  answer.picks.length == questions.length:
            session.answer(answer);
          // Always allowed only where the agent offers it, as its card does.
          case (
                ApprovalRequest(:final alwaysAllowLabel),
                final ApprovalAnswer answer,
              )
              when !desktop ||
                  answer.decision != ApprovalDecision.allowAlways ||
                  alwaysAllowLabel != null:
            session.answer(answer);
          default:
            throw const LinkRemoteException(
              'bad',
              'Not an answer to this request',
            );
        }
        return null;
      case LinkMethods.startPlan:
        final session = _thread(params['session']).session;
        if (session.awaitingPlan == null) {
          throw const LinkRemoteException(
            LinkErrors.notFound,
            'No plan awaits',
          );
        }
        if (!session.canStartPlan) {
          throw const LinkRemoteException('busy', 'The agent is at work');
        }
        session.startPlan(workspace.l10n().planStartMessage);
        return null;
      case LinkMethods.choose:
        final thread = _thread(params['session']);
        final kind = params['kind'] as String? ?? '';
        final option = params['option'] as String? ?? '';
        final bot = bots?.botAt(thread.project.path);
        // A bot's agent asks nothing and works as one: only its model,
        // and how it thinks, are the user's to pick.
        if (bot != null && (kind == 'mode' || kind == 'permission')) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'A bot works as it does',
          );
        }
        final session = thread.session;
        if (desktop &&
            (kind == 'effort' || kind == 'context') &&
            (params['model'] is! String ||
                params['model'] != session.models?.selected.id)) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'The selected model has changed',
          );
        }
        if (!_choose(session, kind, option) && desktop) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'This option is no longer available',
          );
        }
        if (bot != null && kind == 'model') {
          if (thread.session.models?.selected.id case final model?) {
            bots!.setModel(bot, model);
          }
        }
        return null;
      case LinkMethods.rename:
        workspace.rename(
          _thread(params['session']),
          params['title'] as String? ?? '',
        );
        return null;
      case LinkMethods.pin:
        workspace.setPinned(
          _thread(params['session']),
          params['pinned'] == true,
        );
        return null;
      case LinkMethods.pinProject:
        workspace.setPinnedProject(
          _project(params['project']),
          params['pinned'] == true,
        );
        return null;
      case LinkMethods.archive:
        workspace.setArchived(_thread(params['session']), true);
        return null;
      case LinkMethods.delete:
        workspace.delete(_thread(params['session']));
        return null;
      case LinkMethods.hideProject:
        workspace.hideProject(_project(params['project']));
        return null;
      case LinkMethods.keep:
        final session = _thread(params['session']).session;
        switch (_paths(params, session)) {
          case null:
            session.keepAllChanges();
          case final paths:
            session.keepChanges([
              for (final change in session.fileChanges)
                if (paths.contains(change.path)) change,
            ]);
        }
        return null;
      case LinkMethods.undo:
        final session = _thread(params['session']).session;
        switch (_paths(params, session)) {
          case null:
            session.undoAllChanges?.call();
          case final paths:
            session.undoChanges?.call([
              for (final change in session.fileChanges)
                if (paths.contains(change.path)) change,
            ]);
        }
        return null;
      case LinkMethods.stopTask:
        final session = _thread(params['session']).session;
        if (params['agent'] case final String agent) {
          session.stopOf(agent)?.call();
          return null;
        }
        final task = _task(session, params['task']);
        if (task != null && session.canStopTask(task)) session.stopTask(task);
        return null;
      case LinkMethods.output:
        final text = await _outputOf(params['session'], params['task']);
        return {'text': _tail(text ?? '')};
      case LinkMethods.watchOutput:
        final session = params['session'];
        final task = params['task'];
        if (session is! String || task is! String) {
          throw const LinkRemoteException('bad', 'No session or task');
        }
        final key = '$session\n$task';
        _watches.remove(key)?.dispose();
        final text = await _outputOf(session, task) ?? '';
        if (_disposed) return {'text': '', 'offset': 0};
        _watches[key] = OutputWatch(
          session: session,
          task: task,
          text: text,
          read: () => _outputOf(session, task),
          emit: (output) => peer.emit(LinkEvents.output, output.toJson()),
          every: outputEvery,
        );
        return {'text': _tail(text), 'offset': text.length};
      case LinkMethods.unwatchOutput:
        _watches.remove('${params['session']}\n${params['task']}')?.dispose();
        return null;
      case LinkMethods.files:
        return _listFiles(_project(params['project']));
      case LinkMethods.folder:
        return _listFolder(
          _project(params['project']),
          params['path'] as String? ?? '',
        );
      case LinkMethods.filePreview when desktop:
        return _filePreview(params);
      case LinkMethods.sessionUsage ||
              LinkMethods.gitStatus ||
              LinkMethods.gitDiff ||
              LinkMethods.desktopTaskOutput
          when desktop:
        return _desktopSidePanel(method, params);
      case LinkMethods.read:
        return _readFile(
          _filesProject(params),
          params['path'] as String? ?? '',
        );
      case LinkMethods.image:
        return _readImage(
          _filesProject(params),
          params['path'] as String? ?? '',
          stamp: params['stamp'] as String?,
        );
      case LinkMethods.download:
        return _download(
          _filesProject(params),
          params['path'] as String? ?? '',
          pieces: params['pieces'] == true,
        );
      case LinkMethods.upload:
        return _upload(_filesProject(params), params);
      case LinkMethods.uploadPieces:
        return _uploadPieces(_filesProject(params), params);
      case LinkMethods.extensions:
        return {
          'items': [for (final item in await _extensions()) item.toJson()],
        };
      case LinkMethods.draft:
        final draft = workspace.startAgent(_project(params['project']));
        if (desktop) {
          (_desktopDrafts[draft] ??= {}).add(peer.remote);
        }
        return {'session': idOf(draft)};
      case LinkMethods.schedules:
        final tasks = _schedules();
        // Told of each change from now on, once.
        tasks
          ..removeListener(_schedulesChanged)
          ..addListener(_schedulesChanged);
        final json = _schedulesJson(tasks);
        _schedulesSent = jsonEncode(json);
        return json;
      case LinkMethods.setSchedule:
        final (tasks, task) = _scheduleToChange(params);
        tasks.setEnabled(task.id, params['enabled'] == true);
        return _linkSchedule(tasks[task.id] ?? task).toJson();
      case LinkMethods.runSchedule:
        final (tasks, task) = _scheduleToChange(params);
        if (task.activeRun != null) {
          throw const LinkRemoteException(LinkErrors.busy, 'It is running');
        }
        await tasks.runNow(task.id);
        return null;
      case LinkMethods.deleteSchedule:
        final (tasks, task) = _scheduleToChange(params);
        tasks.remove(task.id);
        return null;
      case LinkMethods.saveBot:
        final bots = _bots();
        final saved = bots.save(
          id: params['bot'] as String?,
          name: params['name'] as String? ?? '',
          avatar: params['avatar'] as String?,
          gender: params['gender'] as String? ?? '',
          signature: params['signature'] as String? ?? '',
          identity: params['identity'] as String? ?? '',
          style: params['style'] as String? ?? '',
          abilities: {
            for (final name in (params['abilities'] as List?) ?? const [])
              ?BotAbility.values.asNameMap()[name],
          },
          proactive: switch (params['proactive']) {
            final Map<String, Object?> json => BotProactive.fromJson(json),
            _ => const BotProactive(),
          },
          avatarImage: _avatarImage(params['avatarImage']),
          // Not said (a phone from before): as it was.
          chatOnly: params['chatOnly'] as bool?,
          writesFirst: params['writesFirst'] as bool?,
        );
        return {'bot': _linkBot(bots, saved).toJson()};
      case LinkMethods.botAvatar:
        final image = _bots().avatarImage(_bot(params['bot']));
        if (image == null) {
          throw const LinkRemoteException(LinkErrors.notFound, 'No picture');
        }
        return {
          'type': image.type,
          'data': await _base64Cache.encodeAsync(image.bytes),
        };
      case LinkMethods.deleteBot:
        final bot = _bot(params['bot']);
        if (bot.assistant) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'The assistant stays',
          );
        }
        _bots().delete(bot.id);
        return null;
      case LinkMethods.clearBotChat:
        _bots().clearChat(_bot(params['bot']));
        return null;
      case LinkMethods.botMemory:
        final bot = _bot(params['bot']);
        return {'text': _bots().memory(bot), 'self': _bots().selfNotes(bot)};
      case LinkMethods.setBotMemory:
        _bots().setMemory(_bot(params['bot']), params['text'] as String? ?? '');
        return null;
      case LinkMethods.setBotSelf:
        _bots().setSelfNotes(
          _bot(params['bot']),
          params['text'] as String? ?? '',
          restart: true,
        );
        return null;
      case LinkMethods.saveGroup:
        final group = _groups().save(
          id: params['group'] as String?,
          name: params['name'] as String? ?? '',
          members: [
            for (final member in (params['members'] as List?) ?? const [])
              if (member is String) member,
          ],
          passes: (params['passes'] as num?)?.toInt(),
          rules: params['rules'] as String?,
          gap: (params['gap'] as num?)?.toInt(),
        );
        return {'group': _linkGroup(_groups(), group).toJson()};
      case LinkMethods.deleteGroup:
        _groups().delete(_group(params['group']).id);
        _groupsOpen.remove(params['group']);
        return null;
      case LinkMethods.openGroup:
        final group = _group(params['group']);
        _groupsOpen[group.id] =
            _groups().messages(group.id).lastOrNull?.seq ?? 0;
        _groups().seen(group.id);
        return _groupPage(group, count: params['count'] as int? ?? 50);
      case LinkMethods.earlierGroup:
        return _groupPage(
          _group(params['group']),
          before: params['before'] as int?,
          count: params['count'] as int? ?? 50,
        );
      case LinkMethods.closeGroup:
        _groupsOpen.remove(params['group']);
        return null;
      case LinkMethods.sendGroup:
        final group = _group(params['group']);
        final text = (params['text'] as String? ?? '').trim();
        final images = _images(params['images']);
        if (text.isEmpty && images.isEmpty) return null;
        final key = switch (params['id']) {
          final String id => '${peer.remote}/group/$id',
          _ => null,
        };
        if (key != null) {
          if (_taken[key] case final taken?) return taken;
        }
        // Kept before its pictures are made smaller: one sent again
        // meanwhile is answered as it, not taken twice.
        final answer = () async {
          final compacted = await Future.wait(images.map(compactImage));
          return <String, Object?>{
            'seq': _groups().send(
              group.id,
              text: text,
              images: compacted,
              ref: (params['ref'] as num?)?.toInt(),
            ),
          };
        }();
        if (key == null) return answer;
        _taken[key] = answer;
        if (_taken.length > _takenKept) _taken.remove(_taken.keys.first);
        try {
          return await answer;
        } on Object {
          // Not taken: it may be sent again.
          _taken.remove(key);
          rethrow;
        }
      case LinkMethods.groupImage:
        final image = _groups().image(
          _group(params['group']).id,
          params['image'] as String? ?? '',
        );
        if (image == null) {
          throw LinkRemoteException(
            LinkErrors.notFound,
            'No picture ${params['image']}',
          );
        }
        return {
          'type': image.type,
          'data': await _base64Cache.encodeAsync(image.bytes),
        };
      case LinkMethods.setMe:
        String text(String key) => switch (params[key]) {
          final String value => value.trim(),
          _ => '',
        };
        _bots().setMe(
          BotUser(
            name: text('name'),
            gender: text('gender'),
            signature: text('signature'),
          ),
          _avatarImage(params['picture']),
        );
        return null;
      case LinkMethods.icon:
        final id = params['id'];
        final image = id is String ? workspace.icons[id] : null;
        if (image == null) {
          throw LinkRemoteException(LinkErrors.notFound, 'No icon $id');
        }
        return {
          'kind': image.kind.name,
          'data': await _base64Cache.encodeAsync(image.bytes),
        };
      case LinkMethods.screenStatus:
        final host = screenHost;
        if (host == null) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'Remote screen is not supported',
          );
        }
        return host.getStatus();
      case LinkMethods.screenClipboardRead:
        final host = screenHost;
        if (host == null) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'Remote screen is not supported',
          );
        }
        return {'text': await host.readClipboard()};
      case LinkMethods.screenClipboardWrite:
        final host = screenHost;
        if (host == null) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'Remote screen is not supported',
          );
        }
        final text = params['text'] as String? ?? '';
        final ok = await host.writeClipboard(
          text,
          paste: params['paste'] == true,
        );
        return {'ok': ok};
      case LinkMethods.screenListModes:
        final host = screenHost;
        if (host == null) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'Remote screen is not supported',
          );
        }
        final displayId = (params['displayId'] as num?)?.toInt();
        return host.listDisplayModes(displayId: displayId);
      case LinkMethods.screenSetResolution:
        final host = screenHost;
        if (host == null) {
          throw const LinkRemoteException(
            LinkErrors.unsupported,
            'Remote screen is not supported',
          );
        }
        final displayId = (params['displayId'] as num?)?.toInt();
        final width = (params['width'] as num?)?.toInt() ?? 0;
        final height = (params['height'] as num?)?.toInt() ?? 0;
        return host.setDisplayResolution(
          displayId: displayId,
          width: width,
          height: height,
        );
    }
    throw LinkRemoteException('unknown', 'No such request: $method');
  }

  static KernelTask? _task(ChatSession session, Object? id) {
    for (final task in session.terminalTasks) {
      if (task.id == id) return task;
    }
    for (final task in session.tasks ?? const <KernelTask>[]) {
      if (task.id == id) return task;
    }
    return null;
  }

  /// What the client sent ([LinkMethods.send], [LinkMethods.edit]) as the
  /// composer would send it to [thread]: its files named by their paths as
  /// the agent finds them, its pictures numbered on from the
  /// conversation's and named in the text.
  ComposerMessage _message(
    AgentThread thread,
    Map<String, Object?> params,
    List<ImageAttachment> images,
  ) {
    // The host owns the final numbers: another client may have sent a
    // picture while this draft was open. Resolve offsets before rewriting
    // file mentions, since that can change the text's length.
    var next = thread.session.lastImageNumber + 1;
    final numbered = [for (final image in images) image.withNumber(next++)];
    var text = _placeImages(
      params['text'] as String? ?? '',
      desktop ? params['imageRefs'] : null,
      images,
      numbered,
    );
    final named = [
      for (final mention in (params['mentions'] as List?) ?? const [])
        if (mention is String && mention.isNotEmpty) mention,
    ];
    // A workspace's files named from its folders' names: by their
    // paths, as its agent finds them.
    final mentions = <String>[];
    final multiRoot = _rootsOf(thread.project).first.$1.isNotEmpty;
    for (final mention in named) {
      final full = _fullPath(thread.project, mention);
      if (full == null || !multiRoot) {
        mentions.add(mention);
        continue;
      }
      text = text.replaceAll(
        fileReferenceText(mention),
        fileReferenceText(full),
      );
      mentions.add(full);
    }
    // Resolve only explicit picks, on this machine. Neither a typed marker
    // nor a same-numbered stash on the connecting computer supplies a body.
    if (params['stashes'] case final List<Object?> ids when desktop) {
      final store = StashStore.current;
      final selected = ids.toSet();
      final notes = [
        for (final id in selected)
          if (id is int && text.contains('[Stash #$id]'))
            if (store?.byId(id) case final note?
                when note.id == id &&
                    !note.isBlank &&
                    note.status != StashStatus.done)
              stashReferenceOf(store!, note),
      ];
      if (notes.length != selected.length) {
        throw const LinkRemoteException(
          LinkErrors.notFound,
          'Stash no longer available',
        );
      }
      text += codeAppendix(notes);
    }
    return ComposerMessage(text: text, mentions: mentions, images: numbered);
  }

  static String _placeImages(
    String text,
    Object? refs,
    List<ImageAttachment> draft,
    List<ImageAttachment> numbered,
  ) {
    final numberOf = {
      for (var i = 0; i < draft.length; i++)
        ?draft[i].number: numbered[i].number!,
    };
    final used = <int>{};
    final out = StringBuffer();
    var start = 0;
    if (refs is List) {
      for (final ref in refs) {
        if (ref case [final int offset, final int number]
            when offset >= start && offset <= text.length) {
          if (numberOf[number] case final numbered?) {
            out
              ..write(text.substring(start, offset))
              ..write(imageReference(numbered));
            used.add(numbered);
            start = offset;
          }
        }
      }
    }
    out.write(text.substring(start));
    // Older clients only send attachments. Keep their references at the end.
    final trailing = [
      for (final image in numbered)
        if (!used.contains(image.number)) imageReference(image.number!),
    ];
    final placed = out.toString().trim();
    return [
      if (placed.isNotEmpty) placed,
      if (trailing.isNotEmpty) trailing.join(' '),
    ].join('\n');
  }

  /// A picture of [project] the phone shows, as a reply names it. When the
  /// phone sends its cached [stamp] and the file has not changed, responds
  /// with `{'unchanged': true, 'stamp': ...}` instead of re-sending bytes.
  Future<Map<String, Object?>> _readImage(
    Project project,
    String path, {
    String? stamp,
  }) async {
    await _reach(project);
    final (:files, :paths) = _filesOf(project);
    final candidates = [
      ..._candidates(project, path),
      // A workspace's own folder too, not one of its roots: a picture an
      // agent working there made (a screenshot) and showed, named by the
      // phone from the project's path, as it names any file under that.
      if (workspace.workspaceAt(project.path) != null &&
          !paths.isAbsolute(path) &&
          path.isNotEmpty)
        if (paths.normalize(paths.join(project.root, path)) case final full
            when paths.isWithin(project.root, full))
          full,
    ];
    final type = switch (paths.extension(path).toLowerCase()) {
      '.png' => 'image/png',
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      _ => null,
    };
    if (type == null) {
      throw LinkRemoteException('bad', 'Not a picture: $path');
    }
    final local = isLocalFileService(files);
    for (final full in candidates) {
      String? currentStamp;
      if (local) {
        if (await fileStamp(full) case (final int modified, final int size)) {
          currentStamp = 'stat:$modified:$size';
          if (stamp != null && stamp == currentStamp) {
            return {'unchanged': true, 'stamp': currentStamp};
          }
        }
      }
      final Uint8List bytes;
      try {
        bytes = await readBytesThrough(files, full);
      } on Object {
        continue; // Not there: the next place it may be.
      }
      if (bytes.length > LinkLimits.image) {
        return {'tooLarge': true, 'size': bytes.length};
      }
      currentStamp ??= 'sha256:${sha256.convert(bytes)}';
      if (stamp != null && stamp == currentStamp) {
        return {'unchanged': true, 'stamp': currentStamp};
      }
      return {
        'type': type,
        'data': await _encodeBytesAsync(bytes),
        'stamp': currentStamp,
      };
    }
    throw LinkRemoteException(LinkErrors.notFound, 'No file $path');
  }

  /// A file of [project], or any of its machine, as it is: for the phone
  /// to open in an app of its own. In [pieces], of any size; else whole,
  /// for a phone before them.
  Future<Object?> _download(
    Project project,
    String path, {
    bool pieces = false,
  }) async {
    await _reach(project);
    final (:files, paths: _) = _filesOf(project);
    for (final full in _candidates(project, path)) {
      if (pieces) {
        final ({int size, Stream<Uint8List> bytes}) read;
        try {
          read = await readPiecesThrough(files, full, length: LinkLimits.piece);
        } on Object {
          continue; // Not there: the next place it may be.
        }
        return LinkPieces(read.size, read.bytes);
      }
      final Uint8List bytes;
      try {
        bytes = await readBytesThrough(files, full);
      } on Object {
        continue; // Not there: the next place it may be.
      }
      if (bytes.length > LinkLimits.download) {
        return {'tooLarge': true, 'size': bytes.length};
      }
      return {'data': await _encodeBytesAsync(bytes)};
    }
    throw LinkRemoteException(LinkErrors.notFound, 'No file $path');
  }

  /// The phone's file in [params] ([LinkMethods.upload]) put where
  /// [project]'s agent reads it ([uploadsOf]): in a folder of its own, so
  /// that it keeps its name.
  Future<Map<String, Object?>> _upload(
    Project project,
    Map<String, Object?> params,
  ) async {
    final raw = params['data'] as String? ?? '';
    final Uint8List bytes;
    try {
      bytes = await _decodeBytesAsync(raw);
    } on FormatException {
      throw const LinkRemoteException('bad', 'Not base64');
    }
    if (bytes.length > LinkLimits.upload) {
      return {'tooLarge': true, 'size': bytes.length};
    }
    final (:files, :path) = await _uploadPath(project, params['name']);
    await files.writeBytes(path, bytes);
    return {'path': path};
  }

  /// [_upload], the file's bytes in pieces after the request
  /// ([LinkMethods.uploadPieces]): of any size, written as they come.
  Future<Map<String, Object?>> _uploadPieces(
    Project project,
    Map<String, Object?> params,
  ) async {
    final pieces =
        LinkPeer.piecesOf(params) ??
        (throw const LinkRemoteException('bad', 'No pieces'));
    final (:files, :path) = await _uploadPath(project, params['name']);
    await writePiecesThrough(files, path, pieces.bytes);
    return {'path': path};
  }

  /// Where a file the phone sends, [name], goes for [project]'s agent
  /// ([uploadsOf]): in a folder of its own, so that it keeps its name.
  Future<({IdeFileService files, String path})> _uploadPath(
    Project project,
    Object? name,
  ) async {
    await _reach(project);
    final (:files, :paths) = _filesOf(project);
    final folder = uploadsOf(project, files);
    if (folder == null) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'No files');
    }
    final into = paths.join(
      folder,
      DateTime.now().microsecondsSinceEpoch.toRadixString(36),
    );
    for (final directory in [paths.dirname(folder), folder, into]) {
      try {
        await files.create(directory, directory: true);
      } on IdeFileExistsException {
        // Made before.
      }
    }
    return (files: files, path: paths.join(into, uploadName(name)));
  }

  /// [name], the phone's for a file it sends, as one to keep it by on any
  /// host: no folders, nothing Windows refuses.
  @visibleForTesting
  static String uploadName(Object? name) {
    final last = '${name ?? ''}'.split(RegExp(r'[/\\]')).last;
    final kept = last.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_').trim();
    if (kept.isEmpty || kept == '.' || kept == '..') return 'file';
    return kept;
  }

  static const _imageTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
  };

  static List<ImageAttachment> _images(
    Object? json, {
    bool numbered = false,
  }) => [
    for (final image in (json as List?) ?? const [])
      if (image case {'data': final String data, 'type': final String type}
          when _imageTypes.contains(type))
        if (_image(data, type, image['name'] as String?) case final decoded?)
          switch (image['n']) {
            final int n when numbered && n > 0 => decoded.withNumber(n),
            _ => decoded,
          },
  ];

  /// A bot's new picture, as [LinkMethods.saveBot] sends it; none for
  /// none, `bad` for what is not one.
  static BotAvatarImage? _avatarImage(Object? json) {
    if (json == null) return null;
    if (json case {'data': final String data, 'type': final String type}
        when _imageTypes.contains(type)) {
      if (_image(data, type, null) case final image?
          when image.bytes.isNotEmpty &&
              image.bytes.length <= LinkLimits.avatar) {
        return (bytes: image.bytes, type: type);
      }
    }
    throw const LinkRemoteException('bad', 'Not a picture, or too large');
  }

  static ImageAttachment? _image(String data, String type, String? name) {
    try {
      return ImageAttachment(
        bytes: base64.decode(data),
        mediaType: type,
        name: name,
      );
    } on FormatException {
      return null;
    }
  }

  /// The changes not kept yet of [project]'s agents open, by path.
  Map<String, FileChange> _changesIn(Project project) => {
    for (final thread in workspace.threads)
      if (thread.project == project && thread.isOpen)
        for (final change in thread.session.fileChanges) change.path: change,
  };

  /// Where the file the phone names [path] in [project] may be, the likeliest
  /// first: in one of its folders, as the phone names them; one its agents
  /// changed; any by its full path. Then, a path as an agent wrote it in its
  /// words (`lib/main.dart`, of a workspace's folder, not named): under each
  /// of the project's folders, the first there the one.
  List<String> _candidates(Project project, String path) {
    final paths = _filesOf(project).paths;
    final found = <String>[
      ?_fullPath(project, path),
      ..._changesIn(project).keys.where((c) => paths.equals(c, path)),
      ?_anywhere(project, path),
      if (!paths.isAbsolute(path) && path.isNotEmpty)
        for (final (_, root) in _rootsOf(project))
          if (paths.normalize(paths.join(root, path)) case final full
              when paths.isWithin(root, full))
            full,
    ];
    return [
      for (final (i, full) in found.indexed)
        if (found.indexWhere((f) => paths.equals(f, full)) == i) full,
    ];
  }

  /// [path] anywhere on [project]'s machine, by its full path (a log in
  /// /tmp, what an agent or its subagent read elsewhere): the phone is the
  /// user's own, and opens what they would here. Null for one not full.
  String? _anywhere(Project project, String path) {
    final paths = _filesOf(project).paths;
    path = nativePath(path, paths);
    return paths.isAbsolute(path) ? paths.normalize(path) : null;
  }

  /// The folders [project]'s files are in, each with the name the phone
  /// gives it: a folder's project, its own, unnamed; a workspace's (or a
  /// project's with folders added to it), each of its folders under its
  /// name, as VS Code's Explorer has them (not the workspace's own folder,
  /// which holds only its settings).
  List<(String, String)> _rootsOf(Project project) {
    final folders = workspace.multiRootAt(project.path)?.folders ?? const [];
    if (folders.isEmpty) return [('', project.root)];
    final paths = _filesOf(project).paths;
    final taken = <String>{};
    return [
      for (final folder in folders)
        (_unique(paths.basename(folder), taken), folder),
    ];
  }

  static String _unique(String name, Set<String> taken) {
    var unique = name.isEmpty ? 'folder' : name;
    for (var i = 2; !taken.add(unique); i++) {
      unique = '$name ($i)';
    }
    return unique;
  }

  /// [full] as the phone names it in [project] (POSIX, from its roots);
  /// null when it is in none of them.
  String? _phonePath(Project project, String full) {
    final paths = _filesOf(project).paths;
    for (final (name, root) in _rootsOf(project)) {
      if (!paths.isWithin(root, full)) continue;
      final relative = paths.relative(full, from: root).replaceAll(r'\', '/');
      return name.isEmpty ? relative : '$name/$relative';
    }
    return null;
  }

  /// The file the phone names [path] in [project]: in one of its roots,
  /// `..` getting no further; null for none.
  String? _fullPath(Project project, String path) {
    final paths = _filesOf(project).paths;
    for (final (name, root) in _rootsOf(project)) {
      final rest = name.isEmpty
          ? path
          : path.startsWith('$name/')
          ? path.substring(name.length + 1)
          : null;
      if (rest == null || rest.isEmpty) continue;
      final full = paths.normalize(paths.join(root, rest));
      if (paths.isWithin(root, full)) return full;
    }
    return null;
  }

  Future<Map<String, Object?>> _listFiles(Project project) async {
    await _reach(project);
    final (:files, :paths) = _filesOf(project);
    final listed = <String>[];
    var truncated = false;
    for (final (name, root) in _rootsOf(project)) {
      final left = LinkLimits.files - listed.length;
      if (left <= 0) {
        truncated = true;
        break;
      }
      final IdeFileListing listing;
      try {
        listing = await listProjectFiles(files, root, limit: left);
      } on Object {
        continue; // A folder gone: the others still are.
      }
      for (final path in listing.paths) {
        final relative = paths.relative(path, from: root).replaceAll(r'\', '/');
        listed.add(name.isEmpty ? relative : '$name/$relative');
      }
      truncated |= listing.truncated;
    }
    return {
      'paths': listed,
      if (truncated) 'truncated': true,
      'changes': {
        for (final change in _changesIn(project).values)
          if (change.kind != FileChangeKind.deleted)
            ?_phonePath(project, change.path): change.kind.name,
      },
    };
  }

  /// What is in [project]'s folder at [path], all of it: the phone shows
  /// what Git ignores too, as the Explorer does.
  Future<Map<String, Object?>> _listFolder(Project project, String path) async {
    await _reach(project);
    final roots = _rootsOf(project);
    // A workspace's root: its folders, by the names the phone has them.
    if (path.isEmpty && roots.first.$1.isNotEmpty) {
      return {
        'folders': [for (final (name, _) in roots) name],
        'files': const <String>[],
      };
    }
    final full = path.isEmpty
        ? roots.first.$2
        : roots.where((r) => r.$1 == path).firstOrNull?.$2 ??
              _fullPath(project, path);
    if (full == null) {
      throw LinkRemoteException(LinkErrors.notFound, 'No folder $path');
    }
    final List<IdeFile> entries;
    try {
      entries = await _filesOf(project).files.list(full);
    } on Object {
      throw LinkRemoteException(LinkErrors.notFound, 'No folder $path');
    }
    return {
      'folders': [
        for (final entry in entries)
          if (entry.isDirectory) entry.name,
      ],
      'files': [
        for (final entry in entries)
          if (!entry.isDirectory) entry.name,
      ],
    };
  }

  Future<Map<String, Object?>> _desktopSidePanel(
    String method,
    Map<String, Object?> params,
  ) async {
    final thread = _thread(params['session']);
    final id = idOf(thread);
    final project = thread.project;
    final follow = _follows[id];
    void checkFollow() {
      if (_disposed ||
          follow == null ||
          !identical(_follows[id], follow) ||
          !identical(thread.session, follow.session) ||
          _thread(id).project != project) {
        throw const LinkRemoteException(
          LinkErrors.notFound,
          'No agent followed',
        );
      }
    }

    checkFollow();
    // Usage is stored on this desktop even for an offline SSH project.
    if (method != LinkMethods.sessionUsage) {
      await _reach(project);
      checkFollow();
    }
    final result = switch ((method, params)) {
      (LinkMethods.sessionUsage, _) => await _desktopUsage(
        thread.session.sessionId,
        params['offset'],
      ),
      (LinkMethods.gitStatus, _) => await linkedGitStatus(
        workspace,
        thread,
        countOnly: params['countOnly'] == true,
      ),
      (
        LinkMethods.gitDiff,
        {
          'repository': final String repository,
          'path': final String path,
          'group': final String group,
        },
      ) =>
        await linkedGitDiff(
          workspace,
          thread,
          repository: repository,
          path: path,
          group: group,
        ),
      (LinkMethods.desktopTaskOutput, {'task': final String task}) =>
        await _desktopTaskOutput(thread, task, params['have']),
      _ => throw const LinkRemoteException(LinkErrors.notFound, 'No such item'),
    };
    checkFollow();
    return result;
  }

  /// The host resolves the ledger id from the followed session. Only send
  /// statistics, never account details, prompts, errors or debug traces.
  Future<Map<String, Object?>> _desktopUsage(String? id, Object? offset) async {
    final ledger = UsageLedger.current;
    final calls = id == null
        ? const <UsageCall>[]
        : ledger.shown(await ledger.ofSession(id));
    final start = offset ?? 0;
    if (start is! int || start < 0 || start > calls.length) {
      throw const LinkRemoteException('bad', 'Invalid usage offset');
    }
    final rows = <Map<String, Object?>>[];
    var left = LinkLimits.file;
    for (final call in calls.skip(start)) {
      final row = call.toJson()
        ..removeWhere(
          (key, _) => !const {
            't',
            'd',
            'h',
            'f',
            'st',
            'p',
            'pr',
            'm',
            'um',
            'ef',
            'fa',
            'tr',
            'geo',
            'sv',
            's',
            'c',
            'aid',
            'paid',
            'at',
            'pid',
            'cp',
            'i',
            'o',
            'cr',
            'cw',
            'cw1',
            'rt',
            'qc',
            'ru',
            'sr',
            'cx',
            'nm',
            'nt',
            'qb',
            'ab',
          }.contains(key),
        );
      if (call.error != null) row['er'] = '—';
      if (row['cx'] case final Map<String, Object> context) {
        context.remove('sh');
        context.remove('rs');
        context.remove('us');
      }
      left -= utf8.encode(jsonEncode(row)).length + 1;
      if (left < 0) break;
      rows.add(row);
    }
    return {'calls': rows, 'total': calls.length};
  }

  Future<Map<String, Object?>> _desktopTaskOutput(
    AgentThread thread,
    String id,
    Object? have,
  ) async {
    final task = _task(thread.session, id);
    if (task == null || task.kind != KernelTaskKind.command) {
      throw const LinkRemoteException(LinkErrors.notFound, 'No command task');
    }
    final path = task.outputFile;
    final (:text, :truncated) = path == null
        ? (text: '', truncated: false)
        : await desktopTaskTail(_filesOf(thread.project).files, path);
    final revision = linkDigest([text, truncated]);
    return {
      'revision': revision,
      if (have != revision) ...{'text': text, if (truncated) 'truncated': true},
    };
  }

  Future<Map<String, Object?>> _filePreview(Map<String, Object?> params) async {
    final thread = _thread(params['session']);
    final id = idOf(thread);
    final project = thread.project;
    final follow = _follows[id];
    void checkFollow() {
      if (_disposed ||
          follow == null ||
          !identical(_follows[id], follow) ||
          _thread(id).project != project) {
        throw const LinkRemoteException(
          LinkErrors.notFound,
          'No agent followed',
        );
      }
    }

    checkFollow();
    final path = params['path'];
    if (path is! String || path.isEmpty) {
      throw const LinkRemoteException(LinkErrors.notFound, 'No file');
    }
    await _reach(project);
    checkFollow();
    final (:files, :paths) = _filesOf(project);
    // A multi-root workspace's own folder contains internal app data, not
    // the folders shared by the user (even when that workspace is empty).
    List<(String, String)> rootsOf() =>
        workspace.multiRootAt(project.path)?.folders.isEmpty == true
        ? const <(String, String)>[]
        : _rootsOf(project);
    final roots = rootsOf();
    final result = await desktopFilePreview(
      files: files,
      paths: paths,
      roots: roots,
      path: path,
      stat: params['stat'] == true,
      encodeImage: _encodeBytesAsync,
    );
    checkFollow();
    final currentRoots = rootsOf().toSet();
    if (currentRoots.length != roots.length ||
        !currentRoots.containsAll(roots)) {
      throw const LinkRemoteException(
        LinkErrors.notFound,
        'Project folders changed',
      );
    }
    return result;
  }

  Future<Map<String, Object?>> _readFile(Project project, String path) async {
    await _reach(project);
    final (:files, :paths) = _filesOf(project);
    String? full;
    String? text;
    for (final candidate in _candidates(project, path)) {
      try {
        text = await files.read(candidate);
        full = candidate;
        break;
      } on IdeBinaryFileException {
        return {'binary': true};
      } on IdeFileTooLargeException catch (error) {
        return {'tooLarge': true, 'size': error.size};
      } on Object {
        continue; // Not there: the next place it may be.
      }
    }
    if (full == null || text == null) {
      throw LinkRemoteException(LinkErrors.notFound, 'No file $path');
    }
    final file = full;
    if (text.length > LinkLimits.file) {
      return {'tooLarge': true, 'size': text.length};
    }
    String? original;
    for (final thread in workspace.threads) {
      if (thread.project != project || !thread.isOpen) continue;
      final session = thread.session;
      final change = session.fileChanges
          .where((c) => paths.equals(c.path, file))
          .firstOrNull;
      if (change == null) continue;
      if (change.kind == FileChangeKind.added) {
        original = '';
        break;
      }
      try {
        original = await session.originalOf(change)?.call();
      } on Object {
        // Not known: shown as it is.
      }
      if (original != null) break;
    }
    return {
      'text': text,
      if (original != null && original.length <= LinkLimits.file)
        'original': original,
    };
  }

  /// The skills, servers, plugins and subagents: the user's, and those of
  /// the projects on this machine.
  Future<List<LinkExtension>> _extensions() async {
    final store = customizations;
    if (store == null || !store.supported) return const [];
    const kinds = {
      CustomizationKind.skills: 'skill',
      CustomizationKind.mcps: 'mcp',
      CustomizationKind.plugins: 'plugin',
      CustomizationKind.subagents: 'agent',
    };
    final local = [
      for (final project in workspace.sidebarProjects)
        if (project.host == null) project,
    ];
    Future<List<LinkExtension>> of(
      CustomizationKind kind,
      Project? project,
    ) async {
      final List<Customization> items;
      try {
        items = await store.list(kind, project: project?.root);
      } on Object {
        return const [];
      }
      return [
        for (final item in items)
          // A project's own; the user's come once, with no project.
          if ((project == null) ==
              (item.scope != CustomizationScope.project &&
                  item.scope != CustomizationScope.local))
            LinkExtension(
              kind: kinds[kind]!,
              scope: item.scope.name,
              name: item.name,
              description: item.description,
              project: project?.path,
              enabled: item.enabled,
            ),
      ];
    }

    final lists = await Future.wait([
      for (final kind in kinds.keys) ...[
        of(kind, null),
        for (final project in local) of(kind, project),
      ],
    ]);
    return [for (final list in lists) ...list];
  }

  /// The changes' paths [params] names, absolute as [session] has them;
  /// null for all of them.
  static Set<String>? _paths(Map<String, Object?> params, ChatSession session) {
    final paths = params['paths'];
    if (paths is! List) return null;
    return {
      for (final path in paths.whereType<String>().map(
        (path) => nativePath(path, session.paths),
      ))
        session.paths.isAbsolute(path) || session.root == null
            ? path
            : session.paths.join(session.root!, path),
    };
  }

  static bool _choose(ChatSession session, String kind, String id) {
    final KernelChoice? choice = switch (kind) {
      'model' => session.models,
      'mode' => session.modes,
      'permission' => session.permissions,
      _ => null,
    };
    if (choice != null) {
      final option = choice.options.where((o) => o.id == id).firstOrNull;
      if (option == null) return false;
      choice.onSelected(option);
      return true;
    }
    final model = session.models?.selected.id;
    if (model == null) return false;
    for (final setting in session.modelSettings(model)) {
      if (setting.kind?.name != kind) continue;
      final option = setting.options.where((o) => o.id == id).firstOrNull;
      if (option == null) return false;
      setting.onSelected(option);
      return true;
    }
    return false;
  }
}

/// An agent a phone follows: everything at first, then what changed, at
/// most every [throttle].
class _Follow {
  _Follow({
    required this.id,
    required this.session,
    required this.peer,
    required this.throttle,
    required this.pathOf,
    required this.sessionOf,
    this.window,
    this.quota,
    this.acks = false,
    this.maxInFlight = 2,
    this.desktop = false,
    this.branchOf,
  });

  final String id;
  final ChatSession session;
  final LinkPeer peer;
  final Duration throttle;
  final bool acks;
  final int maxInFlight;
  final bool desktop;
  final String? Function(String? workPath)? branchOf;

  // A follow (including after a reload) has its own key, so receipts from
  // an earlier follow cannot clear unread state even if its sequence matches.
  late final _readKey = encodeKey(randomBytes(12));
  String? get readToken =>
      desktop ? '$_readKey:${session.lastTurnEndSeq}' : null;

  /// The same following, of [session] (its conversation read anew).
  _Follow over(ChatSession session) => _Follow(
    id: id,
    session: session,
    peer: peer,
    throttle: throttle,
    pathOf: pathOf,
    sessionOf: sessionOf,
    window: window,
    quota: quota,
    acks: acks,
    maxInFlight: maxInFlight,
    desktop: desktop,
    branchOf: branchOf,
  );

  /// How many of the last items the phone follows at first, if it pages
  /// back through the rest (see [earlier]); null for all of them.
  final int? window;

  /// A changed file's path as the phone names it in the project; null for
  /// one outside it, given as it is.
  final String? Function(String full) pathOf;

  /// A conversation's id as the phone knows it, for one an item names.
  final String Function(String id) sessionOf;

  /// Its quota, told as it changes.
  final LinkQuota? quota;

  static const _itemCacheLimit = 128;

  /// Encoded JSON per [ChatItem] identity (bounded LRU, cleared on dispose),
  /// skipping items whose encoding depends on dynamic [sessionOf] lookups.
  final LinkedHashMap<ChatItem, Map<String, Object?>> _encodedItems =
      LinkedHashMap<ChatItem, Map<String, Object?>>.identity();

  /// [linkDigest] per [ChatItem] identity for [have] matching across opens.
  final LinkedHashMap<ChatItem, String> _itemDigests =
      LinkedHashMap<ChatItem, String>.identity();

  Map<String, Object?> _encode(ChatItem item) => _encodeWithMeta(item).json;

  ({Map<String, Object?> json, bool cacheable}) _encodeWithMeta(ChatItem item) {
    if (_encodedItems.remove(item) case final cached?) {
      _encodedItems[item] = cached;
      return (json: cached, cacheable: true);
    }
    var dependsOnSession = false;
    String resolveSession(String id) {
      dependsOnSession = true;
      return sessionOf(id);
    }

    final encoded = _encodeItemWithCachedImages(item, resolveSession);
    if (!dependsOnSession) {
      _encodedItems[item] = encoded;
      if (_encodedItems.length > _itemCacheLimit) {
        _encodedItems.remove(_encodedItems.keys.first);
      }
    }
    return (json: encoded, cacheable: !dependsOnSession);
  }

  /// The session's index of the phone's first item: 0 unless it has a
  /// [window].
  int _from = 0;

  /// [_from], as it is now (items put before the first move it).
  int get from {
    _syncFrom();
    return _from;
  }

  /// The session's [ChatSession.prependedCount] as last seen, to move
  /// [_from] along with items put before the first.
  int _prependedSeen = 0;

  /// The items as last sent, from [_from]: what is still the same object
  /// was not changed (items are not changed in place).
  List<ChatItem> _sent = const [];

  /// [_sent]'s items as encoded JSON maps, to compare without `jsonEncode`
  /// and supply [_before] without `jsonDecode`.
  List<Map<String, Object?>> _sentEncoded = const [];
  List<Object?>? _restSent;
  List<KernelCommand>? _commandSource;
  List<LinkCommand> _commands = const [];
  Timer? _timer;
  int _seq = 0;
  int _acked = 0;
  bool _sending = false;
  bool _dirty = false;
  DateTime? _lastSent;
  bool _attached = false;
  bool _listening = false;
  bool _disposed = false;
  Future<void>? _preparing;

  bool get _paused => _sending || (acks && _seq - _acked >= maxInFlight);

  /// Slims what follows the first update against what was sent (see
  /// [LinkSessionWire]).
  var _slimmer = LinkSessionSlimmer();

  /// The JSON of the first item an update changes, as sent before; set by
  /// [_update] when it was sent.
  Object? _before;

  void _attach() {
    if (_attached) return;
    _attached = true;
    session.attach();
  }

  void _listen() {
    if (_listening || _disposed) return;
    _listening = true;
    session.addListener(_sessionChanged);
    quota?.changes.addListener(_quotaChanged);
    _refreshQuota();
    if (branchOf case final read?) {
      final workPath = _workPath = AgentWorkPath(session);
      _branch = read(workPath.path ?? session.root);
      workPath.addListener(_refreshBranch);
      // A checkout in another window or terminal does not change the chat.
      _branchPoll = Timer.periodic(
        const Duration(seconds: 3),
        (_) => _refreshBranch(),
      );
    }
  }

  AgentWorkPath? _workPath;
  Timer? _branchPoll;
  String? _branch;

  void _refreshBranch() {
    final branch = branchOf?.call(_workPath?.path ?? session.root);
    if (branch == _branch) return;
    _branch = branch;
    _changed();
  }

  String? _quotaModel;
  QoderEdition? _quotaEdition;
  int _quotaTurn = 0;
  Timer? _qoderPoll;

  void _refreshQuota() {
    if (quota case final quota?) {
      _quotaModel = session.selected(KernelChoiceKind.model);
      _quotaTurn = session.lastTurnEndSeq;
      _quotaEdition = desktop ? quota.qoderEditionOf(session) : null;
      _qoderPoll?.cancel();
      _qoderPoll = switch (_quotaEdition) {
        final edition? => Timer.periodic(const Duration(minutes: 1), (_) {
          // Check the shared cache while followed; only query when stale.
          unawaited(quota.qoder.refresh(edition));
        }),
        _ => null,
      };
      // Not known, or old: no local conversation view may be asking now.
      unawaited(
        quota
            .refresh(session, force: false, includeQoder: desktop)
            .catchError((_) {}),
      );
    }
  }

  void _quotaChanged() {
    if (desktop && _quotaEdition != quota?.qoderEditionOf(session)) {
      _refreshQuota();
    }
    _changed();
  }

  void _sessionChanged() {
    if (quota case final quota?) {
      if (_quotaModel != session.selected(KernelChoiceKind.model)) {
        _refreshQuota();
      } else if (_quotaTurn != session.lastTurnEndSeq) {
        _quotaTurn = session.lastTurnEndSeq;
        if (_quotaEdition case final edition?) {
          unawaited(
            quota.qoder.refresh(edition, age: const Duration(seconds: 30)),
          );
        }
      }
    }
    _changed();
  }

  /// Follows [session]: all of it at first, or the last of it with a
  /// [window]. What the phone [have]s of it from before ([linkDigest]s of
  /// its items, its first to its last), where it is found: from there,
  /// those that are still as it has them left out.
  Map<String, Object?> start({List<String> have = const []}) {
    _prependedSeen = session.prependedCount;
    if (window case final window?) {
      _from = math.max(0, session.itemCount - window);
    }
    _attach();
    _listen();
    if (_had(have) case (:final from, :final same)) {
      _from = from;
      _sent = [for (var i = from; i < from + same; i++) session.itemAt(i)];
      _sentEncoded = [for (final item in _sent) _encode(item)];
      _restSent = null;
      if (_update() case final update?) {
        return _slimmer.encode(update, full: true);
      }
    }
    return _slimmer.encode(_update(full: true)!, full: true);
  }

  /// Async [start] for [LinkMethods.open]: pre-warms large uncached image
  /// base64 and heavy [have] digests / slimming off the UI isolate while
  /// holding [_sending] and [_preparing], so no delta or [earlier] call can
  /// interleave or race on [_slimmer] before the initial response returns.
  Future<Map<String, Object?>> startAsync({
    List<String> have = const [],
  }) async {
    _sending = true;
    _dirty = false;
    final preparing = Completer<void>();
    _preparing = preparing.future;
    try {
      _attach();
      final total = session.itemCount;
      final cap = window;
      final lowest = have.isNotEmpty
          ? math.max(
              0,
              cap != null
                  ? total - have.length - cap
                  : total - have.length - 200,
            )
          : (cap != null ? math.max(0, total - cap) : 0);
      await _warmImagesInRange(lowest, total, includeQueued: true);
      if (_disposed) return const {};

      final matched = await _hadAsync(have);
      if (_disposed) return const {};

      _prependedSeen = session.prependedCount;
      if (window case final window?) {
        _from = math.max(0, session.itemCount - window);
      }
      // Attached while `_sending == true`: notifications arriving during an
      // offloaded `_slimEncode` set `_dirty = true` and flush only afterward.
      _listen();

      LinkSessionUpdate? update;
      if (matched case (:final from, :final same)
          when from + same <= session.itemCount) {
        _from = from;
        _sent = [for (var i = from; i < from + same; i++) session.itemAt(i)];
        _sentEncoded = [for (final item in _sent) _encode(item)];
        _restSent = null;
        update = _update();
      }
      update ??= _update(full: true)!;
      final wire = await _slimEncode(update, full: true);
      if (_disposed) return const {};
      _lastSent = DateTime.now();
      return wire;
    } finally {
      _finishPreparing(preparing);
      _sending = false;
      if (_dirty && !_disposed && !_paused) {
        // Defer to the next event-loop turn so `startAsync()`'s return
        // microtask (writing the `open` reply frame) completes before any
        // deferred delta flush can emit onto the control stream.
        _timer ??= Timer(Duration.zero, () {
          _timer = null;
          if (_disposed || _paused || !_dirty) return;
          _dirty = false;
          _schedule();
        });
      }
    }
  }

  /// Where the phone's first item ([have]'s) is in the session, and how
  /// many from there are as it has them: the most; null where none is
  /// (or the phone has nothing).
  ({int from, int same})? _had(List<String> have) {
    if (have.isEmpty) return null;
    final total = session.itemCount;
    final cap = window;
    // With a window, only reuse `have` when the new items since what the
    // phone had fit within one window; a bigger gap snaps to the latest
    // window instead of sending hundreds of stale items at once.
    final lowest = math.max(
      0,
      cap != null ? total - have.length - cap : total - have.length - 200,
    );
    final digests = <int, String>{};
    String digestAt(int i) => digests[i] ??= _digestItem(session.itemAt(i));
    return _matchHad(have, total, lowest, cap, digestAt);
  }

  Future<({int from, int same})?> _hadAsync(List<String> have) async {
    if (have.isEmpty) return null;
    final initialTotal = session.itemCount;
    final cap = window;
    final initialLowest = math.max(
      0,
      cap != null
          ? initialTotal - have.length - cap
          : initialTotal - have.length - 200,
    );
    final uncachedItems = <(ChatItem item, bool cacheable)>[];
    final uncachedJson = <Map<String, Object?>>[];
    var estimated = 0;
    for (var i = initialLowest; i < initialTotal; i++) {
      final item = session.itemAt(i);
      if (_itemDigests.containsKey(item)) continue;
      final (:json, :cacheable) = _encodeWithMeta(item);
      uncachedItems.add((item, cacheable));
      uncachedJson.add(json);
      if (estimated < _isolateJsonThreshold) {
        estimated += _estimateJsonSize(
          json,
          limit: _isolateJsonThreshold - estimated,
        );
      }
    }
    Map<ChatItem, String>? ephemeralDigests;
    if (uncachedJson.isNotEmpty && estimated >= _isolateJsonThreshold) {
      _isolateOffloadCount++;
      final computed = await _computeDigestsInIsolate(uncachedJson);
      if (_disposed) return null;
      for (var i = 0; i < uncachedItems.length; i++) {
        final (item, cacheable) = uncachedItems[i];
        if (cacheable) {
          _cacheDigest(item, computed[i]);
        } else {
          (ephemeralDigests ??= Map<ChatItem, String>.identity())[item] =
              computed[i];
        }
      }
    }
    final total = session.itemCount;
    final lowest = math.max(
      0,
      cap != null ? total - have.length - cap : total - have.length - 200,
    );
    final digests = <int, String>{};
    String digestAt(int i) => digests[i] ??= () {
      final item = session.itemAt(i);
      return ephemeralDigests?[item] ?? _digestItem(item);
    }();
    return _matchHad(have, total, lowest, cap, digestAt);
  }

  ({int from, int same})? _matchHad(
    List<String> have,
    int total,
    int lowest,
    int? cap,
    String Function(int index) digestAt,
  ) {
    ({int from, int same})? best;
    for (var from = total - 1; from >= lowest; from--) {
      if (digestAt(from) != have.first) continue;
      var same = 1;
      while (same < have.length &&
          from + same < total &&
          digestAt(from + same) == have[same]) {
        same++;
      }
      if (best == null || same > best.same) best = (from: from, same: same);
      if (same == have.length) break;
    }
    if (best != null && cap != null && total - (best.from + best.same) > cap) {
      return null;
    }
    return best;
  }

  String _digestItem(ChatItem item) {
    if (_itemDigests.remove(item) case final cached?) {
      _itemDigests[item] = cached;
      return cached;
    }
    final (:json, :cacheable) = _encodeWithMeta(item);
    final digest = linkDigest(json);
    if (cacheable) _cacheDigest(item, digest);
    return digest;
  }

  void _cacheDigest(ChatItem item, String digest) {
    _itemDigests.remove(item);
    _itemDigests[item] = digest;
    if (_itemDigests.length > _itemCacheLimit) {
      _itemDigests.remove(_itemDigests.keys.first);
    }
  }

  Future<void> _warmImagesInRange(
    int start,
    int end, {
    bool includeQueued = false,
  }) async {
    final seen = Set<PictureBytes>.identity();
    final batch = <PictureBytes>[];
    final clampedStart = math.max(0, start);
    final clampedEnd = math.min(session.itemCount, end);
    for (var i = clampedStart; i < clampedEnd; i++) {
      _collectUncachedImages(session.itemAt(i), seen, batch);
    }
    if (includeQueued && session.canQueue) {
      for (final (_, item) in session.queued) {
        _collectUncachedImages(item, seen, batch);
      }
    }
    if (batch.isNotEmpty) await _base64Cache.warm(batch);
  }

  List<PictureBytes> _uncachedPendingImages() {
    final seen = Set<PictureBytes>.identity();
    final batch = <PictureBytes>[];
    final total = session.itemCount;
    final from = _from < total ? _from : total;
    for (var i = from; i < total; i++) {
      final index = i - from;
      final item = session.itemAt(i);
      if (index < _sent.length && identical(_sent[index], item)) continue;
      _collectUncachedImages(item, seen, batch);
    }
    if (session.canQueue) {
      for (final (_, item) in session.queued) {
        _collectUncachedImages(item, seen, batch);
      }
    }
    return batch;
  }

  Future<Map<String, Object?>> _slimEncode(
    LinkSessionUpdate update, {
    required bool full,
    Object? before,
  }) async {
    if (!_shouldOffloadSlim(update, before)) {
      return _slimmer.encode(update, full: full, before: before);
    }
    _isolateOffloadCount++;
    final (nextSlimmer, wire) = await _slimEncodeInIsolate(
      _slimmer,
      update,
      full,
      before,
    );
    if (!_disposed) _slimmer = nextSlimmer;
    return wire;
  }

  void _changed() {
    if (_disposed) return;
    if (_paused) {
      _dirty = true;
      return;
    }
    if (_timer != null) return;
    _schedule();
  }

  void _schedule() {
    if (_disposed || _paused || _timer != null) return;
    final remaining = switch (_lastSent) {
      final at? => throttle - DateTime.now().difference(at),
      null => throttle,
    };
    _timer = Timer(
      remaining > Duration.zero ? remaining : Duration.zero,
      _flush,
    );
  }

  void _flush() {
    _timer = null;
    if (_disposed) return;
    if (_paused) {
      _dirty = true;
      return;
    }
    unawaited(_flushAsync());
  }

  void _finishPreparing(Completer<void> preparing) {
    // Clear `_preparing` before completing the future: `earlier()` loops on
    // `while (_preparing != null) { await _preparing; }`, so leaving a
    // completed future in `_preparing` while `await emitFuture` is pending
    // spins forever in the microtask loop and starves the event loop.
    if (identical(_preparing, preparing.future)) _preparing = null;
    if (!preparing.isCompleted) preparing.complete();
  }

  Future<void> _flushAsync() async {
    if (_disposed || _paused) return;
    _sending = true;
    _dirty = false;
    final preparing = Completer<void>();
    _preparing = preparing.future;
    try {
      final uncached = _uncachedPendingImages();
      if (uncached.isNotEmpty) {
        await _base64Cache.warm(uncached);
        if (_disposed) return;
      }
      final update = _update();
      if (update == null) return;
      final full = update.start == 0 && _wasFull;
      final wire = await _slimEncode(
        update,
        full: full,
        before: full ? null : _before,
      );
      if (_disposed) return;
      if (acks) wire['seq'] = ++_seq;
      _lastSent = DateTime.now();
      final emitFuture = peer.emit(LinkEvents.session, wire);
      _finishPreparing(preparing);
      await emitFuture;
    } finally {
      _finishPreparing(preparing);
      _sending = false;
      if (_dirty && !_disposed && !_paused) {
        _dirty = false;
        _schedule();
      }
    }
  }

  void ack(int seq) {
    if (_disposed || seq <= _acked || seq > _seq) return;
    _acked = seq;
    if (_dirty && !_paused) {
      _dirty = false;
      _schedule();
    }
  }

  /// The last [_update] was a whole one (rewound before the window).
  bool _wasFull = false;

  /// What changed since last sent; everything when [full]. Null when
  /// nothing did.
  LinkSessionUpdate? _update({bool full = false}) {
    _syncFrom();
    final total = session.itemCount;
    if (total < _from) {
      // Rewound to before the window.
      _from = total;
      full = true;
    }
    final count = total - _from;
    final items = [for (var i = _from; i < total; i++) session.itemAt(i)];
    final encoded = List<Map<String, Object?>?>.filled(count, null);
    var start = 0;
    if (!full) {
      // The same object, or another of the same JSON (a history read
      // afresh), is what was sent.
      while (start < _sent.length && start < count) {
        if (!identical(_sent[start], items[start])) {
          final json = encoded[start] = _encode(items[start]);
          if (!_jsonEquals(json, _sentEncoded[start])) break;
        }
        start++;
      }
    }
    final interaction = switch (session.pendingInteraction) {
      final request? => InteractionCodec.encode(request),
      null => null,
    };
    final choices = _choices();
    final changes = [for (final change in session.fileChanges) _change(change)];
    final tasks = _tasks();
    final earlier = window == null
        ? null
        : _from > 0 || session.hasEarlierHistory || session.loadingEarlier;
    final goal = _goal(session.goal);
    final context = _context(session.context);
    final quota = this.quota?.of(session, includeQoder: desktop);
    final queued = session.canQueue
        ? [
            for (final (id, item) in session.queued)
              {'id': id, 'item': _encode(item), if (item.held) 'held': true},
          ]
        : null;
    final token = readToken;
    final acceptsImages = desktop ? session.acceptsImages : null;
    final commands = _sessionCommands();
    final rest = <Object?>[
      earlier,
      goal,
      context,
      session.isStreaming,
      interaction,
      [for (final choice in choices) choice.toJson()],
      changes,
      [for (final task in tasks) task.toJson()],
      quota,
      queued,
      token,
      acceptsImages,
      _branch,
      commands,
    ];
    if (!full &&
        start == count &&
        _sent.length == count &&
        _restSent != null &&
        _jsonEquals(rest, _restSent)) {
      return null;
    }
    final json = [
      for (var i = start; i < count; i++) encoded[i] ?? _encode(items[i]),
    ];
    _wasFull = full;
    _before = !full && start < count && start < _sentEncoded.length
        ? _sentEncoded[start]
        : null;
    _sentEncoded = [..._sentEncoded.take(start), ...json];
    _sent = items;
    _restSent = rest;
    return LinkSessionUpdate(
      session: id,
      start: start,
      count: count,
      items: json,
      live: session.isStreaming,
      interaction: interaction,
      choices: choices,
      changes: changes,
      tasks: tasks,
      earlier: earlier,
      goal: goal,
      context: context,
      quota: quota,
      queued: queued,
      readToken: token,
      acceptsImages: acceptsImages,
      branch: _branch,
      commands: commands,
    );
  }

  /// The session agent's slash commands, for a desktop to complete; null
  /// for a phone. Only their names, descriptions and argument hints go.
  List<LinkCommand>? _sessionCommands() {
    if (!desktop) return null;
    final source = session.commands;
    if (!identical(source, _commandSource)) {
      _commandSource = source;
      _commands = List.unmodifiable([
        for (final command in source)
          if (command.name.isNotEmpty)
            LinkCommand(
              name: command.name,
              description: command.description,
              argumentHint: command.argumentHint,
            ),
      ]);
    }
    return _commands;
  }

  /// [usage] as the phone reads it (see [LinkSessionUpdate.context]).
  static Map<String, Object?>? _context(ContextUsage? usage) {
    if (usage == null || usage.window <= 0) return null;
    final parts = <String, int>{};
    for (final segment in usage.segments) {
      if (segment.kind != ContextKind.used || segment.tokens <= 0) continue;
      final part = ContextUsagePanel.partOf(segment.label) ?? segment.label;
      parts[part] = (parts[part] ?? 0) + segment.tokens;
    }
    return {
      'window': usage.window,
      'used': usage.used,
      if (parts.isNotEmpty)
        'parts': [
          for (final MapEntry(:key, :value) in parts.entries)
            {'part': key, 'tokens': value},
        ],
      'compactAt': ?usage.detail?.autoCompactAt,
    };
  }

  /// [goal] as the phone reads it (see [LinkSessionUpdate.goal]).
  static Map<String, Object?>? _goal(KernelGoal? goal) => switch (goal) {
    null => null,
    final goal => {
      'condition': goal.condition,
      'state': goal.state.name,
      if (goal.checks > 0) 'checks': goal.checks,
      'reason': ?goal.lastReason,
      'setAt': ?goal.setAt?.millisecondsSinceEpoch,
      'duration': ?goal.duration?.inMilliseconds,
      'tokens': ?goal.tokens,
    },
  };

  /// Moves [_from] along with the items put before the session's first
  /// (the phone's own first is still the same one).
  void _syncFrom() {
    final moved = session.prependedCount - _prependedSeen;
    _prependedSeen = session.prependedCount;
    if (window != null) _from += moved;
  }

  /// Up to [count] items before the phone's first, oldest first, read from
  /// the history first if the session has no more in memory.
  Future<Map<String, Object?>> earlier(int count) async {
    if (window == null) {
      throw const LinkRemoteException('bad', 'Not opened with a window');
    }
    while (_preparing != null) {
      await _preparing;
    }
    if (_disposed) return {'items': const [], 'earlier': false};
    _syncFrom();
    if (_from == 0 && session.hasEarlierHistory) await session.loadEarlier();
    if (_disposed) return {'items': const [], 'earlier': false};
    _syncFrom();
    final previewCount = math.min(math.max(count, 0), _from);
    await _warmImagesInRange(_from - previewCount, _from);
    while (_preparing != null) {
      await _preparing;
    }
    if (_disposed) return {'items': const [], 'earlier': false};
    // No await from here on: no update comes between taking the items and
    // telling of them.
    _syncFrom();
    final n = math.min(math.max(count, 0), _from);
    final items = [for (var i = _from - n; i < _from; i++) session.itemAt(i)];
    final json = [for (final item in items) _encode(item)];
    _sent = [...items, ..._sent];
    _sentEncoded = [...json, ..._sentEncoded];
    _from -= n;
    return {'items': json, 'earlier': _from > 0 || session.hasEarlierHistory};
  }

  /// Those running, and the commands that ended, for their output.
  List<LinkTask> _tasks() {
    final tasks = <String, KernelTask>{
      for (final task in session.tasks ?? const <KernelTask>[]) task.id: task,
      for (final task in session.terminalTasks) task.id: task,
    };
    return [
      for (final task in tasks.values)
        LinkTask(
          id: task.id,
          kind: task.kind.name,
          description: task.description,
          status: task.status.name,
          startedAt: task.startedAt,
          toolUseId: task.toolUseId,
          command: task.kind == KernelTaskKind.command
              ? session.commandOf(task.toolUseId)
              : null,
          summary: task.summary,
          output: task.outputFile != null,
          stoppable: session.canStopTask(task),
        ),
    ];
  }

  Map<String, Object?> _change(FileChange change) {
    final path = pathOf(change.path) ?? change.path;
    return {
      // POSIX on the phone, whatever the desktop.
      'path': path.replaceAll(r'\', '/'),
      'added': change.added,
      'removed': change.removed,
      if (change.kind != FileChangeKind.modified) 'kind': change.kind.name,
      if (change.binary) 'binary': true,
      if (!change.tracked) 'tracked': false,
      if (change.conflict) 'conflict': true,
    };
  }

  List<LinkChoice> _choices() {
    LinkChoice? of(String kind, KernelChoice? choice, {String? kernel}) =>
        switch (choice) {
          final choice? => LinkChoice(
            kind: kind,
            selected: choice.selected.id,
            options: [
              for (final option in choice.options)
                _option(
                  option,
                  qoderFactor: desktop && kind == 'model'
                      ? quota?.modelFactor(session, option.id)
                      : null,
                ),
            ],
            kernel: kernel,
          ),
          null => null,
        };
    final model = session.models;
    return [
      ?of('model', model),
      ?of('mode', session.modes),
      ?of('permission', session.permissions, kernel: session.kernel.id),
      if (model != null)
        for (final setting in session.modelSettings(model.selected.id))
          if (setting.kind case final kind?)
            LinkChoice(
              kind: kind.name,
              selected: setting.selected?.id,
              options: [for (final option in setting.options) _option(option)],
            ),
    ];
  }

  static LinkOption _option(KernelOption option, {num? qoderFactor}) =>
      LinkOption(
        id: option.id,
        label: option.label,
        description: option.description,
        group: option.group?.id,
        groupLabel: option.group?.label,
        caution: option.caution,
        qoderFactor: qoderFactor,
      );

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _qoderPoll?.cancel();
    _branchPoll?.cancel();
    _workPath?.dispose();
    if (_listening) {
      _listening = false;
      session.removeListener(_sessionChanged);
      quota?.changes.removeListener(_quotaChanged);
    }
    if (_attached) {
      _attached = false;
      session.detach();
    }
    _encodedItems.clear();
    _itemDigests.clear();
  }
}

// --- Serialization caches & isolate offload --------------------------------

const _isolateBytesThreshold = 64 * 1024;
const _isolateJsonThreshold = 64 * 1024;

int _isolateOffloadCount = 0;

final _base64Cache = _Base64Cache();

final _placeholderImage = ImageAttachment(bytes: Uint8List(0), mediaType: '');
const _placeholderChild = LiveStatusItem('');

/// Bounded weak-keyed base64 cache for immutable pictures: avoids repeating
/// [base64Encode] across updates/reopens while automatically letting GC
/// reclaim closed conversations' pictures and capping active memory. By the
/// picture ([PictureBytes]), its bytes being in memory only while used; by
/// the bytes themselves for those of no conversation.
class _Base64Cache {
  static const _maxEntries = 64;
  static const _maxChars = 24 * 1024 * 1024;
  static const _maxSingleChars = 8 * 1024 * 1024;

  Expando<String> _entries = Expando<String>('link base64');
  final Queue<(WeakReference<Object>, int)> _order = Queue();
  int _chars = 0;
  int encodeCount = 0;

  String? lookup(PictureBytes picture) => _entries[picture];

  String encodeSync(PictureBytes picture) {
    if (_entries[picture] case final cached?) return cached;
    encodeCount++;
    final encoded = base64Encode(picture.now);
    _store(picture, encoded);
    return encoded;
  }

  Future<String> encodeAsync(Uint8List bytes) async {
    if (_entries[bytes] case final cached?) return cached;
    encodeCount++;
    final encoded = await _encodeBytesAsync(bytes);
    _store(bytes, encoded);
    return encoded;
  }

  Future<void> warm(List<PictureBytes> pictures) async {
    final uncached = <PictureBytes>[];
    final missing = <Uint8List>[];
    var totalBytes = 0;
    for (final picture in pictures) {
      if (_entries[picture] != null) continue;
      uncached.add(picture);
      missing.add(picture.inMemory ?? await picture.load());
      totalBytes += picture.length;
    }
    if (missing.isEmpty) return;
    encodeCount += missing.length;
    final List<String> encoded;
    if (totalBytes >= _isolateBytesThreshold) {
      _isolateOffloadCount++;
      encoded = await _encodeBase64BatchInIsolate(missing);
    } else {
      encoded = [for (final bytes in missing) base64Encode(bytes)];
    }
    for (var i = 0; i < missing.length; i++) {
      _store(uncached[i], encoded[i]);
    }
  }

  void _store(Object picture, String encoded) {
    if (_entries[picture] != null || encoded.length > _maxSingleChars) return;
    _entries[picture] = encoded;
    _order.addLast((WeakReference(picture), encoded.length));
    _chars += encoded.length;
    while (_order.length > _maxEntries || _chars > _maxChars) {
      final (ref, length) = _order.removeFirst();
      _chars -= length;
      if (ref.target case final target?) {
        _entries[target] = null;
      }
    }
  }

  void resetForTest() {
    _entries = Expando<String>('link base64');
    _order.clear();
    _chars = 0;
    encodeCount = 0;
  }
}

Future<List<String>> _encodeBase64BatchInIsolate(List<Uint8List> batch) =>
    Isolate.run(() => [for (final bytes in batch) base64Encode(bytes)]);

Future<List<String>> _computeDigestsInIsolate(
  List<Map<String, Object?>> items,
) => Isolate.run(() => [for (final json in items) linkDigest(json)]);

Future<(LinkSessionSlimmer, Map<String, Object?>)> _slimEncodeInIsolate(
  LinkSessionSlimmer slimmer,
  LinkSessionUpdate update,
  bool full,
  Object? before,
) => Isolate.run(() {
  final wire = slimmer.encode(update, full: full, before: before);
  return (slimmer, wire);
});

Future<String> _encodeBytesAsync(Uint8List bytes) {
  if (bytes.length < _isolateBytesThreshold) {
    return Future.value(base64Encode(bytes));
  }
  _isolateOffloadCount++;
  return Isolate.run(() => base64Encode(bytes));
}

Future<Uint8List> _decodeBytesAsync(String data) {
  if (data.length < _isolateBytesThreshold) {
    return Future.value(base64Decode(data));
  }
  _isolateOffloadCount++;
  return Isolate.run(() => base64Decode(data));
}

List<Map<String, Object?>> _encodeImagesCached(List<ImageAttachment> images) =>
    [
      for (final image in images)
        {
          'data': _base64Cache.encodeSync(image.picture),
          'type': image.mediaType,
          'name': ?image.name,
          'n': ?image.number,
        },
    ];

bool _hasImages(Iterable<ChatItem> items) {
  for (final item in items) {
    switch (item) {
      case UserMessageItem(:final images) when images.isNotEmpty:
        return true;
      case ToolCallItem(:final images, :final status)
          when images.isNotEmpty && status != ToolStatus.failed:
        return true;
      case AgentItem(:final children) when _hasImages(children):
        return true;
      default:
        break;
    }
  }
  return false;
}

void _collectUncachedImages(
  ChatItem item,
  Set<PictureBytes> seen,
  List<PictureBytes> out,
) {
  void addAll(List<ImageAttachment> images) {
    for (final image in images) {
      final picture = image.picture;
      if (_base64Cache.lookup(picture) == null && seen.add(picture)) {
        out.add(picture);
      }
    }
  }

  switch (item) {
    case UserMessageItem(:final images):
      addAll(images);
    case ToolCallItem(:final images, :final status)
        when status != ToolStatus.failed:
      addAll(images);
    case AgentItem(:final children):
      for (final child in children) {
        _collectUncachedImages(child, seen, out);
      }
    default:
      break;
  }
}

/// Encodes [item] identically to [ChatCodec.encode] (including map key order),
/// substituting cached base64 strings for any [ImageAttachment]s so unchanged
/// image bytes are never re-encoded.
Map<String, Object?> _encodeItemWithCachedImages(
  ChatItem item,
  String Function(String id) session,
) {
  switch (item) {
    case UserMessageItem(:final images) when images.isNotEmpty:
      final encoded = ChatCodec.encode(
        UserMessageItem(
          text: item.text,
          queued: item.queued,
          images: [_placeholderImage],
          worked: item.worked,
          usage: item.usage,
          stopped: item.stopped,
          sentAt: item.sentAt,
          finishedAt: item.finishedAt,
          fromAgent: item.fromAgent,
          fromSession: item.fromSession,
        ),
        session: session,
      );
      encoded['images'] = _encodeImagesCached(images);
      return encoded;
    case ToolCallItem(:final images, :final status)
        when images.isNotEmpty && status != ToolStatus.failed:
      final encoded = ChatCodec.encode(
        ToolCallItem(
          kind: item.kind,
          target: item.target,
          detail: item.detail,
          path: item.path,
          results: item.results,
          label: item.label,
          status: item.status,
          output: item.output,
          tool: item.tool,
          callId: item.callId,
          input: item.input,
          images: [_placeholderImage],
          imageFiles: item.imageFiles,
        ),
        session: session,
      );
      encoded['images'] = _encodeImagesCached(images);
      return encoded;
    case AgentItem(:final children) when _hasImages(children):
      final encoded = ChatCodec.encode(
        AgentItem(
          description: item.description,
          id: item.id,
          agentType: item.agentType,
          prompt: item.prompt,
          status: item.status,
          tokens: item.tokens,
          toolUses: item.toolUses,
          lastTool: item.lastTool,
          activity: item.activity,
          startedAt: item.startedAt,
          duration: item.duration,
          model: item.model,
          children: const [_placeholderChild],
          result: item.result,
          background: item.background,
          ranBefore: item.ranBefore,
        ),
        session: session,
      );
      encoded['children'] = [
        for (final child in children)
          _encodeItemWithCachedImages(child, session),
      ];
      return encoded;
    default:
      return ChatCodec.encode(item, session: session);
  }
}

/// Structural equality for JSON-shaped trees ([Map], [List], primitives),
/// matching `jsonEncode` semantics (distinguishing `int` from `double`) with
/// an [identical] fast path and zero allocations.
bool _jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is num && b is num) {
    return (a is int) == (b is int) && a == b;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final MapEntry(:key, :value) in a.entries) {
      if (!b.containsKey(key) || !_jsonEquals(value, b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// Rough serialized size of JSON-shaped [value], stopping once [limit] is hit.
int _estimateJsonSize(Object? value, {int limit = _isolateJsonThreshold}) {
  if (value == null || value is bool) return 5;
  if (value is num) return 8;
  if (value is String) return value.length + 2;
  var total = 2;
  if (value is List) {
    for (final element in value) {
      total += _estimateJsonSize(element, limit: limit - total) + 1;
      if (total >= limit) return total;
    }
    return total;
  }
  if (value is Map) {
    for (final MapEntry(:key, :value) in value.entries) {
      total += (key is String ? key.length + 3 : 8);
      if (total >= limit) return total;
      total += _estimateJsonSize(value, limit: limit - total) + 1;
      if (total >= limit) return total;
    }
    return total;
  }
  return 16;
}

bool _shouldOffloadSlim(LinkSessionUpdate update, Object? before) {
  var total = 0;
  bool add(Object? value) {
    total += _estimateJsonSize(value, limit: _isolateJsonThreshold - total);
    return total >= _isolateJsonThreshold;
  }

  if (update.queued != null && add(update.queued)) return true;
  if (update.interaction != null && add(update.interaction)) return true;
  if (update.changes.isNotEmpty && add(update.changes)) return true;
  if (before != null) {
    if (add(before)) return true;
    if (update.items.isNotEmpty && add(update.items.first)) return true;
  }
  return false;
}

/// A task's output the phone watches: looked at every so often, and what
/// was added sent ([LinkEvents.output]); all of its tail again when it was
/// cut, or more came at once than the phone keeps.
@visibleForTesting
class OutputWatch {
  OutputWatch({
    required this.session,
    required this.task,
    required String text,
    required this.read,
    required this.emit,
    required Duration every,
  }) : _length = text.length,
       _end = text.substring(math.max(0, text.length - 64)) {
    _timer = Timer.periodic(every, (_) => unawaited(_look()));
  }

  final String session;
  final String task;
  final Future<String?> Function() read;
  final void Function(LinkOutput output) emit;
  late final Timer _timer;

  /// How much of it the phone has.
  int _length;

  /// The end of what the phone has, to tell more added from it rewritten.
  String _end;
  bool _looking = false;
  bool _disposed = false;

  Future<void> _look() async {
    if (_looking || _disposed) return;
    _looking = true;
    try {
      final text = await read();
      if (text == null || _disposed || text.length == _length) return;
      final follows =
          text.length > _length &&
          text.substring(_length - _end.length, _length) == _end;
      final added = follows ? text.length - _length : null;
      if (added != null && added <= LinkLimits.output) {
        emit(
          LinkOutput(
            session: session,
            task: task,
            offset: text.length,
            text: text.substring(_length),
          ),
        );
      } else {
        emit(
          LinkOutput(
            session: session,
            task: task,
            offset: text.length,
            text: WorkspaceBridge._tail(text),
            reset: true,
          ),
        );
      }
      _length = text.length;
      _end = text.substring(math.max(0, text.length - 64));
    } finally {
      _looking = false;
    }
  }

  void dispose() {
    _disposed = true;
    _timer.cancel();
  }
}
