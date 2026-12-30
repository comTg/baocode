import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:bao_remote/client.dart' show SshServer;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show TextSelection;
import 'package:path/path.dart' as p;

import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../chat/kernel_handoff.dart';
import '../chat/composer/composer_draft.dart';
import '../chat/composer/composer_embeds.dart'
    show
        ComposerImageEmbed,
        composerContentFromOps,
        hasNonWhitespace,
        offloadComposerContent;
import '../chat/mock_conversation.dart';
import '../chat/resume_after_reset.dart';
import '../icons/emoji_sheet.dart';
import '../icons/icon_library.dart';
import '../icons/project_icon.dart';
import '../kernel/agent_kernel.dart';
import '../kernel/codex/codex_agent_setting.dart';
import '../kernel/kernel_registry.dart';
import '../kernel/kernel_types.dart';
import '../l10n/l10n.dart';
import '../models/model_provider.dart' show parseModelRef;
import '../models/model_providers.dart';
import '../theme/workbench_theme.dart' show ColorThemeStorage;
import '../remote/remote_location.dart';
import '../remote/ssh_host.dart' show SshHostState, SshHosts;
import '../settings/user_settings.dart' show UserSettings;
import 'agent_title.dart';
import 'chat_grid.dart';
import 'editor_launcher.dart';
import 'preference_store.dart';
import 'project_workspace.dart';
import 'temp_folder_stub.dart' if (dart.library.io) 'temp_folder_io.dart';
import 'welcome.dart';

/// The arrangement of the project and its conversation in the window.
enum WorkspaceLayout { chat, ide }

/// A directory agents work in: on this machine, or on a host reached over
/// SSH ([host]), its [path] then a location (see [RemoteLocation]).
class Project {
  const Project(this.name, this.path);

  factory Project.at(String path) {
    if (RemoteLocation.isRemote(path)) {
      return Project(RemoteLocation.nameOf(path), path);
    }
    // The folder's own name, on either separator (Windows paths come with
    // backslashes).
    final name = p.basename(path);
    return Project(name.isEmpty ? path : name, path);
  }

  final String name;

  /// Where it is: its folder's path here, or its location on a remote host.
  final String path;

  /// The remote host it is on; null for this machine.
  String? get host => RemoteLocation.hostOf(path);

  /// Its folder's path on its host.
  String get root => RemoteLocation.pathOf(path);

  @override
  bool operator ==(Object other) => other is Project && other.path == path;

  @override
  int get hashCode => path.hashCode;
}

/// How [Workspace.relocateProject] went.
enum ProjectRelocation {
  moved,

  /// One of its agents works, or shows in a window of its own.
  busy,

  /// Its sessions could not be moved, or it cannot be (a remote project's,
  /// a workspace).
  failed,
}

/// How the agents of a folder the app keeps for itself (a bot's) are set
/// up: what they are told and the tools they have, and the settings they
/// start with, over the user's. Such a folder is no project of the
/// sidebar's.
class AgentSetup {
  const AgentSetup({
    required this.workspace,
    this.settings = const {},
    this.kernel,
  });

  /// What its agents are told, and the tools they have: as it is when
  /// one starts.
  final KernelWorkspace Function() workspace;

  /// The kernel its new agents run on ([KernelDescriptor.id]), over the
  /// one the user picked last.
  final String? kernel;

  /// By [KernelChoiceKind]'s name.
  final Map<String, String> settings;
}

/// How the sidebar orders the projects not pinned: by their latest agent's
/// time, or as the user dragged them.
enum ProjectSort { recent, manual }

/// What an agent needs from the user, most urgent first.
enum ThreadStatus {
  /// Stopped on a question only the user can answer.
  needsInput,
  running,

  /// Finished while the user was looking at another agent.
  unread,
  idle,
}

/// One agent conversation in the sidebar. A kept session's conversation
/// is only read, and its kernel only started, once it is opened.
class AgentThread {
  AgentThread._({
    required this.project,
    required this._kernel,
    required this._open,
    required this.updatedAt,
    this.record,
    this._selectedKernel,
    this._title = '',
    this.pinned = false,
    this.archived = false,
    bool unread = false,
  }) : _seenSeq = unread ? -1 : 0,
       _wantsTitle = record == null && _title.isEmpty;

  /// Its project: replaced by one of the new name when a workspace is
  /// renamed.
  Project project;

  /// The kept session it continues, if any.
  final SessionRecord? record;

  final KernelDescriptor _kernel;
  final KernelDescriptor? _selectedKernel;
  final ChatSession Function() _open;
  ChatSession? _session;
  void Function(AgentThread thread)? _onOpened;

  /// The conversation, opened (and its history read) on first use.
  ChatSession get session {
    final session = _session;
    if (session != null) return session;
    final opened = _session = _open();
    _onOpened?.call(this);
    return opened;
  }

  bool get isOpen => _session != null;

  /// Its kept session was talked in elsewhere (in a terminal) since it was
  /// read here, its conversation idle: to be read anew (see
  /// [Workspace.reload]).
  bool get goneOnElsewhere => _goneOnElsewhere;
  bool _goneOnElsewhere = false;

  /// Since when its conversation here has been idle: what is said in its
  /// session after that is said elsewhere. Null while it runs.
  DateTime? _quietSince;

  /// Its session's id: none for a new agent until its first message. In a
  /// mixed chat, the first agent's, whichever runs it now (see [nativeId]).
  String? get id => (isOpen ? session.conversationId : null) ?? record?.id;
  String? get _id => id;

  /// The id the agent in use keeps its session under, as its CLI resumes
  /// it: in a mixed chat, that agent's own rather than [id], once it has
  /// one.
  String? get nativeId =>
      (isOpen ? session.sessionId : null) ??
      _handoffOf?.call(this)?.ids[kernel.id] ??
      id;

  /// The mixed chat it is, as the workspace keeps it while it is closed.
  KernelHandoff? Function(AgentThread thread)? _handoffOf;

  /// A new agent of this run that nothing was sent to, nor named.
  bool get untouched =>
      record == null &&
      _title.isEmpty &&
      isOpen &&
      session.itemCount == 0 &&
      !archived;

  /// Empty until the first message names it (or the user does).
  String _title;
  String get title => _title.isEmpty ? 'New Chat' : _title;

  /// Named yet: by its first message, or by the user.
  bool get titled => _title.isNotEmpty;

  /// [title] as shown: an untitled agent's in [l10n]'s language.
  String localizedTitle(AppLocalizations l10n) =>
      _title.isEmpty ? l10n.agentUntitled : _title;

  /// A title is still to be generated for it: a new agent's, until one is
  /// asked for or the user names it.
  bool _wantsTitle;

  /// The user named it: a title generated meanwhile is dropped.
  bool _named = false;

  /// Set up apart from the user's picks: what it is on is not what their
  /// next new agents start with (see [Workspace.pickFor]).
  bool _apart = false;

  /// Last time it started, stopped, or asked something.
  DateTime updatedAt;
  bool pinned;
  bool archived;

  /// When the latest non-interrupted turn finished in this run; null until
  /// a turn ends here.
  DateTime? get lastCompletedAt => _lastCompletedAt;
  DateTime? _lastCompletedAt;
  int _completedSeq = 0;

  /// Since when it has been waiting on the user ([ThreadStatus.needsInput]).
  DateTime? get needsInputSince => _needsInputSince;
  DateTime? _needsInputSince;

  /// The pending approval or question, without opening a closed session.
  InteractionRequest? get pendingInteraction => _session?.pendingInteraction;

  /// Whether a written plan awaits the user's go-ahead, without opening a
  /// closed session.
  bool get canStartPlan => _session?.canStartPlan ?? false;

  /// The last turn end the user has seen (see [ChatSession.lastTurnEndSeq]).
  int _seenSeq;

  /// A turn ended since the user last looked.
  bool get unread => (_session?.lastTurnEndSeq ?? 0) > _seenSeq;

  void _markSeen() => _seenSeq = _session?.lastTurnEndSeq ?? 0;

  KernelDescriptor get kernel => _session?.kernel ?? _selectedKernel ?? _kernel;

  ThreadStatus get status {
    final session = _session;
    // A plan awaiting and a pending request both wait on the user, and
    // are told of the same way: a turn that ended on its own (what the
    // agent did about a background subagent's report) still needs their
    // say-so to go on. Not before the turn that put the plan is over: it
    // runs till then.
    if (session?.pendingInteraction != null ||
        (session?.canStartPlan ?? false)) {
      return ThreadStatus.needsInput;
    }
    if (session?.isStreaming ?? false) return ThreadStatus.running;
    if (unread) return ThreadStatus.unread;
    return ThreadStatus.idle;
  }

  /// A subagent or a command still running in the background, the turn
  /// that started it over or not.
  bool get runsInBackground => _session?.tasks?.isNotEmpty ?? false;

  /// A subagent still running in the background: the agent takes up by
  /// itself what it comes back with. Not so a command, which may run on for
  /// good (a dev server).
  bool get runsSubagents =>
      _session?.tasks?.any((task) => task.kind == KernelTaskKind.agent) ??
      false;

  /// [status] as the lists show it: running too while something it started
  /// runs on in the background. What tells the user a turn ended (a
  /// notification, the window's attention) goes by [status].
  ThreadStatus get shownStatus => switch (status) {
    ThreadStatus.unread ||
    ThreadStatus.idle when runsInBackground => ThreadStatus.running,
    final status => status,
  };

  /// Lines added and removed by its pending file changes, if any.
  ({int added, int removed})? get diff {
    final changes = _session?.fileChanges ?? const [];
    if (changes.isEmpty) return null;
    return (
      added: changes.fold(0, (sum, change) => sum + change.added),
      removed: changes.fold(0, (sum, change) => sum + change.removed),
    );
  }

  /// What the sidebar shows of it, to tell when that changed.
  _Snapshot get _snapshot => (
    status: status,
    background: runsInBackground,
    subagents: runsSubagents,
    lastCompletedSeq: _completedSeq,
    title: title,
    diff: diff,
    kernel: kernel.id,
    mode: _session?.selected(KernelChoiceKind.mode),
    permission: _session?.selected(KernelChoiceKind.permission),
    permissionScope: _session?.permissionScope?.id,
    model: _session?.selected(KernelChoiceKind.model),
    effort: _session?.selected(KernelChoiceKind.effort),
    context: _session?.selected(KernelChoiceKind.context),
    fast: _session?.selected(KernelChoiceKind.fast),
  );
}

typedef _Snapshot = ({
  ThreadStatus status,
  bool background,
  bool subagents,
  int lastCompletedSeq,
  String title,
  ({int added, int removed})? diff,
  String kernel,
  String? mode,
  String? permission,
  String? permissionScope,
  String? model,
  String? effort,
  String? context,
  String? fast,
});

/// Projects and their agents. Any number of agents may run at once; the
/// sidebar shows which need attention.
///
/// The projects and past sessions are the ones the kernels keep
/// ([SessionCatalog]), plus folders opened this run. Only what the user
/// picks is kept here, in [preferences]: the kernel, mode, model and so
/// on new agents start with, and those of each agent.
class Workspace extends ChangeNotifier implements ColorThemeStorage {
  Workspace({
    List<Project> projects = const [],
    List<KernelDescriptor>? kernels,
    UserSettings? userSettings,
    PreferenceStore? preferences,
    PreferenceStore? drafts,
    IconLibrary? icons,
    this.titler,
    AppLocalizations Function()? l10n,
    this.workspaceDirectories = const ProjectWorkspaceDirectories(),
    ResumeAfterReset? resumes,
    this.welcome,
  }) : _projects = [...projects],
       resumes = resumes ?? ResumeAfterReset.current,
       icons = icons ?? IconLibrary(),
       l10n = l10n ?? (() => englishLocalizations),
       kernels = kernels ?? KernelRegistry.all,
       _preferredKernel = (kernels ?? KernelRegistry.all).first,
       _userSettings = userSettings,
       _store = preferences,
       _draftStore = drafts {
    // Explicitly injected runtimes without user settings are enabled for
    // standalone workspaces (e.g. previews and tests).
    _codexAgentEnabled = ValueNotifier(
      this.kernels.any((kernel) => kernel.id == _codexKernel) &&
          (userSettings == null
              ? kernels != null
              : CodexAgentSetting.enabled(userSettings[CodexAgentSetting.key])),
    );
    userSettings?.addListener(_codexAgentSettingChanged);
    this.icons
      ..onRemoved = _forgetIconImage
      ..addListener(notifyListeners);
  }

  /// Supported kernels, including ones needed to read kept conversations.
  final List<KernelDescriptor> kernels;

  final UserSettings? _userSettings;
  late final ValueNotifier<bool> _codexAgentEnabled;

  bool get codexAgentEnabled => _codexAgentEnabled.value;

  bool _enabled(KernelDescriptor kernel) =>
      kernel.id != _codexKernel || codexAgentEnabled;

  void _codexAgentSettingChanged() {
    final on =
        CodexAgentSetting.enabled(_userSettings?[CodexAgentSetting.key]) &&
        kernels.any((kernel) => kernel.id == _codexKernel);
    if (on == codexAgentEnabled) return;
    _codexAgentEnabled.value = on;
    notifyListeners();
    if (on) unawaited(_discoverCodexChats());
  }

  Future<void> _discoverCodexChats() async {
    if (_loading) await loaded;
    await _refreshing;
    if (!_disposed && codexAgentEnabled) await refresh();
  }

  /// Titles a new agent after its first message (images alone are titled
  /// after their file, see [agentImageTitle]); without it, the first
  /// message's first line stays its title.
  final AgentTitler? titler;

  /// The agents stopped at the usage limit, to go on once it resets: this
  /// continues them, once the agents are listed.
  final ResumeAfterReset resumes;

  /// The strings of the app's language, for the titles given here: they
  /// are kept with the session, so are in the language of when given.
  final AppLocalizations Function() l10n;

  /// What a new user is set up with, the first time: a folder to work in
  /// and the demo conversation there (see [_welcomeNew]). None, nothing.
  final Welcome? welcome;

  List<Project> get projects => List.unmodifiable(_projects);
  final List<Project> _projects;

  /// The agents, but those about to be deleted ([deleteLater]).
  List<AgentThread> get threads => List.unmodifiable(
    _deleting.isEmpty
        ? _threads
        : _threads.where((t) => !_deleting.contains(t)),
  );
  final List<AgentThread> _threads = [];

  /// The open agent, the one focused where several show; null only while
  /// there is no project yet.
  AgentThread? get current => _selected;
  AgentThread get selected => _selected!;
  AgentThread? _selected;

  /// The agents shown side by side, [current] one of them. It changes
  /// through [select], [openBeside], [openInPlaceOf] and [closePane]; only
  /// its lines are the view's to move.
  ChatGrid<AgentThread> get grid => _grid;
  final ChatGrid<AgentThread> _grid = ChatGrid();

  bool _loading = false;
  bool get loading => _loading;

  /// Completes once [load] has listed what the kernels keep.
  Future<void> get loaded => _loaded.future;
  final _loaded = Completer<void>();

  // --- Loading -------------------------------------------------------------

  /// Lists the projects and sessions the kernels keep, then opens a new
  /// agent in the most recent project.
  Future<void> load() async {
    _loading = true;
    notifyListeners();
    unawaited(icons.load());
    await (_restoring = _restore());
    var complete = true;
    final listed = <String>{};
    // The native sessions listed, by kernel and id; the kernels that listed
    // some (a CLI not found lists none, and does not fail).
    final listedSessions = <(String, String)>{};
    final listing = <String>{};
    for (final kernel in kernels) {
      final catalog = kernel.catalog;
      if (catalog == null) continue;
      if (!_enabled(kernel)) {
        complete = false;
        continue;
      }
      final List<ProjectRecord> records;
      try {
        records = await catalog.projects();
      } on Object {
        complete = false;
        continue;
      }
      if (!_enabled(kernel)) {
        complete = false;
        continue;
      }
      if (records.any((record) => record.sessions.isNotEmpty)) {
        listing.add(kernel.id);
      }
      for (final record in records) {
        listed.add(record.path);
        final project = _project(record.path);
        for (final session in record.sessions) {
          listedSessions.add((kernel.id, session.id));
          _addKept(kernel, project, session);
        }
      }
    }
    _keepHandoffs(listedSessions, listing);
    _separateLegacyCodexChoices();
    // Listed though nothing was asked there yet, nor is its folder opened.
    for (final workspace in _workspaces.values) {
      _project(workspace.path);
    }
    final remoteToList = <Project>[];
    for (final folder in _folders) {
      if (listed.contains(folder)) continue;
      final project = _project(folder);
      // A remote project's sessions are its host's: no catalog lists them
      // with this machine's, so they are asked for there (not waited for).
      // Not one taken off the sidebar (its host removed, say): that would
      // connect, and ask to sign in, at each start; listed once back.
      if (!RemoteLocation.isRemote(folder)) continue;
      if (isHidden(project)) {
        _unlisted.add(folder);
      } else {
        remoteToList.add(project);
      }
    }
    final demo = await _welcomeNew();
    // Only once all were read: what one failed to list is not gone. Nor
    // while remote projects' sessions are still to be listed (or cannot
    // be, their host away): what is kept of those must stay.
    if (complete && !_folders.any(RemoteLocation.isRemote)) {
      _forgetGone(listed);
    }
    _loading = false;
    if (!_loaded.isCompleted) _loaded.complete();
    for (final folder in {?_ideFolder, ..._windowFolders}) {
      _ensureIdeChat(folder);
    }
    _restoreChatView();
    if (!_disposed) resumes.resume = _resumeAfterReset;
    if (_selected == null && demo != null) {
      select(demo);
    } else if (_selected == null && _projects.isNotEmpty) {
      create();
    } else {
      notifyListeners();
    }
    // Trigger background remote session listing only after the active view /
    // selected project is restored, and only for hosts currently shown in the
    // sidebar or open in a window/pane. Other remote hosts stay idle in
    // `_unlisted` until the user switches to them, avoiding simultaneous
    // startup connections against shared jump hosts.
    final openFolders = {
      ?_ideFolder,
      ..._windowFolders,
      ?_selected?.project.path,
    };
    for (final project in remoteToList) {
      if (listsHost(project.host) || openFolders.contains(project.path)) {
        unawaited(_listKept(project));
      } else {
        _unlisted.add(project.path);
      }
    }
  }

  /// Whether a user was set up yet ([welcome]): once, the first time no
  /// project was listed; never for one that had some.
  bool _welcomed = false;

  /// The demo conversation's folder and when it was first shown, while it
  /// is listed (till deleted).
  ({String folder, DateTime at})? _welcomeDemo;

  /// The first time nothing is listed: [welcome]'s folder opened, and the
  /// demo conversation in it. It is listed after as a kept one is, till
  /// deleted; the one shown, the first time.
  Future<AgentThread?> _welcomeNew() async {
    final welcome = this.welcome;
    if (welcome == null) return null;
    var first = false;
    if (!_welcomed) {
      _welcomed = true;
      if (_projects.isEmpty) {
        final folder = await welcome.folder();
        _welcomeDemo = (folder: folder, at: DateTime.now());
        _openProject(folder);
        first = true;
      }
      _save();
    }
    if (_welcomeDemo case (:final folder, :final at)) {
      final demo = await _addDemo(welcome, folder, at);
      if (first) return demo;
    }
    return null;
  }

  /// Opens the demo conversation, to play from the start: listed again if
  /// it was deleted, in the folder it was in, else [welcome]'s.
  Future<void> showWelcomeDemo() async {
    final welcome = this.welcome;
    if (welcome == null) return;
    var demo = _threads
        .where((thread) => thread.record?.id == WelcomeDemo.sessionId)
        .firstOrNull;
    if (demo == null) {
      final folder = _welcomeDemo?.folder ?? await welcome.folder();
      final at = DateTime.now();
      _welcomeDemo = (folder: folder, at: at);
      _removed.remove((
        folder,
        KernelRegistry.claudeCode.id,
        WelcomeDemo.sessionId,
      ));
      _openProject(folder);
      _save();
      demo = await _addDemo(welcome, folder, at);
    }
    if (demo == null || _disposed) return;
    // Played already: from the start again.
    if (canReload(demo)) reload(demo);
    select(demo);
  }

  /// Lists the demo conversation, in [folder]: its note written there for
  /// it, read as Claude Code's sessions are; played as it opens.
  Future<AgentThread?> _addDemo(
    Welcome welcome,
    String folder,
    DateTime at,
  ) async {
    final kernel = kernels
        .where((kernel) => kernel.id == KernelRegistry.claudeCode.id)
        .firstOrNull;
    if (kernel == null ||
        _removed.contains((folder, kernel.id, WelcomeDemo.sessionId))) {
      return null;
    }
    final demo = await welcome.demo(folder, l10n().localeName);
    if (demo == null || _disposed) return null;
    final project = _project(folder);
    _addKept(
      welcomeKernel(kernel, demo.recording),
      project,
      SessionRecord(
        id: WelcomeDemo.sessionId,
        title: l10n().welcomeDemoTitle,
        updatedAt: at,
        cwd: folder,
        path: demo.path,
      ),
      // Played as it opens, after its note; again to whatever is sent.
      opened: (session) {
        session.healthAs = (health) =>
            welcomeHealth(health, note: l10n().welcomeDemoNoModel);
        void play() {
          if (session.loadingHistory) return;
          session.removeListener(play);
          // Not from within the kernel's own event, as it is told.
          scheduleMicrotask(
            () => session.send(ComposerMessage(text: demo.recording.prompt)),
          );
        }

        session.addListener(play);
        play();
      },
    );
    return _threads
        .where((thread) => thread.record?.id == WelcomeDemo.sessionId)
        .firstOrNull;
  }

  Future<void>? _refreshing;

  /// Picks up sessions the kernels kept since [load] (e.g. ones started in
  /// a terminal). What is listed stays as it is, except one talked in
  /// elsewhere while idle: it is read anew right away (see [reload]).
  Future<void> refresh() =>
      _refreshing ??= _refresh().whenComplete(() => _refreshing = null);

  Future<void> _refresh() async {
    if (_loading) return;
    final before = _threads.length;
    var goneOn = false;
    for (final kernel in kernels) {
      if (!_enabled(kernel)) continue;
      final List<ProjectRecord> records;
      try {
        records = await kernel.catalog?.projects() ?? const [];
      } on Object {
        continue;
      }
      if (_disposed) return;
      if (!_enabled(kernel)) continue;
      for (final record in records) {
        final known = _projects.any((project) => project.path == record.path);
        final project = _project(record.path);
        if (!known) {
          // Newest first, like the kept projects.
          _projects
            ..remove(project)
            ..insert(0, project);
        }
        for (final session in record.sessions) {
          if (_noteGoneOn(kernel, project, session)) goneOn = true;
          _addKept(kernel, project, session);
        }
      }
    }
    if (_threads.length != before || goneOn) notifyListeners();
    _reloadGoneOn();
  }

  /// Reads anew the ones talked in elsewhere since they were read here, as
  /// they are come to, not left for the user to ask for (a reload notifies
  /// itself; the threads are only swapped, not moved).
  void _reloadGoneOn() {
    for (final thread in [..._threads]) {
      if (thread._goneOnElsewhere && canReload(thread)) reload(thread);
    }
  }

  /// When each open conversation's kept file was last seen changed (see
  /// [refreshIfChanged]).
  final Expando<Map<String, DateTime>> _seenModified = Expando();

  /// [refresh], only once an open conversation's kept file changed since it
  /// was last looked at and since its agent went quiet, as [modified] tells
  /// (null for none): cheap enough to ask every so often, where [refresh]
  /// reads every kept session. The file is written to besides what is said
  /// (titles, the last prompt), so [refresh] still tells whether it was.
  Future<void> refreshIfChanged(
    Future<DateTime?> Function(String path) modified,
  ) async {
    if (_loading) return;
    var changed = false;
    for (final thread in [..._threads]) {
      final quiet = thread._quietSince;
      if (!thread.isOpen || quiet == null) continue;
      final paths = {
        ?thread.record?.path,
        for (final record
            in thread.session.handoff?.records.values ??
                const <SessionRecord>[])
          ?record.path,
      };
      final seen = _seenModified[thread] ??= {};
      for (final path in paths) {
        final at = await modified(path);
        if (at == null || at == seen[path]) continue;
        seen[path] = at;
        if (at.isAfter(quiet.add(_ownMessageLag))) changed = true;
      }
    }
    if (changed) {
      await refresh();
    } else {
      // Noted while its agent was at work: read anew once it is done.
      _reloadGoneOn();
    }
  }

  /// A message of the conversation's own may be timed a moment after its
  /// turn is seen to end.
  static const _ownMessageLag = Duration(seconds: 5);

  /// Notes the conversation of [record] that was talked in elsewhere since
  /// it was read here (see [AgentThread.goneOnElsewhere]); whether one
  /// newly was.
  bool _noteGoneOn(
    KernelDescriptor kernel,
    Project project,
    SessionRecord record,
  ) {
    var noted = false;
    for (final thread in _threads) {
      final history = _handoffOf(thread);
      final matches = history == null
          ? thread.kernel.id == kernel.id && thread.record?.id == record.id
          : history.ids[kernel.id] == record.id && history.cwd == project.path;
      if (!matches ||
          thread.project.host != project.host ||
          thread._goneOnElsewhere) {
        continue;
      }
      final quiet = thread._quietSince;
      if (thread.isOpen &&
          quiet != null &&
          record.updatedAt.isAfter(quiet.add(_ownMessageLag))) {
        thread._goneOnElsewhere = true;
        noted = true;
      }
    }
    return noted;
  }

  /// Whether [thread]'s kept session can be read anew now: not while its
  /// agent is at work or waits on the user, what they would lose.
  bool canReload(AgentThread thread) =>
      !_disposed &&
      (thread.record != null || _handoffOf(thread) != null) &&
      thread.isOpen &&
      _threads.contains(thread) &&
      !thread.session.atWork &&
      thread.session.queued.isEmpty &&
      !thread.runsInBackground &&
      thread.session.pendingInteraction == null;

  /// Reads [thread]'s kept session anew, in its place: what was said in it
  /// elsewhere since it was read here (gone on with in a terminal) shows.
  /// Asked for by the sidebar's reload button, and by [refresh] once it
  /// notes the conversation went on elsewhere while the agent was idle.
  /// The thread stays the same, its marks, draft and place with it; only
  /// its conversation is opened again, the one before stopped.
  void reload(AgentThread thread) {
    if (!canReload(thread)) return;
    final was = thread.session;
    // What is typed and not yet saved goes on in the conversation read anew
    // (none where it was never typed in, e.g. followed from the phone).
    if (was.draft.content != null) _draftChanged(thread);
    if (_listeners.remove(thread) case final listener?) {
      was.removeListener(listener);
    }
    thread._session = null;
    thread._goneOnElsewhere = false;
    // A mixed chat may have started empty here, then picked another root.
    if (was.handoff case final history?) {
      final root = kernels.firstWhere((d) => d.id == history.root);
      thread._session = _openKept(root, history.recordFor(history.root)!);
      _listen(thread);
    } else {
      thread.session;
    }
    was
      ..stop()
      ..dispose();
    notifyListeners();
  }

  /// Opens [path] as a project (if not yet) and a new agent in it.
  Future<AgentThread> openFolder(String path) async =>
      create(project: _openProject(path));

  /// Has [thread], a new agent nothing was sent to yet, work in [path]
  /// instead: a new agent there (an untouched one reused) takes its pane,
  /// and it goes. [path] is opened as a project if it was not one. What is
  /// typed goes along: the project is often picked after it.
  AgentThread moveNew(AgentThread thread, String path) {
    final project = _openProject(path);
    if (project == thread.project || !_threads.contains(thread)) {
      return thread;
    }
    // Into its pane: the focused one is what [create] shows the new in.
    if (_grid.contains(thread)) _focus(thread);
    final moved = create(project: project);
    final draft = thread.session.draft;
    if (draft.content?.trim().isNotEmpty ?? false) {
      moved.session.draft.save(draft.content!, draft.selection, draft.images);
    }
    if (_isUntouched(thread)) _discard(thread);
    return moved;
  }

  /// [path]'s project, listed first if it was not; the sessions kept there
  /// follow once read (see [_listKept]).
  Project _openProject(String path) {
    // Opened again: listed again.
    _unhide(path);
    final known = _projects.any((project) => project.path == path);
    final project = _project(path);
    if (!known) {
      // Newest first, like the kept projects.
      _projects
        ..remove(project)
        ..insert(0, project);
      // Listed again next run, if no kernel keeps a session there by then.
      if (!_folders.contains(path)) {
        _folders.add(path);
        _save();
      }
      if (project.host case final host? when !_sshHosts.contains(host)) {
        _sshHosts.add(host);
        _save();
      }
      unawaited(_listKept(project));
    } else if (inTempFolder(path) && !_folders.contains(path)) {
      // Kept by Claude Code but off the sidebar until opened (see
      // [isHidden]): opened now.
      _folders.add(path);
      _save();
      notifyListeners();
    }
    return project;
  }

  /// Lists the sessions the kernels keep in [project]. Not waited for: to
  /// find them, Claude Code's are all read, which may take a while.
  Future<void> _listKept(Project project) async {
    final before = _threads.length;
    for (final kernel in kernels) {
      if (!_enabled(kernel)) continue;
      final List<SessionRecord> sessions;
      try {
        sessions = await kernel.catalog?.sessionsIn(project.path) ?? const [];
      } on Object {
        // Its host out of reach: listed once it is reached.
        if (project.host case final host?) _listWhenReached(host, project);
        continue;
      }
      if (_disposed) return;
      if (!_enabled(kernel)) continue;
      for (final session in sessions) {
        _addKept(kernel, project, session);
      }
    }
    if (_threads.length != before) notifyListeners();
  }

  /// Remote projects whose sessions were not asked for, being off the
  /// sidebar as the app started: asked for once listed again ([_unhide]).
  final Set<String> _unlisted = {};

  /// The listeners of the hosts that could not be reached to list their
  /// projects' sessions, by project.
  final Map<String, VoidCallback> _unreached = {};

  /// Lists [project]'s sessions once [host] is connected.
  void _listWhenReached(String host, Project project) {
    if (_disposed || _unreached.containsKey(project.path)) return;
    final ssh = SshHosts.instance[host];
    void listener() {
      if (ssh.state != SshHostState.connected) return;
      ssh.removeListener(listener);
      _unreached.remove(project.path);
      if (!_disposed) unawaited(_listKept(project));
    }

    _unreached[project.path] = listener;
    ssh.addListener(listener);
  }

  /// Lists [project], first, kept for the next run (see [_folders]).
  void _listProject(Project project) {
    _unhide(project.path);
    _projects
      ..remove(project)
      ..insert(0, project);
    if (!_folders.contains(project.path)) _folders.add(project.path);
    _save();
  }

  Project _project(String path) {
    for (final project in _projects) {
      if (project.path == path) return project;
    }
    final project = _projectNamed(path);
    _projects.add(project);
    return project;
  }

  /// [path]'s project: a workspace's of that name, or its folder's, named
  /// as the user named it, else after the folder.
  Project _projectNamed(String path) => switch (_workspaces[path]) {
    final workspace? => Project(workspace.name, path),
    null => switch (_projectNames[path]) {
      final name? => Project(name, path),
      null => Project.at(path),
    },
  };

  /// Has the project at [path], listed and its agents', be [project] (the
  /// same path, another name).
  void _replaceProject(String path, Project project) {
    final index = _projects.indexWhere((p) => p.path == path);
    if (index >= 0) _projects[index] = project;
    for (final thread in _threads) {
      if (thread.project.path == path) thread.project = project;
    }
  }

  final _handoffs = <KernelHandoff>{};
  final _nativeChats = <(String, String, String), KernelHandoff>{};
  final _savedHandoffs = Expando<int>();

  KernelHandoff? _handoffOf(AgentThread thread) => thread.isOpen
      ? thread.session.handoff
      : _nativeChats[(
          thread.project.path,
          thread._kernel.id,
          thread.record?.id,
        )];

  /// Whether [thread] holds the native session [id]: its own, or in a
  /// mixed chat any of its agents' ([AgentThread.id] is the root's).
  bool holdsSession(AgentThread thread, String id) =>
      thread.id == id ||
      (thread.isOpen && thread.session.sessionId == id) ||
      (_handoffOf(thread)?.ids.containsValue(id) ?? false);

  /// The conversation holding the native session [id], an agent's own (see
  /// [holdsSession]); null for none.
  AgentThread? threadOfSession(String? id) {
    if (id == null) return null;
    final listed = threads;
    return listed.where((thread) => thread.id == id).firstOrNull ??
        listed.where((thread) => holdsSession(thread, id)).firstOrNull;
  }

  /// Lists the mixed chats whose root no catalog did, from what is kept of
  /// them: a CLI may be unavailable while the other still lists its side.
  /// Forgets those none of whose sessions are kept any more, as far as
  /// the catalogs that listed some ([listing], by kernel) tell: [listed],
  /// the sessions they did, by kernel and id.
  void _keepHandoffs(Set<(String, String)> listed, Set<String> listing) {
    var forgot = false;
    for (final history in [..._handoffs]) {
      final kept = history.ids.entries.any(
        (e) => !listing.contains(e.key) || listed.contains((e.key, e.value)),
      );
      if (!kept) {
        _handoffs.remove(history);
        _nativeChats.removeWhere((_, value) => identical(value, history));
        forgot = true;
        continue;
      }
      final root = kernels.where((d) => d.id == history.root).firstOrNull;
      if (root == null ||
          _threads.any(
            (t) => t.id == history.id && t.project.path == history.cwd,
          )) {
        continue;
      }
      _addKept(root, _project(history.cwd), history.recordFor(history.root)!);
    }
    if (forgot) _save();
  }

  void _indexHandoff(KernelHandoff history) {
    _handoffs.add(history);
    for (final e in history.ids.entries) {
      _nativeChats[(history.cwd, e.key, e.value)] = history;
    }
    _savedHandoffs[history] = history.revision;
  }

  Map<String, String> _branchSettings(String cwd, String kernel, String? id) =>
      _setUp(cwd, {
        for (final entry in _preferredSettings.entries)
          if (id == null ||
              kernel != _codexKernel ||
              (entry.key != KernelChoiceKind.permission.name &&
                  entry.key != _permissionKey(_codexKernel)))
            entry.key: entry.value,
        if (id == null && kernel != _codexKernel)
          KernelChoiceKind.model.name: ?ModelProviders.current.defaultModel,
        ...?_agentSettings[id],
      });

  ChatSession _openKept(KernelDescriptor kernel, SessionRecord session) =>
      ChatSession(
        kernel: kernel,
        kernels: kernels,
        codexAgentEnabled: _codexAgentEnabled,
        handoff: _nativeChats[(session.cwd, kernel.id, session.id)],
        allowHandoff:
            session.id != WelcomeDemo.sessionId && !isAppFolder(session.cwd),
        settingsForKernel: (k, id) => _branchSettings(session.cwd, k, id),
        kernelContext: KernelContext(
          cwd: session.cwd,
          resume: session,
          settings: _branchSettings(session.cwd, kernel.id, session.id),
          workspace: () => _kernelWorkspace(session.cwd),
          permissionPreferences: _permissionPreferences(session.cwd),
        ),
        historyCount: 0,
      );

  void _addKept(
    KernelDescriptor kernel,
    Project project,
    SessionRecord session, {
    void Function(ChatSession session)? opened,
  }) {
    if (_removed.contains((project.path, kernel.id, session.id))) return;
    final history = _nativeChats[(project.path, kernel.id, session.id)];
    if (history != null) {
      history.records[kernel.id] = session;
      if (kernel.id != history.root) {
        final thread = _threads
            .where((t) => t.id == history.id && t.project == project)
            .firstOrNull;
        if (thread != null &&
            !thread.isOpen &&
            session.updatedAt.isAfter(thread.updatedAt)) {
          thread.updatedAt = session.updatedAt;
        }
        return;
      }
    }
    // Listed already, or it is an agent of this run.
    if (_threads.any(
      (thread) =>
          (thread.kernel.id == kernel.id || history?.root == kernel.id) &&
          thread.project.host == project.host &&
          thread.id == session.id,
    )) {
      return;
    }
    final id = session.id;
    // Asked something there since it was taken off the list: back on it.
    if (_hiddenProjects[project.path] case final since?
        when session.updatedAt.isAfter(since)) {
      _unhide(project.path);
    }
    _add(
      AgentThread._(
        project: project,
        kernel: kernel,
        record: session,
        selectedKernel: kernels
            .where((d) => d.id == history?.selected)
            .firstOrNull,
        title:
            _names[id] ??
            (history?.title.isNotEmpty == true ? history!.title : null) ??
            (session.title.isEmpty ? l10n().agentImageUntitled : session.title),
        updatedAt:
            history?.records.values.fold<DateTime>(
              session.updatedAt,
              (latest, record) =>
                  record.updatedAt.isAfter(latest) ? record.updatedAt : latest,
            ) ??
            session.updatedAt,
        pinned: _pinned.contains(id),
        archived: _archived.contains(id),
        open: () {
          final chat = _openKept(kernel, session);
          opened?.call(chat);
          return chat;
        },
      ),
    );
  }

  // --- Mock ------------------------------------------------------------------

  /// Sample projects and agents at various ages and states, on the
  /// registered kernels (mock ones under test).
  factory Workspace.mock() {
    const baocode = Project('baocode', '~/code/baocode');
    const docs = Project('cursor-docs', '~/code/cursor-docs');
    const gateway = Project('api-gateway', '~/work/api-gateway');
    final workspace = Workspace(
      projects: const [baocode, docs, gateway],
      kernels: KernelRegistry.all,
    );
    final claude = workspace.kernels.first;
    final codex = workspace.kernels.lastOrNull ?? claude;
    final now = DateTime.now();
    void add(
      Project project,
      String title,
      Duration age, {
      int history = 16,
      bool pinned = false,
      bool unread = false,
      List<FileChange> changes = const [],
      KernelDescriptor? kernel,
    }) {
      final descriptor = kernel ?? claude;
      final isCodex = descriptor == codex && codex != claude;
      final session = ChatSession(
        kernel: descriptor,
        kernels: workspace.kernels,
        kernelContext: KernelContext(cwd: project.path),
        historyCount: history,
        changes: changes,
        usage: isCodex
            ? const ContextUsage(window: 272000, used: 52400)
            : history > 0
            ? MockConversation.usage
            : null,
      );
      workspace._add(
        AgentThread._(
          project: project,
          kernel: descriptor,
          open: () => session,
          title: title,
          updatedAt: now.subtract(age),
          pinned: pinned,
          unread: unread,
        ),
      );
    }

    add(
      baocode,
      'Optimize virtual list scrolling',
      const Duration(minutes: 2),
      history: MockConversation.itemCount,
    );
    add(
      baocode,
      'Sticky user message on scroll',
      const Duration(minutes: 38),
      unread: true,
      changes: const [
        FileChange(
          path: 'lib/chat/chat_history_view.dart',
          added: 186,
          removed: 4,
        ),
        FileChange(path: 'test/composer_test.dart', added: 64, removed: 9),
      ],
    );
    add(
      baocode,
      'Fix selection jitter in streaming thoughts',
      const Duration(hours: 3),
      history: 24,
    );
    add(
      baocode,
      'Floating layer for composer popovers',
      const Duration(days: 1, hours: 2),
      pinned: true,
    );
    add(baocode, 'Edit sent messages in history', const Duration(days: 4));
    add(
      docs,
      'Rewrite the agents quickstart',
      const Duration(hours: 1),
      changes: const [
        FileChange(path: 'docs/agents/quickstart.mdx', added: 42, removed: 7),
      ],
      kernel: codex,
    );
    add(
      docs,
      'Broken anchors in API reference',
      const Duration(days: 2),
      kernel: codex,
    );
    add(
      docs,
      'Translate rules guide to Chinese',
      const Duration(days: 12),
      kernel: codex,
    );
    add(gateway, 'Rate limit per API key', const Duration(minutes: 55));
    add(
      gateway,
      'Migrate auth middleware to JWT',
      const Duration(days: 1, hours: 6),
      kernel: codex,
    );
    add(gateway, 'Flaky integration test on CI', const Duration(days: 9));
    workspace._focus(workspace.threads.first);
    return workspace;
  }

  /// Starts a few background agents, on each kernel, to show running and
  /// waiting states in the sidebar.
  void startDemoRuns() {
    final others = _threads.where((thread) => thread.kernel != kernels.first);
    for (final thread in [..._threads.skip(1).take(2), ...others.take(1)]) {
      thread.session.send(
        const ComposerMessage(text: '把输入框改成随内容自动增高，并支持 @ 提及和 / 命令'),
      );
    }
  }

  // --- IDE -----------------------------------------------------------------

  /// The folder the IDE shows, apart from the chat's: opening one there
  /// neither starts an agent nor lists it as a project (one is listed once
  /// an agent there is sent something). None: the IDE's empty window.
  String? get ideFolder => _ideFolder;
  String? _ideFolder;

  /// Folders and files the IDE opened, the most recent first.
  ///
  /// A project hidden from the sidebar is not a selectable recent project
  /// either. Folders that are not projects yet remain available so opening a
  /// new folder in the IDE still works as before.
  List<String> get recentFolders => List.unmodifiable([
    for (final path in _recentFolders)
      if (!_projects.any((project) => project.path == path) ||
          !_hiddenProjects.containsKey(path))
        path,
  ]);
  List<String> get recentFiles => List.unmodifiable(_recentFiles);
  final List<String> _recentFolders = [], _recentFiles = [];

  /// Recent folders and files kept, each.
  static const _keptRecent = 30;

  /// How the IDE's window was left in [folder] (its widths, parts, view
  /// and editors; see `IdeWorkbench.viewState`), for the next run.
  Map<String, Object?>? ideView(String folder) => _ideViews[folder];
  final Map<String, Map<String, Object?>> _ideViews = {};

  void keepIdeView(String folder, Map<String, Object?> state) {
    _ideViews[folder] = state;
    _save();
  }

  /// How the agent window's side panel was left (shown, its width; see
  /// `AgentSidePanel.toJson`), for the next run.
  Map<String, Object?>? get sidePanelView => _sidePanelView;
  Map<String, Object?>? _sidePanelView;

  void keepSidePanelView(Map<String, Object?> state) {
    _sidePanelView = state;
    _save();
  }

  /// What the remote browser shows (its hidden entries; see
  /// `RemoteBrowserView`), for the next run.
  Map<String, Object?>? get remoteBrowserView => _remoteBrowserView;
  Map<String, Object?>? _remoteBrowserView;

  void keepRemoteBrowserView(Map<String, Object?> state) {
    _remoteBrowserView = state;
    _save();
  }

  /// The folders the remote browser was in on [host] lately, the latest
  /// first.
  List<String> remoteLocations(String host) =>
      List.unmodifiable(_remoteLocations[host] ?? const <String>[]);
  final Map<String, List<String>> _remoteLocations = {};

  void keepRemoteLocations(String host, List<String> paths) {
    _remoteLocations[host] = [...paths];
    _save();
  }

  /// [path]'s project: the listed one, or one that is not (yet) listed.
  Project projectAt(String path) {
    for (final project in _projects) {
      if (project.path == path) return project;
    }
    for (final thread in _threads) {
      if (thread.project.path == path) return thread.project;
    }
    return _projectNamed(path);
  }

  /// Has the IDE show [path], with a chat of its own there.
  void openIdeFolder(String path) {
    _unhide(path);
    if (ideWindows case final route?) {
      noteIdeFolder(path);
      route(path, null);
      return;
    }
    _ideFolder = path;
    _recent(_recentFolders, path);
    _ensureIdeChat(path);
    _save();
    notifyListeners();
  }

  // --- The IDE's windows ------------------------------------------------------

  /// Where the IDE shows once it has windows of its own (see
  /// lib/window/app_windows.dart): asked for [folder]'s window (null: the
  /// one last in front, or an empty one) with [thread] its chat's tab.
  /// Unset, the IDE is this window's [layout], at [ideFolder].
  void Function(String? folder, AgentThread? thread)? ideWindows;

  /// The folders the IDE's windows show, and whether the chat's window
  /// shows: what [isShown] counts.
  Set<String> _windowFolders = const {};
  bool _chatWindowShown = true;

  void showWindows({required Iterable<String> folders, required bool chat}) {
    final shown = folders.toSet();
    final added = shown.difference(_windowFolders);
    _windowFolders = shown;
    _chatWindowShown = chat;
    added.forEach(_ensureIdeChat);
    if (_markShownSeen() || added.isNotEmpty) notifyListeners();
  }

  /// The agents shown each in a window of its own (Explorer's Open with
  /// BaoCode; see AppWindows.openAgent): what [isShown] counts too.
  Set<AgentThread> _windowAgents = const {};

  void showAgentWindows(Iterable<AgentThread> threads) {
    _windowAgents = threads.toSet();
    if (_markShownSeen()) notifyListeners();
  }

  /// A new agent in [path] (opened as a project if it was not), for a
  /// window of its own: not in the chat's panes, nor reused (each window
  /// its own agent).
  AgentThread newWindowAgent(String path) {
    final thread = _newThread(_openProject(path));
    notifyListeners();
    return thread;
  }

  /// A new agent in [project], to drag beside the panes (a project's New
  /// Agent dragged): listed, not shown, the panes left as they are. An
  /// untouched one there that does not show is reused.
  AgentThread dragAgent(Project project) => startAgent(project);

  /// [thread], made to be dragged ([dragAgent]), was not dropped anywhere:
  /// dropped too, unless it shows or something was sent to it.
  void dropDragAgent(AgentThread thread) {
    if (!_threads.contains(thread) || !_isUntouched(thread)) return;
    if (_hasPane(thread)) return;
    if (_windowAgents.contains(thread)) return;
    if (_ideChats.values.any((tabs) => tabs.contains(thread))) return;
    _discard(thread);
  }

  /// [thread]'s window closed: a new agent nothing was sent to is dropped,
  /// unless it shows elsewhere too.
  void closeWindowAgent(AgentThread thread) {
    if (!_threads.contains(thread) || !_isUntouched(thread)) return;
    if (_hasPane(thread)) return;
    if (_ideChats.values.any((tabs) => tabs.contains(thread))) return;
    _discard(thread);
  }

  /// [path] opened by the IDE's window of its own: among the recent, with a
  /// chat of its own there.
  void noteIdeFolder(String path) {
    _unhide(path);
    _recent(_recentFolders, path);
    _ensureIdeChat(path);
    _save();
    notifyListeners();
  }

  /// The IDE's folder and whether it showed, as a run before the IDE's
  /// windows left them in the one window: taken, for its own window to
  /// open them (the chat shows here from now on).
  ({String? folder, bool shown}) takeSingleWindowIde() {
    final taken = (folder: _ideFolder, shown: _layout == WorkspaceLayout.ide);
    if (taken.folder == null && !taken.shown) return taken;
    _ideFolder = null;
    _layout = WorkspaceLayout.chat;
    _save();
    return taken;
  }

  /// Back to the IDE's empty window.
  void closeIdeFolder() {
    if (_ideFolder == null) return;
    _ideFolder = null;
    _save();
    notifyListeners();
  }

  /// Notes [path] among the files the IDE opened.
  void addRecentFile(String path) {
    if (_recentFiles.firstOrNull == path) return;
    _recent(_recentFiles, path);
    _save();
    notifyListeners();
  }

  /// Forgets the folders and files the IDE opened.
  void clearRecent() {
    if (_recentFolders.isEmpty && _recentFiles.isEmpty) return;
    _recentFolders.clear();
    _recentFiles.clear();
    _save();
    notifyListeners();
  }

  void _recent(List<String> list, String path) {
    list
      ..remove(path)
      ..insert(0, path);
    if (list.length > _keptRecent) list.removeRange(_keptRecent, list.length);
  }

  /// Shows [thread] in the IDE: its folder, with it the chat there.
  void openInIde(AgentThread thread) {
    final folder = thread.project.path;
    _unhide(folder);
    if (ideWindows case final route?) {
      _recent(_recentFolders, folder);
      _addIdeChat(folder, thread);
      _markShownSeen();
      _save();
      notifyListeners();
      route(folder, thread);
      return;
    }
    _ideFolder = folder;
    _recent(_recentFolders, folder);
    _addIdeChat(folder, thread);
    _layout = WorkspaceLayout.ide;
    _save();
    notifyListeners();
  }

  /// The chats the IDE shows as tabs in [folder], in their order: agents,
  /// or (until those are listed) the ids of their sessions.
  final Map<String, List<Object>> _ideChats = {};

  /// The tab shown in each folder, the same way.
  final Map<String, Object> _ideChatShown = {};

  /// New agents in the IDE's tabs, not kept until their session has an id.
  final Set<AgentThread> _ideChatsUnkept = {};

  AgentThread? _threadWithId(String id) {
    for (final thread in _threads) {
      if (thread.id == id) return thread;
    }
    return null;
  }

  /// The chats open as tabs in [folder] (once listed, for those of the last
  /// run).
  List<AgentThread> ideChats(String folder) {
    final tabs = _ideChats[folder];
    if (tabs == null) return const [];
    for (final (i, tab) in tabs.indexed) {
      if (tab is String) tabs[i] = _threadWithId(tab) ?? tab;
    }
    if (_ideChatShown[folder] case final String id) {
      if (_threadWithId(id) case final thread?) _ideChatShown[folder] = thread;
    }
    return [...tabs.whereType<AgentThread>()];
  }

  /// The tab shown in [folder].
  AgentThread? ideChat(String folder) {
    final tabs = ideChats(folder);
    return switch (_ideChatShown[folder]) {
      final AgentThread thread when tabs.contains(thread) => thread,
      _ => tabs.firstOrNull,
    };
  }

  /// Shows [thread] in [folder]'s tabs, as one of them if it was not.
  void openIdeChat(String folder, AgentThread thread) {
    _addIdeChat(folder, thread);
    _markShownSeen();
    _save();
    notifyListeners();
  }

  /// A new chat in [folder]'s tabs, shown: an untouched one there reused.
  AgentThread newIdeChat(String folder) {
    final thread =
        ideChats(folder).where(_isUntouched).firstOrNull ??
        _newThread(projectAt(folder));
    _addIdeChat(folder, thread);
    _save();
    notifyListeners();
    return thread;
  }

  /// Closes [thread]'s tab in [folder]; the agent goes on, in the sidebar
  /// (a new one nothing was sent to is dropped). The last closed, a new
  /// one takes its place.
  void closeIdeChat(String folder, AgentThread thread) =>
      closeIdeChats(folder, [thread]);

  /// Closes the tabs of [threads] in [folder] at once (a tab's Close
  /// Others, Close to the Right, Close All), as [closeIdeChat] each.
  void closeIdeChats(String folder, Iterable<AgentThread> threads) {
    var closed = false;
    for (final thread in [...threads]) {
      closed = _closeIdeChat(folder, thread) || closed;
    }
    if (!closed) return;
    _ensureIdeChat(folder);
    _save();
    notifyListeners();
  }

  bool _closeIdeChat(String folder, AgentThread thread) {
    final tabs = _ideChats[folder];
    if (tabs == null) return false;
    final at = tabs.indexOf(thread);
    if (at < 0) return false;
    tabs.removeAt(at);
    _ideChatsUnkept.remove(thread);
    if (identical(_ideChatShown[folder], thread)) {
      final heirs = tabs.whereType<AgentThread>().toList();
      if (heirs.isEmpty) {
        _ideChatShown.remove(folder);
      } else {
        _ideChatShown[folder] = heirs[(at - 1).clamp(0, heirs.length - 1)];
      }
    }
    if (_isUntouched(thread) && !_hasPane(thread)) {
      _discard(thread);
    }
    return true;
  }

  /// Moves [thread]'s tab in [folder] to [index] among the tabs (a tab
  /// dragged); those of the last run not listed yet keep their places.
  void moveIdeChat(String folder, AgentThread thread, int index) {
    final shown = ideChats(folder);
    final from = shown.indexOf(thread);
    if (from < 0) return;
    shown.removeAt(from);
    final to = index.clamp(0, shown.length);
    if (to == from) return;
    shown.insert(to, thread);
    final tabs = _ideChats[folder]!;
    var next = 0;
    for (var i = 0; i < tabs.length; i++) {
      if (tabs[i] is AgentThread) tabs[i] = shown[next++];
    }
    _save();
    notifyListeners();
  }

  void _addIdeChat(String folder, AgentThread thread) {
    final tabs = _ideChats.putIfAbsent(folder, () => []);
    ideChats(folder);
    if (!tabs.contains(thread)) {
      // An aside in the tab of the one it was asked beside, or of another
      // of its asides; and that one in its aside's (see [_focus]).
      final root = parentOf(thread) ?? thread;
      final family = tabs.indexWhere(
        (tab) =>
            tab is AgentThread &&
            (identical(tab, root) || identical(parentOf(tab), root)),
      );
      if (family >= 0) {
        tabs[family] = thread;
      } else {
        final shown = tabs.indexOf(_ideChatShown[folder] ?? thread);
        tabs.insert(shown < 0 ? tabs.length : shown + 1, thread);
      }
    }
    _ideChatShown[folder] = thread;
    if (thread.id == null) _ideChatsUnkept.add(thread);
  }

  /// A chat for [folder]'s panel, where it has none: the IDE's without a
  /// folder, in that of its file in front.
  void ensureIdeChat(String folder) {
    if (ideChats(folder).isNotEmpty) return;
    _ensureIdeChat(folder);
    _save();
    notifyListeners();
  }

  /// A chat for [folder]'s panel, where it has none.
  void _ensureIdeChat(String folder) {
    if (ideChats(folder).isNotEmpty) return;
    // Those of the last run are listed once loaded.
    if (_loading || _ideChats[folder]?.isNotEmpty == true) return;
    _addIdeChat(folder, _newThread(projectAt(folder)));
  }

  /// Takes [thread], deleted or dropped, out of the IDE's tabs.
  void _closeIdeChats(AgentThread thread, {bool save = true}) {
    _ideChatsUnkept.remove(thread);
    for (final folder in [..._ideChats.keys]) {
      if (!_ideChats[folder]!.remove(thread)) continue;
      if (identical(_ideChatShown[folder], thread)) {
        _ideChatShown.remove(folder);
      }
      if (folder == _ideFolder || _windowFolders.contains(folder)) {
        _ensureIdeChat(folder);
      }
      if (save) _save();
    }
  }

  // --- Preferences ------------------------------------------------------------

  WorkspaceLayout get layout => _layout;
  WorkspaceLayout _layout = WorkspaceLayout.chat;
  set layout(WorkspaceLayout layout) {
    // The IDE has windows of its own: the one last in front shows.
    if (ideWindows case final route? when layout == WorkspaceLayout.ide) {
      route(null, null);
      return;
    }
    if (_layout == layout) return;
    _layout = layout;
    _markShownSeen();
    _save();
    notifyListeners();
  }

  /// Where "Open" in the title bar opens a project: the Fast Ide until the
  /// user picks another (kept with the rest, so an earlier pick stays).
  Editor get preferredEditor => _preferredEditor;
  Editor _preferredEditor = Editor.fastIde;
  set preferredEditor(Editor editor) {
    if (editor == _preferredEditor) return;
    _preferredEditor = editor;
    _save();
    notifyListeners();
  }

  /// The kernel a new agent starts with: the last one picked, if enabled.
  KernelDescriptor get preferredKernel => _enabled(_preferredKernel)
      ? _preferredKernel
      : kernels.firstWhere(_enabled);
  KernelDescriptor _preferredKernel;

  /// The mode, model, context, effort and permission a new agent starts
  /// with: the last ones picked (Codex's permission apart, see
  /// [_permissionKey]).
  Map<String, String> get _preferredSettings => Map.unmodifiable(_settings);

  /// Native Codex's kernel, whose models and permissions are not Claude
  /// Code's: what is picked on one is not for the other.
  static const _codexKernel = 'codex';

  /// Where the permission a new agent on [kernel] starts with is kept:
  /// Claude Code's under the shared key, as it always was; native Codex's
  /// apart (its options are others), for neither to undo the other's.
  static String _permissionKey(String kernel) => kernel == _codexKernel
      ? kernelSettingKey(KernelChoiceKind.permission, kernel)
      : KernelChoiceKind.permission.name;

  KernelPermissionPreferences? _permissionPreferences(String cwd) =>
      isAppFolder(cwd)
      ? null
      : (
          read: (scope) =>
              _settings[kernelSettingKey(KernelChoiceKind.permission, scope)],
          write: (scope, choice) {
            final key = kernelSettingKey(KernelChoiceKind.permission, scope);
            if (_settings[key] == choice) return;
            _settings[key] = choice;
            _save();
          },
        );

  /// The model a new agent starts on: Settings → Models' pick, else the
  /// one last picked; null for its kernel's own.
  String? get newAgentModel =>
      ModelProviders.current.defaultModel ??
      _settings[KernelChoiceKind.model.name];
  final Map<String, String> _settings = {};

  /// Older builds kept native Codex's model and permission as the shared
  /// ones, Claude Code's. Kept sessions tell them apart, not their names:
  /// its model is let go (Codex has its own), its permission kept as
  /// Codex's (see [_permissionKey]).
  void _separateLegacyCodexChoices() {
    // [kind]'s shared value, when only Codex sessions were kept with it.
    String? codexOnly(KernelChoiceKind kind) {
      final value = _settings[kind.name];
      if (value == null) return null;
      final matches = <String>{};
      for (final thread in _threads) {
        final history = _handoffOf(thread);
        if (history == null) {
          if (keptChoice(thread, kind) == value) matches.add(thread.kernel.id);
        } else {
          for (final entry in history.ids.entries) {
            if (_agentSettings[entry.value]?[kind.name] == value) {
              matches.add(entry.key);
            }
          }
        }
      }
      if (matches.length != 1 || !matches.contains(_codexKernel)) return null;
      return value;
    }

    if (codexOnly(KernelChoiceKind.model) case final model?) {
      _settings.remove(KernelChoiceKind.model.name);
      _settings.remove(KernelChoiceKind.effort.name);
      _settings.remove(modelSettingKey(KernelChoiceKind.effort, model));
    }
    if (codexOnly(KernelChoiceKind.permission) case final permission?) {
      _settings.remove(KernelChoiceKind.permission.name);
      _settings.putIfAbsent(_permissionKey(_codexKernel), () => permission);
    }
  }

  /// Language servers the Fast Ide is not to recommend installing again.
  Set<String> get ignoredServerRecommendations =>
      Set.unmodifiable(_ignoredRecommendations);
  final Set<String> _ignoredRecommendations = {};

  /// Don't Show Again for this Language Server: kept between runs.
  void ignoreServerRecommendation(String serverId) {
    if (!_ignoredRecommendations.add(serverId)) return;
    _save();
    notifyListeners();
  }

  /// Each agent's choices, by session: those it opens with again.
  final Map<String, Map<String, String>> _agentSettings = {};

  /// [thread]'s choice of [kind] as kept for when it opens again (the
  /// model it runs on, say); null when none is.
  String? keptChoice(AgentThread thread, KernelChoiceKind kind) {
    final history = _handoffOf(thread);
    // Not the root's in a mixed chat: the agent in use may have none yet.
    final id =
        (thread.isOpen ? thread.session.sessionId : null) ??
        (history == null ? thread.id : history.ids[thread.kernel.id]);
    return _agentSettings[id]?[kind.name];
  }

  /// Agents' choices kept, the most recent ones.
  static const _keptAgents = 500;

  // --- Sidebar ------------------------------------------------------------

  /// How the sidebar groups agents, by name; null for its default.
  String? get sidebarGrouping => _sidebarGrouping;
  String? _sidebarGrouping;
  set sidebarGrouping(String? grouping) {
    if (grouping == _sidebarGrouping) return;
    _sidebarGrouping = grouping;
    _save();
    notifyListeners();
  }

  /// Whether the sidebar group [group] (by key) is folded.
  bool isCollapsed(String group) => _collapsedGroups.contains(group);
  final Set<String> _collapsedGroups = {};

  void toggleCollapsed(String group) {
    if (!_collapsedGroups.remove(group)) _collapsedGroups.add(group);
    _save();
    notifyListeners();
  }

  /// [groups] (by key) folded, or unfolded, all at once (the sidebar's
  /// Collapse All and Expand All).
  void setCollapsed(Iterable<String> groups, bool collapsed) {
    final before = _collapsedGroups.length;
    collapsed
        ? _collapsedGroups.addAll(groups)
        : _collapsedGroups.removeAll(groups);
    if (_collapsedGroups.length == before) return;
    _save();
    notifyListeners();
  }

  /// Whether the sidebar lists archived agents.
  bool get showArchived => _showArchived;
  bool _showArchived = false;
  set showArchived(bool show) {
    if (show == _showArchived) return;
    _showArchived = show;
    _save();
    notifyListeners();
  }

  /// Whether the sidebar group [group] (by key) shows all its agents,
  /// not only the most recent ones.
  bool isExpanded(String group) => _expandedGroups.contains(group);
  final Set<String> _expandedGroups = {};

  void toggleExpanded(String group) {
    if (!_expandedGroups.remove(group)) _expandedGroups.add(group);
    _save();
    notifyListeners();
  }

  /// Whether the sidebar lists [thread]: not a new agent nothing was sent
  /// to (but the one shown), nor one of a project not listed (the IDE's
  /// folder's, until it is sent something).
  bool listsInSidebar(AgentThread thread) =>
      _projects.contains(thread.project) &&
      !isAppFolder(thread.project.path) &&
      (!_isUntouched(thread) || _hasPane(thread));

  /// The sidebar's key for the group of [path]'s project.
  static String projectGroup(String path) => 'project:$path';

  /// The sidebar's key for the asides listed under the conversation
  /// [session] (see [isExpanded]).
  static String asidesGroup(String session) => 'asides:$session';

  /// As [asidesGroup], for a conversation of the linked computer [host].
  static String linkedAsidesGroup(String host, String session) =>
      'linkedAsides:${_linkedAsideKey(host, session)}';

  /// Sessions pinned, by id, in the order the sidebar lists them; and
  /// archived. Claude Code keeps neither.
  final Set<String> _pinned = {}, _archived = {};

  void _setPinnedIds(Iterable<String> ids) {
    final ordered = {...ids};
    _pinned
      ..clear()
      ..addAll(ordered);
  }

  /// [threads] (pinned ones) as the user ordered them: the last pinned on
  /// top, those not yet with an id above all.
  List<AgentThread> inPinnedOrder(Iterable<AgentThread> threads) {
    final rank = {for (final (i, id) in _pinned.indexed) id: i};
    final ranked = [
      for (final thread in threads)
        if (rank[thread.id] != null) thread,
    ]..sort((a, b) => rank[a.id]!.compareTo(rank[b.id]!));
    return [
      for (final thread in threads)
        if (rank[thread.id] == null) thread,
      ...ranked,
    ];
  }

  /// Pins what of [ordered] is not, and has them listed in that order.
  void reorderPinned(List<AgentThread> ordered) {
    for (final thread in ordered) {
      thread.pinned = true;
      _keepMarks(thread, save: false);
    }
    final ids = [for (final thread in ordered) ?thread.id];
    // Those not listed (e.g. of a project taken off the list) after.
    _setPinnedIds([...ids, ..._pinned]);
    _save();
    notifyListeners();
  }

  /// The order the user dragged each project's agents in, by path: ids,
  /// top first. A project not here lists them newest first.
  final Map<String, List<String>> _order = {};

  /// Whether [project]'s agents are in the order the user dragged them in,
  /// rather than newest first.
  bool isManuallyOrdered(Project project) => _order.containsKey(project.path);

  /// [threads] (of [project], newest first) as the user ordered them:
  /// those not ordered yet (e.g. new) on top, newest first.
  List<AgentThread> inProjectOrder(Project project, List<AgentThread> threads) {
    final order = _order[project.path];
    if (order == null) return threads;
    final rank = {for (final (i, id) in order.indexed) id: i};
    final ranked = [
      for (final thread in threads)
        if (rank[thread.id] != null) thread,
    ]..sort((a, b) => rank[a.id]!.compareTo(rank[b.id]!));
    return [
      for (final thread in threads)
        if (rank[thread.id] == null) thread,
      ...ranked,
    ];
  }

  /// The conversations [from]'s message may refer to (see the composer's
  /// `@`): those the sidebar lists, not archived, with a session to find
  /// them by, but [from] itself; under their projects, in the sidebar's
  /// order of both.
  List<({Project project, List<AgentThread> threads})> mentionable(
    AgentThread? from,
  ) {
    final threads = [
      for (final thread in _threads)
        if (!identical(thread, from) &&
            !thread.archived &&
            thread.id != null &&
            listsInSidebar(thread))
          thread,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return [
      for (final project in sidebarProjects)
        if (inProjectOrder(project, [
              for (final thread in threads)
                if (thread.project == project) thread,
            ])
            case final listed when listed.isNotEmpty)
          (project: project, threads: listed),
    ];
  }

  /// Lists [project]'s agents in the order of [ordered] from now on.
  void reorder(
    Project project,
    List<AgentThread> ordered, {
    bool unpin = false,
  }) {
    if (unpin) {
      for (final thread in ordered) {
        if (thread.project != project) continue;
        thread.pinned = false;
        _keepMarks(thread, save: false);
      }
    }
    final ids = [for (final thread in ordered) ?thread.id];
    final listed = ids.toSet();
    _order[project.path] = [
      ...ids,
      // Those not listed now (e.g. archived) keep their place after.
      for (final id in _order[project.path] ?? const <String>[])
        if (!listed.contains(id)) id,
    ];
    _save();
    notifyListeners();
  }

  /// Lists [project]'s agents newest first again.
  void sortByTime(Project project) {
    if (_order.remove(project.path) == null) return;
    _save();
    notifyListeners();
  }

  /// Projects the user took off the sidebar, by path, and when: listed
  /// again once opened, or asked something since (see [_unhide]).
  final Map<String, DateTime> _hiddenProjects = {};

  bool _isNonAppHidden(Project project) =>
      _hiddenProjects.containsKey(project.path) ||
      _hiding.contains(project.path) ||
      _isUnopenedTemp(project.path);

  bool isHidden(Project project) =>
      _isNonAppHidden(project) || isAppFolder(project.path);

  /// Whether [thread] is both listed in the sidebar and belongs to a visible
  /// (non-hidden) project, evaluating [isAppFolder] at most once.
  bool isVisibleInSidebar(AgentThread thread) =>
      !_isNonAppHidden(thread.project) && listsInSidebar(thread);

  /// Whether [path] is in the system's temporary folder and was never
  /// opened here, nor sent anything from here: an agent's clone to run
  /// other agents in with `claude -p`, say, whose sessions are no
  /// conversations of the user's.
  bool _isUnopenedTemp(String path) =>
      !_folders.contains(path) &&
      !_workspaces.containsKey(path) &&
      inTempFolder(path);

  /// Whether a path is in the system's temporary folder (see
  /// [isTempFolder]); tests, whose projects are in `/tmp`, have none.
  @visibleForTesting
  static bool Function(String path) inTempFolder = isTempFolder;

  /// The setup of agents in a folder the app keeps for itself, by its path;
  /// null for a project's (see [AgentSetup]). Set, those folders' agents
  /// shown (kept from before, say) are shown no longer.
  AgentSetup? Function(String path)? get agentSetup => _agentSetup;
  AgentSetup? Function(String path)? _agentSetup;
  set agentSetup(AgentSetup? Function(String path)? setup) {
    _agentSetup = setup;
    if (setup != null) _leaveAppFolders();
  }

  /// The agents of the app's own folders (a bot's) out of the panes: never
  /// shown here, their user on the phone.
  void _leaveAppFolders() {
    for (final thread in _threads) {
      if (isAppFolder(thread.project.path)) _grid.forget(thread);
    }
    final shown = [
      for (final thread in _grid.panes)
        if (isAppFolder(thread.project.path)) thread,
    ];
    if (shown.isEmpty) return;
    for (final thread in shown) {
      if (_grid.uncover(thread) == null) _grid.remove(thread);
    }
    if (_grid.isEmpty) {
      _selected = null;
      final latest = [
        for (final thread in _threads)
          if (!thread.archived && listsInSidebar(thread)) thread,
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (latest.isEmpty) {
        create();
        return;
      }
      _focus(latest.first);
    } else if (_selected == null || shown.contains(_selected)) {
      _focus(_grid.panes.first);
    }
    notifyListeners();
  }

  String? _appFolderRoot;
  String? _appFolderRootTrimmed;
  String? _appFolderRootWindowsNorm;
  final Map<String, bool> _appFolderRootCache = {};

  static String _trimTrailingSeparators(String value) {
    var trimmed = value;
    while (trimmed.length > 1 &&
        (trimmed.endsWith('/') || trimmed.endsWith('\\'))) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  /// Normalizes a Windows absolute path (drive-letter `X:\...` / `X:/...` or
  /// UNC `\\server\share...` / `//server/share...`) to lowercase forward-slash
  /// form without calling `Directory.current`. Returns null for relative,
  /// drive-relative (`C:foo`), root-relative (`\foo`), device (`\\?\`, `\\.\`),
  /// or paths containing `.` / `..` segments so callers fall back to
  /// [p.Context].
  @visibleForTesting
  static String? normalizeWindowsAbsolutePath(String path) {
    if (path.length < 3) return null;
    final c0 = path.codeUnitAt(0);
    final c1 = path.codeUnitAt(1);
    final c2 = path.codeUnitAt(2);
    bool isSep(int unit) => unit == 0x2F || unit == 0x5C;

    final StringBuffer out;
    int start;
    var minSegments = 0;

    if (((c0 >= 0x41 && c0 <= 0x5A) || (c0 >= 0x61 && c0 <= 0x7A)) &&
        c1 == 0x3A &&
        isSep(c2)) {
      out = StringBuffer()
        ..writeCharCode(c0 | 0x20)
        ..write(':/');
      start = 3;
    } else if (isSep(c0) && isSep(c1)) {
      if (isSep(c2) || c2 == 0x3F || c2 == 0x2E) return null;
      out = StringBuffer('//');
      start = 2;
      minSegments = 2;
    } else {
      return null;
    }

    var segments = 0;
    var i = start;
    while (i < path.length) {
      final sepStart = i;
      while (i < path.length && isSep(path.codeUnitAt(i))) {
        i++;
      }
      if (minSegments == 2 && segments == 1 && i - sepStart > 1) return null;
      if (i >= path.length) break;
      final segStart = i;
      while (i < path.length && !isSep(path.codeUnitAt(i))) {
        i++;
      }
      final segLen = i - segStart;
      if (segLen == 1 && path.codeUnitAt(segStart) == 0x2E) return null;
      if (segLen == 2 &&
          path.codeUnitAt(segStart) == 0x2E &&
          path.codeUnitAt(segStart + 1) == 0x2E) {
        return null;
      }
      if (segments > 0) out.write('/');
      out.write(path.substring(segStart, i).toLowerCase());
      segments++;
    }

    if (segments < minSegments) return null;
    return out.toString();
  }

  /// Whether [path] equals or is within [root], using zero-syscall fast paths
  /// for POSIX and Windows absolute paths before falling back to [context].
  @visibleForTesting
  static bool isPathWithinOrEqual(
    String root,
    String path, {
    p.Context? context,
    String? preTrimmedRoot,
    String? preNormalizedWindowsRoot,
  }) {
    if (root.isEmpty) return false;
    if (path == root) return true;
    final ctx = context ?? p.context;
    if (!RemoteLocation.isRemote(root) && RemoteLocation.isRemote(path)) {
      return false;
    }
    if (ctx.style == p.Style.posix) {
      final trimmed = preTrimmedRoot ?? _trimTrailingSeparators(root);
      if (trimmed.length > 1 &&
          trimmed.startsWith('/') &&
          path.startsWith('/') &&
          !trimmed.contains('..') &&
          !trimmed.contains('//') &&
          !path.contains('..') &&
          !path.contains('//')) {
        if (path == trimmed) return true;
        return path.length > trimmed.length &&
            path.startsWith(trimmed) &&
            path.codeUnitAt(trimmed.length) == 0x2F;
      }
    } else if (ctx.style == p.Style.windows) {
      final normRoot =
          preNormalizedWindowsRoot ?? normalizeWindowsAbsolutePath(root);
      if (normRoot != null) {
        final normPath = normalizeWindowsAbsolutePath(path);
        if (normPath != null) {
          if (normPath == normRoot) return true;
          if (normRoot.endsWith('/')) {
            return normPath.startsWith(normRoot);
          }
          return normPath.length > normRoot.length &&
              normPath.startsWith(normRoot) &&
              normPath.codeUnitAt(normRoot.length) == 0x2F;
        }
      }
    }
    return ctx.isWithin(root, path);
  }

  /// The folder the app keeps its own things in (the bots'), whose every
  /// folder is its own: never listed, even one whose bot is gone.
  String? get appFolderRoot => _appFolderRoot;
  set appFolderRoot(String? value) {
    _appFolderRoot = value;
    _appFolderRootCache.clear();
    if (value == null || value.isEmpty) {
      _appFolderRootTrimmed = null;
      _appFolderRootWindowsNorm = null;
      return;
    }
    _appFolderRootTrimmed = _trimTrailingSeparators(value);
    _appFolderRootWindowsNorm = normalizeWindowsAbsolutePath(value);
  }

  /// Whether [path] is a folder the app keeps for itself: never listed.
  bool isAppFolder(String path) {
    if (agentSetup?.call(path) != null) return true;
    final root = _appFolderRoot;
    if (root == null) return false;
    if (path == root) return true;
    final cached = _appFolderRootCache[path];
    if (cached != null) return cached;
    final result = isPathWithinOrEqual(
      root,
      path,
      preTrimmedRoot: _appFolderRootTrimmed,
      preNormalizedWindowsRoot: _appFolderRootWindowsNorm,
    );
    if (_appFolderRootCache.length < 1024 &&
        (RemoteLocation.isRemote(path) ||
            (p.style == p.Style.posix && path.startsWith('/')) ||
            (p.style == p.Style.windows &&
                normalizeWindowsAbsolutePath(path) != null))) {
      _appFolderRootCache[path] = result;
    }
    return result;
  }

  /// [settings] with those of the app's folder [cwd] over them.
  Map<String, String> _setUp(String? cwd, Map<String, String> settings) =>
      switch (cwd == null ? null : agentSetup?.call(cwd)) {
        final setup? => {...settings, ...setup.settings},
        null => settings,
      };

  /// Takes [project] off the sidebar; nothing of it is deleted.
  void hideProject(Project project) {
    _hiddenProjects[project.path] = DateTime.now();
    _save();
    notifyListeners();
  }

  void _unhide(String path) {
    if (_hiddenProjects.remove(path) != null) _save();
    _listUnlisted(path);
  }

  /// Lists the sessions of the remote project at [path], back on the
  /// sidebar, if they were not asked for (see [_unlisted]).
  void _listUnlisted(String path) {
    if (_unlisted.remove(path)) unawaited(_listKept(_project(path)));
  }

  /// Asks for the sessions of the remote project at [path] now, if they
  /// were not yet: for something other than the sidebar to find one.
  Future<void> listSessionsAt(String path) async {
    if (_unlisted.remove(path)) await _listKept(_project(path));
  }

  /// Lists deferred remote projects whose host is now shown in the sidebar.
  void _listShownRemoteProjects() {
    if (_unlisted.isEmpty) return;
    final due = <String>[];
    for (final path in _unlisted) {
      final project = _project(path);
      if (isHidden(project)) continue;
      if (listsHost(project.host)) due.add(path);
    }
    for (final path in due) {
      _unlisted.remove(path);
      unawaited(_listKept(_project(path)));
    }
  }

  /// The order the user dragged projects in, by path.
  final List<String> _projectOrder = [];

  /// The projects the user pinned, by path, in their order on top.
  final List<String> _pinnedProjects = [];

  bool isPinnedProject(Project project) =>
      _pinnedProjects.contains(project.path);

  /// Pins [project] (on top of those pinned) or unpins it (on top of the
  /// rest, as if never dragged).
  void setPinnedProject(Project project, bool pinned) {
    if (isPinnedProject(project) == pinned) return;
    if (pinned) {
      _pinnedProjects.insert(0, project.path);
    } else {
      _pinnedProjects.remove(project.path);
      _projectOrder.remove(project.path);
    }
    _save();
    notifyListeners();
  }

  /// How the projects not pinned are ordered: as chosen; else by their
  /// agents' time, unless the user dragged some already (from before there
  /// was a choice: their order kept).
  ProjectSort get projectSort =>
      _projectSort ??
      (_projectOrder.isEmpty ? ProjectSort.recent : ProjectSort.manual);
  ProjectSort? _projectSort;
  set projectSort(ProjectSort sort) {
    if (sort == _projectSort) return;
    _projectSort = sort;
    _save();
    notifyListeners();
  }

  /// The projects the sidebar lists, in its order: those pinned first; then
  /// by [projectSort] the others, their latest agent's first or as the user
  /// dragged them (those not dragged yet, e.g. new, before).
  List<Project> get sidebarProjects {
    if (_sidebarProjects case final projects?) return projects;
    // Asked of each of the sidebar's groups as it builds, and of each key:
    // ordered once for the work at hand, again after it (a project's
    // activity, a bot's folder change without a notice) or a change.
    scheduleMicrotask(() => _sidebarProjects = null);
    return _sidebarProjects = List.unmodifiable(_orderSidebarProjects());
  }

  List<Project>? _sidebarProjects;

  List<Project> _orderSidebarProjects() {
    final shown = [
      for (final project in _projects)
        if (!isHidden(project)) project,
    ];
    final pinRank = {for (final (i, path) in _pinnedProjects.indexed) path: i};
    final pinned = [
      for (final project in shown)
        if (pinRank[project.path] != null) project,
    ]..sort((a, b) => pinRank[a.path]!.compareTo(pinRank[b.path]!));
    final rest = [
      for (final project in shown)
        if (pinRank[project.path] == null) project,
    ];
    if (projectSort == ProjectSort.recent) {
      return [...pinned, ..._byActivity(rest)];
    }
    final rank = {for (final (i, path) in _projectOrder.indexed) path: i};
    final ranked = [
      for (final project in rest)
        if (rank[project.path] != null) project,
    ]..sort((a, b) => rank[a.path]!.compareTo(rank[b.path]!));
    return [
      ...pinned,
      for (final project in rest)
        if (rank[project.path] == null) project,
      ...ranked,
    ];
  }

  /// The latest conversation activity of each project, for sidebar sorting.
  Map<Project, DateTime> sidebarProjectActivity() {
    final latest = <Project, DateTime>{};
    for (final thread in _threads) {
      // Only one asked something: a new agent, still empty, is no activity.
      if (thread.id == null) continue;
      final time = latest[thread.project];
      if (time == null || thread.updatedAt.isAfter(time)) {
        latest[thread.project] = thread.updatedAt;
      }
    }
    return latest;
  }

  /// [projects] by their latest agent's time, the most recent first; those
  /// with none yet (their agents not read yet, say) after, as they were.
  List<Project> _byActivity(List<Project> projects) {
    final latest = sidebarProjectActivity();
    final at = {for (final (i, project) in projects.indexed) project: i};
    return [...projects]..sort((a, b) {
      final (ta, tb) = (latest[a], latest[b]);
      if (ta != null && tb != null && ta != tb) return tb.compareTo(ta);
      if ((ta == null) != (tb == null)) return ta == null ? 1 : -1;
      return at[a]!.compareTo(at[b]!);
    });
  }

  /// Sidebar shortcuts in the order starred. Keep SSH aliases and paired
  /// desktop IDs in separate namespaces, even if their names are identical.
  final Set<String> _favoriteHosts = {};
  late final Set<String> favoriteHosts = UnmodifiableSetView(_favoriteHosts);

  void setFavoriteHost(String key, bool favorite) {
    final changed = favorite
        ? _favoriteHosts.add(key)
        : _favoriteHosts.remove(key);
    if (!changed) return;
    _save();
    notifyListeners();
  }

  // --- SSH hosts ------------------------------------------------------------

  /// The SSH hosts the user added, in that order.
  final List<String> _sshHosts = [];

  /// The SSH hosts the sidebar switches to, besides this machine: those
  /// added, then those of listed projects (opened before hosts were kept).
  List<String> get sshHosts => {
    ..._sshHosts,
    for (final project in sidebarProjects) ?project.host,
  }.toList();

  /// Keeps [host] among [sshHosts], with no project there yet. Added
  /// again, its projects taken off with it ([removeSshHost]) are listed
  /// again; not those the user took off one by one ([hideProject]), nor
  /// any as it is connected to again, kept already.
  void addSshHost(String host) {
    if (_sshHosts.contains(host)) return;
    _sshHosts.add(host);
    final hidden = {
      for (final project in _projects)
        if (project.host == host) project.path: ?_hiddenProjects[project.path],
    };
    if (hidden.isNotEmpty) {
      // Taken off with the host: at the time it went, the last.
      final removed = hidden.values.reduce((a, b) => a.isAfter(b) ? a : b);
      hidden.forEach((path, since) {
        if (since == removed) {
          _hiddenProjects.remove(path);
          _listUnlisted(path);
        }
      });
    }
    _save();
    notifyListeners();
  }

  /// Takes [host] off, its projects off the sidebar ([hideProject]):
  /// nothing of them is deleted. What the form saved of it goes.
  void removeSshHost(String host) {
    _sshHosts.remove(host);
    _favoriteHosts.remove('ssh:$host');
    _sshServers.remove(host);
    final now = DateTime.now();
    for (final project in _projects) {
      // Those off already stay as they were (see [addSshHost]).
      if (project.host == host) {
        _hiddenProjects.putIfAbsent(project.path, () => now);
      }
    }
    if (_sidebarHost == host) _sidebarHost = null;
    _save();
    notifyListeners();
  }

  /// The SSH host whose projects and agents the sidebar lists; null for
  /// this machine's (and while there is no host to switch to, or it lists
  /// all of them, [sidebarAllHosts]).
  String? get sidebarHost => switch (_sidebarHost) {
    final host? when !sidebarAllHosts && _isSshHost(host) => host,
    _ => null,
  };
  String? _sidebarHost;
  set sidebarHost(String? host) {
    if (host == _sidebarHost && !_sidebarAll) return;
    _sidebarHost = host;
    _sidebarAll = false;
    _save();
    notifyListeners();
    _listShownRemoteProjects();
  }

  /// Whether the sidebar lists the projects and agents of this machine and
  /// of every SSH host together (while there are hosts).
  bool get sidebarAllHosts => sidebarAllSelected && _isSshHost(null);

  /// The saved All selection, including when only paired desktops are listed.
  bool get sidebarAllSelected => _sidebarAll;
  bool _sidebarAll = false;

  /// Whether [host] is among [sshHosts] (any is, for null), without
  /// ordering the sidebar's projects: the sidebar asks it of each agent it
  /// lists ([listsHost]), on every key the window resolves.
  bool _isSshHost(String? host) =>
      (host == null ? _sshHosts.isNotEmpty : _sshHosts.contains(host)) ||
      _projects.any(
        (project) =>
            project.host != null &&
            (host == null || project.host == host) &&
            !isHidden(project),
      );
  set sidebarAllHosts(bool all) {
    if (all == _sidebarAll) return;
    _sidebarAll = all;
    _save();
    notifyListeners();
    if (all) _listShownRemoteProjects();
  }

  /// Whether the sidebar lists what is on [host] (this machine for null).
  bool listsHost(String? host) => sidebarAllHosts || host == sidebarHost;

  /// The projects the sidebar lists where it is: on its host, or all.
  List<Project> get sidebarProjectsHere =>
      sidebarAllHosts ? sidebarProjects : sidebarProjectsOn(sidebarHost);

  /// The servers the user saved with the app's form, by host (see
  /// [SshServer]): reached as saved rather than as the host's text says.
  final Map<String, SshServer> _sshServers = {};
  Map<String, SshServer> get sshServers => Map.unmodifiable(_sshServers);

  /// Saves [server] as [host]'s, kept among [sshHosts] and called [name]
  /// (by itself for none).
  void saveSshServer(String host, SshServer server, {String? name}) {
    _sshServers[host] = server;
    if (!_sshHosts.contains(host)) _sshHosts.add(host);
    name = name?.trim();
    if (name == null || name.isEmpty || name == host) {
      _hostNames.remove(host);
    } else {
      _hostNames[host] = name;
    }
    _save();
    notifyListeners();
  }

  /// Names the user gave SSH hosts, by host.
  final Map<String, String> _hostNames = {};

  /// What the app calls [host]: the name the user gave it, else itself (a
  /// WSL distribution by its name).
  String hostLabel(String host) =>
      _hostNames[host] ?? RemoteLocation.hostName(host);

  /// What a pane says [project] is: its name, and on another computer
  /// that computer's ([hostLabel]), `api · devbox`.
  String projectLabel(Project project) => switch (project.host) {
    final host? => '${project.name} · ${hostLabel(host)}',
    null => project.name,
  };

  /// Calls [host] [name]; by itself again when null or empty.
  void renameHost(String host, String? name) {
    name = name?.trim();
    final before = _hostNames[host];
    if (name == null || name.isEmpty || name == host) {
      _hostNames.remove(host);
    } else {
      _hostNames[host] = name;
    }
    if (_hostNames[host] == before) return;
    _save();
    notifyListeners();
  }

  /// What an SSH host's icon is kept under, as a project's is (see
  /// [iconOf], [setIcon]): a project of no folder, named after it.
  Project hostIconProject(String host) =>
      Project(hostLabel(host), '$_hostIcon$host');
  static const _hostIcon = 'ssh-host:';

  /// [sidebarProjects] on [host] (this machine's for null).
  List<Project> sidebarProjectsOn(String? host) => [
    for (final project in sidebarProjects)
      if (project.host == host) project,
  ];

  /// The sidebar lists where an agent picked is: its host's.
  void _followInSidebar(AgentThread thread) {
    final host = thread.project.host;
    if (listsHost(host) || isHidden(thread.project)) return;
    _sidebarHost = host;
    _save();
    _listShownRemoteProjects();
  }

  /// Moves [project] in [sidebarProjects] to just before [before], or
  /// last, among those pinned or among the rest, as it is (last there when
  /// [before] is of the others): all listed are in the user's order from
  /// then on, [ProjectSort.manual] (one not pinned dragged).
  void moveProject(Project project, {Project? before}) {
    final pinned = isPinnedProject(project);
    final order = [
      for (final other in sidebarProjects)
        if (isPinnedProject(other) == pinned && other != project) other,
    ];
    final at = before == null ? -1 : order.indexOf(before);
    order.insert(at < 0 ? order.length : at, project);
    final paths = [for (final project in order) project.path];
    final kept = pinned ? _pinnedProjects : _projectOrder;
    final rest = [
      for (final path in kept)
        if (!paths.contains(path)) path,
    ];
    kept
      ..clear()
      ..addAll([...paths, ...rest]);
    if (!pinned) _projectSort = ProjectSort.manual;
    _save();
    notifyListeners();
  }

  /// Pins or unpins [threads], saving and notifying once.
  void setPinnedAll(Iterable<AgentThread> threads, bool pinned) {
    final ordered = threads.toSet().toList();
    var changed = false;
    for (final thread in pinned ? ordered.reversed : ordered) {
      changed = _setPinned(thread, pinned, save: false) || changed;
    }
    if (!changed) return;
    _save();
    notifyListeners();
  }

  /// Archives or unarchives [threads], saving and notifying once.
  void setArchivedAll(Iterable<AgentThread> threads, bool archived) {
    // Their asides with them.
    final selected = {...threads, for (final t in threads) ...asidesOf(t)};
    var changed = false;
    for (final thread in selected) {
      changed =
          _setArchived(thread, archived, leave: false, save: false) || changed;
    }
    if (!changed) return;
    if (archived) _leaveMany(selected);
    _save();
    notifyListeners();
  }

  /// Deletes [threads], stopping them and removing their catalog records.
  void deleteAll(Iterable<AgentThread> threads) {
    // Their asides with them.
    final selected = {...threads, for (final t in threads) ...asidesOf(t)};
    var changed = false;
    for (final thread in selected) {
      changed = _delete(thread, leave: false, save: false) || changed;
    }
    if (!changed) return;
    _leaveMany(selected);
    // Kept until they left, for an aside to give way to its parent.
    final ids = {for (final thread in _threads) ?thread.id};
    _asides.removeWhere((id, _) => !ids.contains(id));
    _save();
    notifyListeners();
  }

  // --- Deleting a moment later ----------------------------------------------

  /// How long a deletion waits to be done ([deleteLater],
  /// [hideProjectLater], [deleteWorkspaceLater]), shown done meanwhile: as
  /// long as it can be called off.
  static const deleteDelay = Duration(seconds: 5);

  /// What waits to be done ([_later]).
  final Set<Timer> _waiting = {};

  /// Does [act] once [deleteDelay] is over. What calls it off is given
  /// back, [calledOff] then putting things as they were.
  VoidCallback _later(VoidCallback act, VoidCallback calledOff) {
    late final Timer timer;
    timer = Timer(deleteDelay, () {
      _waiting.remove(timer);
      act();
    });
    _waiting.add(timer);
    return () {
      if (!_waiting.remove(timer) || _disposed) return;
      timer.cancel();
      calledOff();
      notifyListeners();
    };
  }

  /// The agents to be deleted once [deleteDelay] is over ([deleteLater]).
  final Set<AgentThread> _deleting = {};

  /// Deletes [threads] (their asides with them) as [deleteAll] does, once
  /// [deleteDelay] is over; what calls it off is given back. Meanwhile
  /// nothing of them changes (nor if the app quits first), but they are
  /// not in [threads], so not on the sidebar nor the phone, nor in a pane.
  VoidCallback deleteLater(Iterable<AgentThread> threads) {
    final selected = {...threads, for (final t in threads) ...asidesOf(t)}
      ..removeWhere((t) => !_threads.contains(t) || _deleting.contains(t));
    if (selected.isEmpty) return () {};
    _deleting.addAll(selected);
    _leaveMany(selected);
    notifyListeners();
    return _later(() {
      _deleting.removeAll(selected);
      deleteAll(selected.where(_threads.contains));
    }, () => _deleting.removeAll(selected));
  }

  /// The projects to be taken off the sidebar once [deleteDelay] is over,
  /// by path ([hideProjectLater], [deleteWorkspaceLater]): hidden
  /// meanwhile, nothing kept of it.
  final Set<String> _hiding = {};

  /// [hideProject] once [deleteDelay] is over; what calls it off is given
  /// back.
  VoidCallback hideProjectLater(Project project) =>
      _hideLater(project.path, () => hideProject(project));

  /// [deleteWorkspace] once [deleteDelay] is over; what calls it off is
  /// given back.
  VoidCallback deleteWorkspaceLater(ProjectWorkspace workspace) =>
      _hideLater(workspace.path, () => deleteWorkspace(workspace));

  VoidCallback _hideLater(String path, VoidCallback act) {
    if (!_hiding.add(path)) return () {};
    notifyListeners();
    return _later(() {
      _hiding.remove(path);
      act();
    }, () => _hiding.remove(path));
  }

  /// Archives [project]'s agents (not a new one nothing was sent to): the
  /// folder goes with them, off the sidebar, its agents under Archived
  /// (back once one is unarchived, or the folder opened).
  void archiveAll(Project project) {
    setArchivedAll([
      for (final thread in [..._threads])
        if (thread.project == project && !thread.archived && !thread.untouched)
          thread,
    ], true);
    if (_threads.any((t) => t.project == project && t.archived)) {
      hideProject(project);
    }
  }

  /// Unarchives every archived agent ([where] there is one, those it takes).
  void unarchiveAll({bool Function(AgentThread thread)? where}) {
    for (final thread in _threads) {
      if (!thread.archived || !(where?.call(thread) ?? true)) continue;
      thread.archived = false;
      _keepMarks(thread);
      _unhide(thread.project.path);
    }
    notifyListeners();
  }

  /// Deletes every archived agent ([where] there is one, those it takes),
  /// each as [delete] does.
  void deleteArchived({bool Function(AgentThread thread)? where}) {
    deleteAll([
      for (final thread in [..._threads])
        if (thread.archived && (where?.call(thread) ?? true)) thread,
    ]);
  }

  // --- Workspaces -------------------------------------------------------------

  /// Where workspaces' folders are made.
  final ProjectWorkspaceDirectories workspaceDirectories;

  /// The multi-folder workspaces, by their folder's path, oldest first.
  final Map<String, ProjectWorkspace> _workspaces = {};

  List<ProjectWorkspace> get workspaces =>
      List.unmodifiable(_workspaces.values);

  /// The workspace whose folder is [path]; null for a folder's project.
  ProjectWorkspace? workspaceAt(String path) => _workspaces[path];

  /// [project]'s workspace; null when it is a folder.
  ProjectWorkspace? workspaceOf(Project project) => _workspaces[project.path];

  /// The folders added to projects' own, by the project's folder: its
  /// agents work across them too, its IDE shows each as a root besides
  /// its own (see [multiRootAt]).
  final Map<String, List<String>> _addedFolders = {};

  /// The folders of the projects with folders added to them.
  Iterable<String> get projectsWithFolders => _addedFolders.keys;

  /// The folders the project at [path] spans, as roots: a workspace's, or
  /// a project's with folders added to it ([ProjectWorkspace.inProject]);
  /// null for a folder's alone.
  ProjectWorkspace? multiRootAt(String path) =>
      _workspaces[path] ??
      switch (_addedFolders[path]) {
        final added? when added.isNotEmpty => ProjectWorkspace(
          id: '',
          name: _projectNamed(path).name,
          path: path,
          folders: [path, ...added],
          inProject: true,
        ),
        _ => null,
      };

  /// Whether folders can be added to the project at [path]: a workspace,
  /// or a folder of this machine.
  bool canAddFolders(String path) =>
      _workspaces.containsKey(path) || !RemoteLocation.isRemote(path);

  /// Adds [folder] to the project at [path] (see [canAddFolders]): its
  /// agents started from then on work in it too.
  void addFolder(String path, String folder) {
    if (_workspaces[path] case final multi?) {
      return addWorkspaceFolder(multi, folder);
    }
    final added = _addedFolders[path] ?? const [];
    if (!canAddFolders(path) || folder == path || added.contains(folder)) {
      return;
    }
    setAddedFolders(path, [...added, folder]);
  }

  /// Takes [folder] out of the project at [path]; nothing of it is
  /// deleted. Not the project's own.
  void removeFolder(String path, String folder) {
    if (_workspaces[path] case final multi?) {
      return removeWorkspaceFolder(multi, folder);
    }
    setAddedFolders(path, [
      for (final kept in _addedFolders[path] ?? const <String>[])
        if (kept != folder) kept,
    ]);
  }

  /// Has the project at [path] (a folder's, not a workspace's) have
  /// [folders] added to its own; none, it is its folder alone again.
  void setAddedFolders(String path, List<String> folders) {
    if (_workspaces.containsKey(path)) return;
    final added = [
      for (final folder in {...folders})
        if (folder != path) folder,
    ];
    if (listEquals(added, _addedFolders[path] ?? const [])) return;
    if (added.isEmpty) {
      _addedFolders.remove(path);
    } else {
      _addedFolders[path] = added;
    }
    _save();
    notifyListeners();
  }

  KernelWorkspace? _kernelWorkspace(String? cwd) =>
      switch (cwd == null ? null : multiRootAt(cwd)) {
        final multi? => KernelWorkspace(
          folders: multi.added,
          instructions: multi.systemPrompt,
        ),
        null when cwd != null => agentSetup?.call(cwd)?.workspace(),
        null => null,
      };

  /// Makes a workspace of [folders] named [name], listed first: new agents
  /// in it work across them. Null where workspaces cannot be kept (the
  /// web).
  ProjectWorkspace? createWorkspace(String name, List<String> folders) {
    final root = workspaceDirectories.root;
    if (root == null) return null;
    final id = _newWorkspaceId(root);
    final workspace = ProjectWorkspace(
      id: id,
      name: name.trim(),
      path: p.join(root, id),
      folders: [
        ...{...folders},
      ],
    );
    workspaceDirectories.write(workspace);
    _workspaces[workspace.path] = workspace;
    _openProject(workspace.path);
    _save();
    notifyListeners();
    return workspace;
  }

  String _newWorkspaceId(String root) {
    final now = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    var id = now;
    for (var n = 2; _workspaces.containsKey(p.join(root, id)); n++) {
      id = '$now-$n';
    }
    return id;
  }

  /// Renames [workspace], or has it hold [folders] instead: agents started
  /// from then on (and those that start again) work across those.
  void updateWorkspace(
    ProjectWorkspace workspace, {
    String? name,
    List<String>? folders,
  }) {
    final current = _workspaces[workspace.path];
    if (current == null) return;
    final updated = current.copyWith(
      name: name?.trim(),
      folders: folders == null
          ? null
          : [
              ...{...folders},
            ],
    );
    if (updated == current) return;
    workspaceDirectories.write(updated);
    _workspaces[updated.path] = updated;
    if (updated.name != current.name) {
      _replaceProject(updated.path, Project(updated.name, updated.path));
    }
    _save();
    notifyListeners();
  }

  /// Adds [folder] to [workspace], if not in it.
  void addWorkspaceFolder(ProjectWorkspace workspace, String folder) {
    final current = _workspaces[workspace.path] ?? workspace;
    if (current.folders.contains(folder)) return;
    updateWorkspace(current, folders: [...current.folders, folder]);
  }

  /// Takes [folder] out of [workspace]; nothing of it is deleted.
  void removeWorkspaceFolder(ProjectWorkspace workspace, String folder) {
    final current = _workspaces[workspace.path] ?? workspace;
    updateWorkspace(
      current,
      folders: [
        for (final kept in current.folders)
          if (kept != folder) kept,
      ],
    );
  }

  /// Forgets [workspace] and takes it off the sidebar. Its folders, and
  /// the sessions kept in it, stay as they are.
  void deleteWorkspace(ProjectWorkspace workspace) {
    if (_workspaces.remove(workspace.path) == null) return;
    _folders.remove(workspace.path);
    _hiddenProjects[workspace.path] = DateTime.now();
    _save();
    notifyListeners();
  }

  // --- A project's name and folder -------------------------------------------

  /// The names the user gave projects, by path: the app calls them so,
  /// their folders as they are.
  final Map<String, String> _projectNames = {};

  /// Calls [project] [name]; after its folder again when null, empty or
  /// that. A workspace is renamed with [updateWorkspace].
  void renameProject(Project project, String? name) {
    final path = project.path;
    if (_workspaces.containsKey(path)) return;
    name = name?.trim();
    final before = _projectNames[path];
    if (name == null || name.isEmpty || name == Project.at(path).name) {
      _projectNames.remove(path);
    } else {
      _projectNames[path] = name;
    }
    if (_projectNames[path] == before) return;
    _replaceProject(path, _projectNamed(path));
    _save();
    notifyListeners();
  }

  /// Whether [project] can be had in another folder ([relocateProject]):
  /// a folder of this machine, not a workspace.
  bool canRelocate(Project project) =>
      project.host == null && !_workspaces.containsKey(project.path);

  /// Has [project] be the folder [path] instead (its folder moved, say):
  /// the sessions its kernels keep for it move there (see [MovesSessions]),
  /// its agents listed there from then on, and what is kept of it (its
  /// name, icon, pin, order, drafts) goes along. Into a project listed
  /// already, the two are one. Not while one of its agents works, or shows
  /// in a window of its own.
  Future<ProjectRelocation> relocateProject(
    Project project,
    String path,
  ) async {
    final from = project.path;
    if (path == from) return ProjectRelocation.moved;
    if (!canRelocate(project) ||
        RemoteLocation.isRemote(path) ||
        _workspaces.containsKey(path)) {
      return ProjectRelocation.failed;
    }
    bool busy() => _threads.any(
      (thread) =>
          thread.project.path == from &&
          (_windowAgents.contains(thread) ||
              (thread.isOpen &&
                  (thread.status == ThreadStatus.running ||
                      thread.status == ThreadStatus.needsInput ||
                      thread.runsInBackground))),
    );
    if (busy()) return ProjectRelocation.busy;
    final kept = <(KernelDescriptor, SessionRecord)>[];
    try {
      for (final kernel in kernels) {
        if (kernel.catalog case final MovesSessions catalog) {
          await catalog.moveSessions(from, path);
        }
      }
      for (final kernel in kernels) {
        for (final session
            in await kernel.catalog?.sessionsIn(path) ?? const []) {
          kept.add((kernel, session));
        }
      }
    } on Object {
      return ProjectRelocation.failed;
    }
    if (_disposed) return ProjectRelocation.failed;
    _relocate(from, path, kept);
    return ProjectRelocation.moved;
  }

  /// The project at [from] at [to] instead, its agents those [kept] there
  /// now (see [relocateProject]).
  void _relocate(
    String from,
    String to,
    List<(KernelDescriptor, SessionRecord)> kept,
  ) {
    _rekey(from, to);
    final listed = _projects.where((p) => p.path == to).firstOrNull;
    final project = listed ?? _projectNamed(to);
    final at = _projects.indexWhere((p) => p.path == from);
    if (listed != null) {
      if (at >= 0) _projects.removeAt(at);
    } else if (at >= 0) {
      _projects[at] = project;
    } else {
      _projects.insert(0, project);
    }
    // Its agents listed again, as kept there now: opened from there.
    final gone = [
      for (final thread in _threads)
        if (thread.project.path == from) thread,
    ];
    final ids = {for (final thread in gone) thread: thread.id};
    gone.forEach(_drop);
    for (final (kernel, session) in kept) {
      _addKept(kernel, project, session);
    }
    final heirs = <AgentThread, AgentThread>{};
    AgentThread heirOf(AgentThread thread) => heirs[thread] ??=
        switch (ids[thread]) {
          final id? => _threadWithId(id),
          null => null,
        } ??
        _threads
            .where(
              (t) =>
                  t.project == project &&
                  _isUntouched(t) &&
                  !_hasPane(t) &&
                  !heirs.containsValue(t),
            )
            .firstOrNull ??
        _newThread(project);
    for (final thread in gone) {
      if (!_grid.contains(thread)) continue;
      final heir = heirOf(thread);
      if (_grid.contains(heir)) {
        _grid.remove(thread);
      } else {
        _grid.replace(thread, heir);
      }
    }
    if (_selected case final selected? when gone.contains(selected)) {
      _focus(heirOf(selected));
    }
    // The IDE's tabs: by their sessions' ids, the agents listed again
    // taking them once asked for (see [ideChats]).
    final tabs = _ideChats.remove(from);
    final shown = _ideChatShown.remove(from);
    for (final list in _ideChats.values) {
      list.removeWhere((tab) => gone.contains(tab) && ids[tab] == null);
      for (final (i, tab) in list.indexed) {
        if (ids[tab] case final id?) list[i] = id;
      }
    }
    for (final MapEntry(key: folder, value: tab) in [
      ..._ideChatShown.entries,
    ]) {
      if (gone.contains(tab)) {
        if (ids[tab] case final id?) {
          _ideChatShown[folder] = id;
        } else {
          _ideChatShown.remove(folder);
        }
      }
    }
    if (tabs != null) {
      final there = _ideChats.putIfAbsent(to, () => []);
      for (final tab in tabs) {
        final kept = gone.contains(tab) ? ids[tab] : tab;
        if (kept != null && !there.contains(kept)) there.add(kept);
      }
      final shownThere = gone.contains(shown) ? ids[shown] : shown;
      if (shownThere != null) _ideChatShown.putIfAbsent(to, () => shownThere);
    }
    if (to == _ideFolder || _windowFolders.contains(to)) _ensureIdeChat(to);
    _save();
    notifyListeners();
  }

  /// What is kept of the project at [from], kept of [to]'s instead; what
  /// [to] has of its own stays.
  void _rekey(String from, String to) {
    void move<V>(Map<String, V> map) {
      if (!map.containsKey(from)) return;
      final value = map.remove(from) as V;
      map.putIfAbsent(to, () => value);
    }

    void replace(List<String> list) {
      final at = list.indexOf(from);
      if (at < 0) return;
      if (list.contains(to)) {
        list.removeAt(at);
      } else {
        list[at] = to;
      }
    }

    move(_projectNames);
    move(_projectIcons);
    move(_addedFolders);
    move(_order);
    move(_ideViews);
    _hiddenProjects
      ..remove(from)
      ..remove(to);
    replace(_projectOrder);
    replace(_pinnedProjects);
    replace(_recentFolders);
    _folders.remove(from);
    // Listed next run though no session is kept there (see [_forgetGone]).
    if (!_folders.contains(to)) _folders.add(to);
    for (final groups in [_collapsedGroups, _expandedGroups]) {
      if (groups.remove(projectGroup(from))) groups.add(projectGroup(to));
    }
    if (_ideFolder == from) _ideFolder = to;
    // A new agent's there takes it.
    _newDrafts.remove(from);
    if (_drafts.remove('$_newDraft$from') case final draft?) {
      _drafts.putIfAbsent('$_newDraft$to', () => draft);
      _newDrafts.add(to);
      _saveDrafts();
    }
  }

  /// Takes [thread] off the list, to be listed again from where its
  /// session is kept now: nothing of it forgotten, its session closed.
  void _drop(AgentThread thread) {
    _grid.forget(thread);
    final listener = _listeners.remove(thread);
    if (listener != null) thread.session.removeListener(listener);
    _snapshots.remove(thread);
    _turnsRun.remove(thread);
    _draftKeys.remove(thread);
    _ideChatsUnkept.remove(thread);
    _threads.remove(thread);
    if (thread.isOpen) {
      thread.session
        ..stop()
        ..dispose();
    }
  }

  // --- Project icons --------------------------------------------------------

  /// The pictures uploaded as icons, shared by the projects.
  final IconLibrary icons;

  /// What each project shows in place of its folder, by path.
  final Map<String, ProjectIcon> _projectIcons = {};

  /// The icons last picked, the last first.
  List<ProjectIcon> get recentIcons => List.unmodifiable(_recentIcons);
  final List<ProjectIcon> _recentIcons = [];
  static const _keptRecentIcons = 16;

  /// [project]'s icon; null for its folder.
  ProjectIcon? iconOf(Project project) => _projectIcons[project.path];

  /// Gives [project] [icon], or its folder back when null; [remember]
  /// notes it among the [recentIcons].
  void setIcon(Project project, ProjectIcon? icon, {bool remember = true}) {
    if (icon == null) {
      _projectIcons.remove(project.path);
    } else {
      _projectIcons[project.path] = icon;
      if (remember) _remember(icon);
    }
    _save();
    notifyListeners();
  }

  /// Notes [icon], picked for something else than a project (an upstream
  /// of models), among the [recentIcons].
  void rememberIcon(ProjectIcon icon) {
    _remember(icon);
    _save();
    notifyListeners();
  }

  void _remember(ProjectIcon icon) {
    _recentIcons
      ..remove(icon)
      ..insert(0, icon);
    if (_recentIcons.length > _keptRecentIcons) {
      _recentIcons.removeRange(_keptRecentIcons, _recentIcons.length);
    }
  }

  /// Whose pictures the emoji are drawn from ([EmojiSheet.style]); null
  /// until the user picks, for the system's own.
  EmojiStyle? _emojiStyle;

  void setEmojiStyle(EmojiStyle style) {
    if (style == _emojiStyle) return;
    _emojiStyle = style;
    EmojiSheet.style.value = style;
    _save();
    notifyListeners();
  }

  /// A picture deleted from the library: the projects that showed it show
  /// their folder again.
  void _forgetIconImage(String id) {
    final icon = LibraryIcon(id);
    final count = _projectIcons.length + _recentIcons.length;
    _projectIcons.removeWhere((_, value) => value == icon);
    _recentIcons.remove(icon);
    if (_projectIcons.length + _recentIcons.length == count) return;
    _save();
    notifyListeners();
  }

  /// Names the user gave sessions whose CLI was not running, by id: it
  /// takes them once it is, until then the catalog lists the old title.
  final Map<String, String> _names = {};

  /// Folders opened where no kernel keeps a session yet, or where it kept
  /// none since the last one was deleted; those in the system's temporary
  /// folder opened here, sessions kept there or not.
  final List<String> _folders = [];

  /// Forgets what was kept for sessions and folders the catalogs no longer
  /// list as such ([listed]: the project paths they do).
  void _forgetGone(Set<String> listed) {
    final titles = {
      for (final thread in _threads)
        if (thread.record case final record?) record.id: record.title,
    };
    final count = _pinned.length + _archived.length + _folders.length;
    final names = _names.length;
    _pinned.retainAll(titles.keys);
    _archived.retainAll(titles.keys);
    // A name the catalog lists is the CLI's now.
    _names.removeWhere((id, name) => titles[id] == null || titles[id] == name);
    // Not one in the temporary folder: listed only for being kept here
    // (see [isHidden]).
    _folders.removeWhere(
      (path) => listed.contains(path) && !inTempFolder(path),
    );
    final paths = {for (final project in _projects) project.path};
    bool gone(String group) =>
        group.startsWith(projectGroup('')) &&
        !paths.contains(group.substring(projectGroup('').length));
    int size() => Object.hashAll([
      _collapsedGroups.length,
      _expandedGroups.length,
      _projectOrder.length,
      _pinnedProjects.length,
      _hiddenProjects.length,
      _order.length,
      _projectIcons.length,
      _projectNames.length,
      _addedFolders.length,
      for (final order in _order.values) order.length,
    ]);
    final before = size();
    _collapsedGroups.removeWhere(gone);
    _expandedGroups.removeWhere(gone);
    _projectOrder.retainWhere(paths.contains);
    _pinnedProjects.retainWhere(paths.contains);
    _hiddenProjects.removeWhere((path, _) => !paths.contains(path));
    _order.removeWhere((path, _) => !paths.contains(path));
    _projectIcons.removeWhere(
      (path, _) => !paths.contains(path) && !path.startsWith(_hostIcon),
    );
    _projectNames.removeWhere((path, _) => !paths.contains(path));
    _addedFolders.removeWhere((path, _) => !paths.contains(path));
    for (final order in _order.values) {
      order.retainWhere(titles.containsKey);
    }
    final ids = {...titles.keys, for (final thread in _threads) ?thread.id};
    final asides = _forgetGoneAsides(ids);
    final drafts = _drafts.length;
    _drafts.removeWhere(
      (key, _) => key.startsWith(_newDraft)
          ? !paths.contains(key.substring(_newDraft.length))
          : !ids.contains(key),
    );
    if (_drafts.length != drafts) _saveDrafts();
    for (final tabs in _ideChats.values) {
      tabs.removeWhere((tab) => tab is String && !titles.containsKey(tab));
    }
    _ideChatShown.removeWhere(
      (_, tab) => tab is String && !titles.containsKey(tab),
    );
    if (_pinned.length + _archived.length + _folders.length != count ||
        _names.length != names ||
        asides ||
        size() != before) {
      _save();
    }
  }

  // --- Drafts ---------------------------------------------------------------

  /// What is typed and not sent in each agent's composer, kept between
  /// runs apart from [_store] (written as it is typed): by session id, or
  /// [_newDraft] and the project's path for a new agent's.
  final PreferenceStore? _draftStore;
  final Map<String, Map<String, Object?>> _drafts = {};
  static const _newDraft = 'new:';

  /// Projects whose new agent's draft no agent of this run has taken yet:
  /// the first new agent there does.
  final Set<String> _newDrafts = {};

  /// The key each agent's draft was last kept under: a new agent's moves
  /// to its session's.
  final Map<AgentThread, String> _draftKeys = {};
  Timer? _draftTimer;

  Future<void> _restoreDrafts() async {
    final kept = await _draftStore?.read() ?? const {};
    var healed = false;
    for (final MapEntry(:key, :value) in kept.entries) {
      if (value is Map<String, Object?>) {
        if (value['text'] case final String text) {
          final next = offloadComposerContent(text);
          if (!identical(next, text) && next != text) {
            final base = (value['base'] as int? ?? next.length).clamp(
              0,
              next.length,
            );
            final extent = (value['extent'] as int? ?? next.length).clamp(
              0,
              next.length,
            );
            _drafts[key] = {
              ...value,
              'text': next,
              'base': base,
              'extent': extent,
            };
            healed = true;
          } else {
            _drafts[key] = value;
          }
        } else {
          _drafts[key] = value;
        }
      }
      if (key.startsWith(_newDraft)) {
        _newDrafts.add(key.substring(_newDraft.length));
      }
    }
    if (healed) _writeDrafts();
  }

  /// Puts back [thread]'s draft from the last run, and keeps it as it
  /// changes.
  void _followDraft(AgentThread thread) {
    final draft = thread.session.draft;
    final id = thread.id;
    final key = id ?? '$_newDraft${thread.project.path}';
    if (id != null || _newDrafts.remove(thread.project.path)) {
      if (_drafts[key] case final kept?) {
        if (_decodeDraft(kept, draft)) {
          _drafts[key] = _encodeDraft(draft);
          _saveDrafts();
        }
      }
    }
    draft.onSaved = () => _draftChanged(thread);
  }

  void _draftChanged(AgentThread thread) {
    final draft = thread.session.draft;
    final key = thread.id ?? '$_newDraft${thread.project.path}';
    if (_draftKeys[thread] case final was? when was != key) {
      _drafts.remove(was);
    }
    _draftKeys[thread] = key;
    // Its things are no space.
    final empty = !hasNonWhitespace(draft.content!) && draft.images.isEmpty;
    if (empty) {
      if (_drafts.remove(key) == null) return;
    } else {
      _drafts[key] = _encodeDraft(draft);
    }
    _saveDrafts();
  }

  /// As the app quits: the messages queued in each conversation would go
  /// with the turn the quit stops. Each goes back in its composer instead,
  /// after what is typed there, to be sent again; kept before this returns.
  Future<void> keepQueued() async {
    var kept = false;
    for (final thread in _threads) {
      if (!thread.isOpen) continue;
      final queued = [
        for (final (_, message) in thread.session.queued)
          // Typed by the user; not a report another agent sent.
          if (message.fromAgent == null && message.fromSession == null) message,
      ];
      if (queued.isEmpty) continue;
      _appendQueued(thread.session, queued);
      _draftChanged(thread);
      kept = true;
    }
    if (!kept) return;
    _draftTimer?.cancel();
    await _draftStore?.write({..._drafts}).catchError((Object error) {
      debugPrint('Workspace drafts not kept: $error');
    });
  }

  static void _appendQueued(ChatSession session, List<UserMessageItem> queued) {
    final draft = session.draft;
    final typed = draft.content ?? '';
    final images = [...draft.images];
    final used = {for (final image in images) ?image.number};
    // Reserve the original numbers of later messages, including held ones.
    late var last = [
      ...used,
      for (final message in queued)
        for (final image in message.images) ?image.number,
    ].fold(session.lastImageNumber, math.max);

    final parts = [if (typed.trim().isNotEmpty) typed];
    for (final message in queued) {
      if (message.images.isEmpty) {
        parts.add(message.text);
        continue;
      }
      // Each message's references belong to its own images. The composer
      // sends only the images its draft refers to with an embed.
      final numbers = <int, int>{};
      final unreferenced = <int>{};
      for (final image in message.images) {
        final original = image.number;
        final number = original == null || used.contains(original)
            ? ++last
            : original;
        used.add(number);
        images.add(image.withNumber(number));
        if (original != null) numbers[original] ??= number;
        unreferenced.add(number);
      }
      final content = message.text.replaceAllMapped(imageReferencePattern, (
        match,
      ) {
        final number = numbers[int.tryParse(match[1]!)];
        if (number == null) return match[0]!;
        unreferenced.remove(number);
        return ComposerImageEmbed.of(number).atom;
      });
      parts.add(
        [
          for (final number in unreferenced) ComposerImageEmbed.of(number).atom,
          if (content.isNotEmpty) content,
        ].join(' '),
      );
    }
    final text = parts.join('\n\n');
    draft
      ..content = text
      ..selection = TextSelection.collapsed(offset: text.length)
      ..images = images;
  }

  void _forgetDraft(String id) {
    if (_drafts.remove(id) != null) _saveDrafts();
  }

  /// Written a moment after typing stops, not on every key.
  void _saveDrafts() {
    if (_draftStore == null) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 500), _writeDrafts);
  }

  void _writeDrafts() => unawaited(
    _draftStore?.write({..._drafts}).catchError((Object error) {
      debugPrint('Workspace drafts not kept: $error');
    }),
  );

  static Map<String, Object?> _encodeDraft(ComposerDraft draft) => {
    'text': draft.content,
    'base': draft.selection.baseOffset,
    'extent': draft.selection.extentOffset,
    'images': [
      for (final image in draft.images)
        {
          'bytes': _base64Of(image),
          'mediaType': image.mediaType,
          'name': ?image.name,
          'number': ?image.number,
        },
    ],
  };

  /// Each picture's bytes as base64, made once: a draft is encoded again
  /// on every key, its pictures (megabytes each) with it (E0A7T8YQ).
  static final _base64 = Expando<String>();

  static String _base64Of(ImageAttachment image) =>
      _base64[image.picture] ??= base64Encode(image.bytes);

  /// A draft's picture from its [base64], kept for it.
  static ImageAttachment _pictureOf(
    String base64, {
    required String mediaType,
    String? name,
    int? number,
  }) {
    final image = ImageAttachment(
      bytes: base64Decode(base64),
      mediaType: mediaType,
      name: name,
      number: number,
    );
    _base64[image.picture] = base64;
    return image;
  }

  /// Into [draft]; nothing of one that cannot be read. Returns true when an
  /// oversized draft was offloaded to [PasteStore] so the caller persists the
  /// shrunk draft back to `drafts.json`.
  static bool _decodeDraft(Map<String, Object?> kept, ComposerDraft draft) {
    try {
      final images = [
        for (final image in kept['images']! as List<Object?>)
          if (image case {
            'bytes': final String bytes,
            'mediaType': final String mediaType,
          })
            _pictureOf(
              bytes,
              mediaType: mediaType,
              name: image['name'] as String?,
              number: image['number'] as int?,
            ),
      ];
      var base = kept['base']! as int;
      var extent = kept['extent']! as int;
      final String rawContent;
      if (kept['text'] case final String text) {
        rawContent = text;
      } else {
        // Kept as the old editor's operations, by a version before: as
        // plain text, not with a style kept from before the composer's
        // text was kept plain (a header ⌘2 made, several times its size).
        final converted = composerContentFromOps(
          kept['content']! as List<Object?>,
        );
        rawContent = converted.content;
        base = converted.offset(base);
        extent = converted.offset(extent);
      }
      final content = offloadComposerContent(rawContent);
      final healed = !identical(content, rawContent) && content != rawContent;
      final selection = TextSelection(
        baseOffset: base.clamp(0, content.length),
        extentOffset: extent.clamp(0, content.length),
      );
      draft
        ..content = content
        ..selection = selection
        ..images = images;
      return healed;
    } on Object {
      // Kept by another version, or broken: not put back.
      return false;
    }
  }

  // --- Color theme --------------------------------------------------------

  /// The `workbench.colorTheme` setting.
  @override
  String? get colorThemeSetting => _colorTheme;
  String? _colorTheme;

  /// The current theme as `ColorThemeData.toStorage` keeps it.
  @override
  String? get colorThemeData => _colorThemeData;
  String? _colorThemeData;
  bool _colorThemeStored = false;

  @override
  bool get autoDetectColorScheme => _autoDetectColorScheme;
  bool _autoDetectColorScheme = false;

  @override
  Future<void> storeColorTheme({
    required String setting,
    String? data,
    bool autoDetectColorScheme = false,
    bool cacheOnly = false,
  }) async {
    if (cacheOnly) {
      await _restoring;
      if (_colorThemeData == data) return;
      final old = _colorThemeData;
      _colorThemeData = data;
      try {
        await _writePreferences();
      } catch (_) {
        if (_colorThemeData == data) _colorThemeData = old;
        rethrow;
      }
      return;
    }
    final old = (
      _colorTheme,
      _colorThemeData,
      _autoDetectColorScheme,
      _colorThemeStored,
    );
    _colorTheme = setting;
    _colorThemeData = data;
    _autoDetectColorScheme = autoDetectColorScheme;
    _colorThemeStored = true;
    try {
      // Not before what was kept is read: that would be written over.
      await _restoring;
      await _writePreferences();
    } catch (_) {
      if (_colorTheme == setting &&
          _colorThemeData == data &&
          _autoDetectColorScheme == autoDetectColorScheme) {
        _colorTheme = old.$1;
        _colorThemeData = old.$2;
        _autoDetectColorScheme = old.$3;
        _colorThemeStored = old.$4;
      }
      rethrow;
    }
  }

  /// What was kept, read once [load] has read it.
  Future<void> get restored => _restoring;
  Future<void> _restoring = Future.value();

  final PreferenceStore? _store;

  Future<void> _restore() async {
    await _restoreDrafts();
    final store = _store;
    if (store == null) return;
    final kept = await store.read();
    if (kept['handoffs'] case final List histories) {
      for (final raw in histories) {
        if (KernelHandoff.read(raw) case final history?) _indexHandoff(history);
      }
    }
    Map<String, String> strings(Object? raw) => {
      if (raw is Map)
        for (final MapEntry(:key, :value) in raw.entries)
          if ((key, value) case (final String key, final String value))
            key: value,
    };
    if (kernels.where((k) => k.id == kept['kernel']).firstOrNull
        case final kernel?) {
      _preferredKernel = kernel;
    }
    // The file manager was kept as `finder` before it was `folder`.
    final editor = kept['editor'] == 'finder'
        ? Editor.folder.name
        : kept['editor'];
    if (Editor.availableEditors.where((e) => e.name == editor).firstOrNull
        case final editor?) {
      _preferredEditor = editor;
    }
    _paneTabs = kept['paneTabs'] == true;
    if (kept['layout'] == WorkspaceLayout.ide.name) {
      _layout = WorkspaceLayout.ide;
    }
    _settings.addAll(strings(kept['settings']));
    // Plan belongs to one session, never to the next new conversation.
    if (_settings[KernelChoiceKind.mode.name] == 'plan') {
      _settings.remove(KernelChoiceKind.mode.name);
    }
    // A provider's model's context (by its number of tokens) was kept as
    // shown, picked or not, before #914: let go once, for each to follow
    // its upstream until one is picked.
    if (kept['contextPicks'] != 1) {
      _settings.removeWhere(
        (key, value) =>
            key.startsWith(modelSettingKey(KernelChoiceKind.context, '')) &&
            int.tryParse(value) != null,
      );
    }
    _welcomed = kept['welcomed'] == true;
    if (kept['welcomeDemo']
        case {'folder': final String folder, 'at': final String at}
        when DateTime.tryParse(at) != null) {
      _welcomeDemo = (folder: folder, at: DateTime.parse(at));
    }
    if (kept['ignoredRecommendations'] case final List<Object?> ignored) {
      _ignoredRecommendations.addAll(ignored.whereType<String>());
    }
    if (kept['agents'] case final Map<Object?, Object?> agents) {
      for (final MapEntry(:key, :value) in agents.entries) {
        if (key is String) _agentSettings[key] = strings(value);
      }
    }
    if (kept['sidebar'] case final Map<Object?, Object?> sidebar) {
      Iterable<String> list(String key) => switch (sidebar[key]) {
        final List<Object?> list => list.whereType<String>(),
        _ => const [],
      };
      if (sidebar['grouping'] case final String grouping) {
        _sidebarGrouping = grouping;
      }
      if (sidebar['projectSort'] case final String sort) {
        _projectSort = ProjectSort.values.asNameMap()[sort];
      }
      _collapsedGroups.addAll(list('collapsed'));
      _showArchived = sidebar['showArchived'] == true;
      _pinned.addAll(list('pinned'));
      _archived.addAll(list('archived'));
      _names.addAll(strings(sidebar['names']));
      _folders.addAll(list('folders'));
      _expandedGroups.addAll(list('expanded'));
      _projectOrder.addAll(list('projectOrder'));
      _pinnedProjects.addAll(list('pinnedProjects'));
      _sshHosts.addAll(list('sshHosts'));
      _favoriteHosts.addAll(list('favoriteHosts'));
      _hostNames.addAll(strings(sidebar['hostNames']));
      _projectNames.addAll(strings(sidebar['projectNames']));
      if (sidebar['sshServers'] case final Map<Object?, Object?> servers) {
        for (final MapEntry(:key, :value) in servers.entries) {
          final server = SshServer.fromJson(value);
          if (key is String && server != null) _sshServers[key] = server;
        }
      }
      if (sidebar['host'] case final String host) _sidebarHost = host;
      _sidebarAll = sidebar['allHosts'] == true;
      for (final MapEntry(:key, :value) in strings(
        sidebar['hiddenProjects'],
      ).entries) {
        if (DateTime.tryParse(value) case final since?) {
          _hiddenProjects[key] = since;
        }
      }
      if (sidebar['order'] case final Map<Object?, Object?> order) {
        for (final MapEntry(:key, :value) in order.entries) {
          if ((key, value) case (final String path, final List<Object?> ids)) {
            _order[path] = ids.whereType<String>().toList();
          }
        }
      }
      if (sidebar['asides'] case final Map<Object?, Object?> asides) {
        for (final MapEntry(:key, :value) in asides.entries) {
          if ((key, value) case (
            final String id,
            {'parent': final String parent, 'from': final String from},
          )) {
            _asides[id] = (
              parent: parent,
              from: from,
              at: (value as Map)['at'] as String?,
            );
          }
        }
      }
      if (sidebar['foldedAsides'] case final List<Object?> folded) {
        _foldedAsides.addAll(folded.whereType<String>());
      }
      if (sidebar['foldedLinkedAsides'] case final List<Object?> folded) {
        _foldedLinkedAsides.addAll(folded.whereType<String>());
      }
    }
    if (kept['workspaces'] case final List<Object?> workspaces) {
      final root = workspaceDirectories.root;
      for (final json in workspaces) {
        if (ProjectWorkspace.fromJson(json, root: root) case final workspace?) {
          _workspaces[workspace.path] = workspace;
        }
      }
    }
    if (kept['addedFolders'] case final Map<Object?, Object?> added) {
      for (final MapEntry(:key, :value) in added.entries) {
        if ((key, value) case (final String path, final List<Object?> folders)
            when folders.isNotEmpty) {
          _addedFolders[path] = folders.whereType<String>().toList();
        }
      }
    }
    if (kept['projectIcons'] case final Map<Object?, Object?> icons) {
      for (final MapEntry(:key, :value) in icons.entries) {
        if ((key, ProjectIcon.fromJson(value)) case (
          final String path,
          final icon?,
        )) {
          _projectIcons[path] = icon;
        }
      }
    }
    if (kept['recentIcons'] case final List<Object?> recent) {
      _recentIcons.addAll(recent.map(ProjectIcon.fromJson).nonNulls);
    }
    if (EmojiStyle.values.asNameMap()[kept['emojiStyle']] case final style?) {
      _emojiStyle = style;
      EmojiSheet.style.value = style;
    }
    if (kept['chat'] case final Map<Object?, Object?> chat) {
      _keptChatView = chat;
    }
    if (kept['ide'] case final Map<Object?, Object?> ide) {
      Iterable<String> list(Object? raw) => switch (raw) {
        final List<Object?> list => list.whereType<String>(),
        _ => const [],
      };
      if (ide['folder'] case final String folder) _ideFolder = folder;
      _recentFolders.addAll(list(ide['recentFolders']));
      _recentFiles.addAll(list(ide['recentFiles']));
      if (ide['views'] case final Map<Object?, Object?> views) {
        for (final MapEntry(:key, :value) in views.entries) {
          if ((key, value) case (final String folder, final Map view)) {
            _ideViews[folder] = view.cast<String, Object?>();
          }
        }
      }
      if (ide['chats'] case final Map<Object?, Object?> chats) {
        for (final MapEntry(:key, :value) in chats.entries) {
          if ((key, value) case (
            final String folder,
            final Map<Object?, Object?> chat,
          )) {
            _ideChats[folder] = [...list(chat['tabs'])];
            if (chat['shown'] case final String id) _ideChatShown[folder] = id;
          }
        }
      }
    }
    if (kept['sidePanel'] case final Map<Object?, Object?> panel) {
      _sidePanelView = panel.cast<String, Object?>();
    }
    if (kept['remoteBrowser'] case final Map<Object?, Object?> view) {
      _remoteBrowserView = view.cast<String, Object?>();
    }
    if (kept['remoteLocations'] case final Map<Object?, Object?> hosts) {
      for (final MapEntry(:key, :value) in hosts.entries) {
        if (key is String && value is List) {
          _remoteLocations[key] = [...value.whereType<String>()];
        }
      }
    }
    if (!_colorThemeStored) {
      _autoDetectColorScheme = kept['autoDetectColorScheme'] == true;
      if (kept['colorTheme'] case final String setting) _colorTheme = setting;
      if (kept['colorThemeData'] case final String data) {
        _colorThemeData = data;
      }
    }
  }

  void _save() => unawaited(
    _writePreferences().catchError((Object error) {
      debugPrint('Workspace preferences not kept: $error');
    }),
  );

  Future<void> _writePreferences() async {
    await _store?.write({
      'kernel': _preferredKernel.id,
      'editor': _preferredEditor.name,
      'layout': _layout.name,
      if (_paneTabs) 'paneTabs': true,
      'settings': _settings,
      'contextPicks': 1,
      'agents': _agentSettings,
      if (_handoffs.isNotEmpty)
        'handoffs': [for (final history in _handoffs) history.toJson()],
      'ignoredRecommendations': [..._ignoredRecommendations],
      if (_welcomed) 'welcomed': true,
      if (_welcomeDemo case (:final folder, :final at))
        'welcomeDemo': {'folder': folder, 'at': at.toIso8601String()},
      'sidebar': {
        'grouping': ?_sidebarGrouping,
        'projectSort': ?_projectSort?.name,
        'collapsed': [..._collapsedGroups],
        'showArchived': _showArchived,
        'pinned': [..._pinned],
        'archived': [..._archived],
        'names': {..._names},
        'folders': [..._folders],
        'expanded': [..._expandedGroups],
        'projectOrder': [..._projectOrder],
        'pinnedProjects': [..._pinnedProjects],
        'sshHosts': [..._sshHosts],
        if (_favoriteHosts.isNotEmpty) 'favoriteHosts': [..._favoriteHosts],
        'hostNames': {..._hostNames},
        'projectNames': {..._projectNames},
        'sshServers': {
          for (final MapEntry(:key, :value) in _sshServers.entries)
            key: value.toJson(),
        },
        'host': ?_sidebarHost,
        if (_sidebarAll) 'allHosts': true,
        'hiddenProjects': {
          for (final MapEntry(:key, :value) in _hiddenProjects.entries)
            key: value.toIso8601String(),
        },
        'order': {
          for (final MapEntry(:key, :value) in _order.entries) key: [...value],
        },
        'asides': {
          for (final MapEntry(key: id, value: aside) in _asides.entries)
            id: {'parent': aside.parent, 'from': aside.from, 'at': ?aside.at},
        },
        'foldedAsides': [..._foldedAsides],
        'foldedLinkedAsides': [..._foldedLinkedAsides],
      },
      'ide': {
        'folder': ?_ideFolder,
        'recentFolders': [..._recentFolders],
        'recentFiles': [..._recentFiles],
        // Those of the folders still recent.
        'views': {
          for (final MapEntry(key: folder, :value) in _ideViews.entries)
            if (folder == _ideFolder || _recentFolders.contains(folder))
              folder: value,
        },
        'chats': {
          for (final MapEntry(key: folder, value: tabs) in _ideChats.entries)
            if (_keptTabs(tabs) case final ids when ids.isNotEmpty)
              folder: {'tabs': ids, 'shown': ?_keptTab(_ideChatShown[folder])},
        },
      },
      'workspaces': [
        for (final workspace in _workspaces.values) workspace.toJson(),
      ],
      'addedFolders': _addedFolders,
      'projectIcons': {
        for (final MapEntry(:key, :value) in _projectIcons.entries)
          key: value.toJson(),
      },
      'recentIcons': [for (final icon in _recentIcons) icon.toJson()],
      'emojiStyle': ?_emojiStyle?.name,
      'chat': ?_chatViewToSave(),
      'sidePanel': ?_sidePanelView,
      'remoteBrowser': ?_remoteBrowserView,
      if (_remoteLocations.isNotEmpty) 'remoteLocations': _remoteLocations,
      'colorTheme': ?_colorTheme,
      'colorThemeData': ?_colorThemeData,
      if (_autoDetectColorScheme) 'autoDetectColorScheme': true,
    });
  }

  /// The panes to save: as kept, until [load] has shown them again.
  Object? _chatViewToSave() {
    if (!_chatViewRestored) return _keptChatView;
    final view = _chatView;
    _chatViewSaved = jsonEncode(view);
    return view;
  }

  /// An IDE tab as kept: its session's id, none for a new agent's.
  static String? _keptTab(Object? tab) => switch (tab) {
    final String id => id,
    final AgentThread thread => thread.id,
    _ => null,
  };

  static List<String> _keptTabs(List<Object> tabs) => [
    for (final tab in tabs) ?_keptTab(tab),
  ];

  /// Keeps [thread]'s choices for when it is opened again, e.g. after a
  /// restart. True if they changed.
  bool _keepChoices(AgentThread thread, _Snapshot snapshot) {
    final id = thread.isOpen ? thread.session.sessionId : thread.record?.id;
    if (id == null) return false;
    final kept = _agentSettings[id];
    final choices = {
      for (final (kind, value) in [
        (KernelChoiceKind.mode, snapshot.mode),
        if (snapshot.permissionScope == null)
          (
            KernelChoiceKind.permission,
            snapshot.permission ?? kept?[KernelChoiceKind.permission.name],
          ),
        (KernelChoiceKind.model, snapshot.model),
        (KernelChoiceKind.effort, snapshot.effort),
        (KernelChoiceKind.context, snapshot.context),
        (KernelChoiceKind.fast, snapshot.fast),
      ])
        kind.name: ?value,
      for (final entry in kept?.entries ?? <String, String>{}.entries)
        if (entry.key.startsWith('${KernelChoiceKind.fast.name}@'))
          entry.key: entry.value,
      if (snapshot.model case final model? when snapshot.fast != null)
        modelSettingKey(KernelChoiceKind.fast, model): snapshot.fast!,
    };
    if (choices.isEmpty || mapEquals(choices, kept)) {
      return false;
    }
    // The most recent last, the oldest dropped.
    _agentSettings
      ..remove(id)
      ..[id] = choices;
    while (_agentSettings.length > _keptAgents) {
      _agentSettings.remove(_agentSettings.keys.first);
    }
    return true;
  }

  // --- Threads -------------------------------------------------------------------

  /// Sessions taken off the list this run: a refresh does not bring them
  /// back.
  final _removed = <(String, String, String)>{};

  final Map<AgentThread, VoidCallback> _listeners = {};
  final Map<AgentThread, _Snapshot> _snapshots = {};

  void _add(AgentThread thread) {
    _threads.add(thread);
    thread._onOpened = _listen;
    thread._handoffOf = _handoffOf;
    if (thread.isOpen) _listen(thread);
    _snapshots[thread] = thread._snapshot;
  }

  void _listen(AgentThread thread) {
    if (_listeners.containsKey(thread)) return;
    // Named while closed: its CLI keeps the name once running.
    if (_names[thread.record?.id] case final name?) thread.session.rename(name);
    _followDraft(thread);
    thread._quietSince = DateTime.now();
    void listener() => _sync(thread);
    _listeners[thread] = listener;
    thread.session.addListener(listener);
  }

  /// Keeps the sidebar current as the agent works: names a new agent after
  /// its first message, notes what was seen, and notifies only when
  /// something shown changed (not on every streamed character).
  void _sync(AgentThread thread) {
    if (!_threads.contains(thread)) return;
    final session = thread.session;
    _noteLimit(thread);
    if (session.isStreaming) {
      thread._quietSince = null;
      thread._goneOnElsewhere = false;
    } else {
      thread._quietSince ??= DateTime.now();
    }
    // Renamed in Claude Code (/rename): named so here too.
    if (session.takeRenamed() case final title?) rename(thread, title);
    // An agent of the app's own (a bot's) is named by it, not by what it
    // was first told, nor by a model.
    if (isAppFolder(thread.project.path)) {
      thread._wantsTitle = false;
    } else {
      if (thread._title.isEmpty && session.itemCount > 0) {
        if (session.itemAt(0) case UserMessageItem(:final text)) {
          thread._title = text.trim().split('\n').first;
        }
      }
      if (thread._wantsTitle) _askTitle(thread);
    }
    // Sent something: its folder is a project now, if it was not.
    if (!_isUntouched(thread) &&
        (!_projects.contains(thread.project) ||
            _isUnopenedTemp(thread.project.path))) {
      _listProject(thread.project);
    }
    if (_ideChatsUnkept.contains(thread) && thread.id != null) {
      _ideChatsUnkept.remove(thread);
      _save();
    }
    // What ends in view is seen, while the window is in front.
    if (_windowActive && isShown(thread)) thread._markSeen();
    if (session.lastTurnEndSeq > thread._completedSeq) {
      thread._completedSeq = session.lastTurnEndSeq;
      if (!session.lastTurnInterrupted) {
        thread._lastCompletedAt = DateTime.now();
      }
    }
    if (thread.status == ThreadStatus.needsInput) {
      thread._needsInputSince ??= DateTime.now();
    } else {
      thread._needsInputSince = null;
    }
    // Pinned or archived before its first message gave it an id.
    if (thread.pinned || thread.archived) _keepMarks(thread);
    // Attached under a parent before its first message gave it an id.
    _keepAside(thread);
    final before = _snapshots[thread];
    final snapshot = thread._snapshot;
    // Picked for one set up apart ([startAgentOn], [pickFor]): its alone.
    final contextPick = switch (session.takeContextPick()) {
      _ when thread._apart => null,
      final pick => pick,
    };
    final history = session.handoff;
    final handoffChanged =
        history != null &&
        (_savedHandoffs[history] != history.revision ||
            history.title != thread.title);
    if (handoffChanged) {
      history.title = thread.title;
      _indexHandoff(history);
    }
    if (snapshot == before && !handoffChanged && contextPick == null) return;
    var changed = _keepChoices(thread, snapshot) || handoffChanged;
    // Picked for an agent of the app's own (a bot's): its alone.
    if (contextPick case (final model, final option)
        when !isAppFolder(thread.project.path)) {
      final key = modelSettingKey(KernelChoiceKind.context, model);
      if (_settings[key] != option) {
        _settings[key] = option;
        changed = true;
      }
      // Keep the last built-in context as a fallback where a model has no
      // choice of its own. Provider-specific sizes do not apply to it.
      if (parseModelRef(model) == null &&
          _settings[KernelChoiceKind.context.name] != option) {
        _settings[KernelChoiceKind.context.name] = option;
        changed = true;
      }
    }
    if (before != null && !thread._apart && !isAppFolder(thread.project.path)) {
      void remember(String key, String? was, String? now) {
        if (now != null && was != null && now != was) {
          _settings[key] = now;
          changed = true;
        }
      }

      // Picked for this agent: the next new one starts with it too. Not
      // one handed to the other agent midway, for a while.
      if (before.kernel != snapshot.kernel) {
        if (history == null &&
            (before.kernel != _codexKernel || codexAgentEnabled)) {
          _preferredKernel = thread.kernel;
          changed = true;
        }
        // Its choices changed with it, to the other kernel's own: not
        // picked, nor to undo what was picked on either.
      } else {
        if (snapshot.mode != 'plan') {
          remember(KernelChoiceKind.mode.name, before.mode, snapshot.mode);
        }
        if (before.permissionScope == null &&
            snapshot.permissionScope == null) {
          remember(
            _permissionKey(snapshot.kernel),
            before.permission,
            snapshot.permission,
          );
        }
        // Native Codex gets its models and their defaults from App Server.
        // The default model and its settings here are for Claude Code.
        if (thread.kernel.id != _codexKernel) {
          remember(KernelChoiceKind.model.name, before.model, snapshot.model);
          remember(
            KernelChoiceKind.effort.name,
            before.effort,
            snapshot.effort,
          );
          // Remember each model's effort. Its context is remembered only
          // when the user explicitly picks it, above.
          if ((snapshot.model, snapshot.effort) case (
            final model?,
            final value?,
          )) {
            final key = modelSettingKey(KernelChoiceKind.effort, model);
            if (_settings[key] != value) {
              _settings[key] = value;
              changed = true;
            }
          }
        }
      }
    }
    if (before != null && before.status != snapshot.status) {
      thread.updatedAt = DateTime.now();
    }
    if (changed) _save();
    _snapshots[thread] = snapshot;
    notifyListeners();
  }

  /// Whether the window is in front: what ends in view while it is not
  /// is unread until it is again.
  bool get windowActive => _windowActive;
  bool _windowActive = true;
  set windowActive(bool active) {
    if (active == _windowActive) return;
    _windowActive = active;
    if (active && _markShownSeen()) notifyListeners();
  }

  /// Whether [thread] shows in the window: in one of the chat's panes, or,
  /// while the IDE shows, as its folder's chat. With the IDE's windows,
  /// in the chat's panes while its window shows, or as the chat of one of
  /// theirs. Either way, in a window of its own.
  bool isShown(AgentThread thread) =>
      _windowAgents.contains(thread) ||
      (ideWindows != null
          ? (_chatWindowShown && _grid.contains(thread)) ||
                _windowFolders.any(
                  (folder) => identical(ideChat(folder), thread),
                )
          : switch (_layout) {
              WorkspaceLayout.chat => _grid.contains(thread),
              WorkspaceLayout.ide => switch (_ideFolder) {
                final folder? => identical(ideChat(folder), thread),
                null => false,
              },
            });

  /// Clears [thread]'s unread status without opening it in this window or
  /// changing its activity time. Used when a linked computer shows it.
  void markThreadSeen(AgentThread thread) {
    if (!_threads.contains(thread) || !thread.unread) return;
    _setSeen(thread);
    notifyListeners();
  }

  void _setSeen(AgentThread thread) {
    thread._markSeen();
    _snapshots[thread] = thread._snapshot;
  }

  /// Marks every unread agent listed in the sidebar as seen without
  /// touching those waiting on the user ([ThreadStatus.needsInput]).
  void markAllUnreadSeen() {
    var changed = false;
    for (final thread in _threads) {
      if (thread.archived ||
          thread.shownStatus != ThreadStatus.unread ||
          !isVisibleInSidebar(thread)) {
        continue;
      }
      _setSeen(thread);
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// Marks what shows as seen, while the window is in front; whether any
  /// was unread.
  bool _markShownSeen() {
    if (!_windowActive) return false;
    var changed = false;
    for (final thread in _threads) {
      if (!thread.unread || !isShown(thread)) continue;
      _setSeen(thread);
      changed = true;
    }
    return changed;
  }

  // --- The chat's panes, kept between runs ----------------------------------

  /// The panes as the last run left them, until [load] shows them again.
  Map<Object?, Object?>? _keptChatView;
  bool _chatViewRestored = false;

  /// What [_chatView] was last saved as.
  String? _chatViewSaved;

  /// The agents shown side by side, the grid's layout (see [ChatGrid.
  /// toJson]), the one focused and where the lines are; an agent by its
  /// session's id, a new one by its folder. Each pane's other tabs too, by id: those under it ([ChatGrid.
  /// under]'s order) and all its tabs in their order.
  Map<String, Object?>? get _chatView {
    if (_grid.isEmpty) return null;
    final panes = _grid.panes;
    final focused = _selected;
    List<List<String>> ids(List<AgentThread> Function(AgentThread) of) => [
      for (final pane in panes) [for (final thread in of(pane)) ?thread.id],
    ];
    return {
      'panes': [
        for (final thread in panes) thread.id ?? {'new': thread.project.path},
      ],
      ..._grid.toJson(panes.indexOf),
      if (panes.any((pane) => _grid.under(pane).isNotEmpty)) ...{
        'under': ids(_grid.under),
        'tabs': ids(_grid.tabs),
      },
      if (focused != null && panes.contains(focused))
        'focused': panes.indexOf(focused),
    };
  }

  /// The panes as [_chatView] kept them, those whose agent is gone left
  /// out; the agent focused focused. Nothing with none left.
  void _restoreChatView() {
    final kept = _keptChatView;
    _keptChatView = null;
    _chatViewRestored = true;
    if (kept == null || _selected != null) return;
    final panes = switch (kept['panes']) {
      final List<Object?> panes => panes,
      _ => const <Object?>[],
    };
    final cells = ChatGrid.fromJson(kept) ?? ChatGrid<int>();
    final shown = <int, AgentThread>{};
    for (final pane in cells.panes) {
      final thread = switch (panes.elementAtOrNull(pane)) {
        final String id =>
          _threads.where((t) => t.id == id && !t.archived).firstOrNull,
        {'new': final String path} => switch (_projects
            .where((project) => project.path == path)
            .firstOrNull) {
          final project? =>
            _threads
                    .where(
                      (t) =>
                          t.project == project &&
                          _isUntouched(t) &&
                          !shown.containsValue(t),
                    )
                    .firstOrNull ??
                _newThread(project),
          null => null,
        },
        _ => null,
      };
      if (thread != null &&
          !shown.containsValue(thread) &&
          !isAppFolder(thread.project.path)) {
        shown[pane] = thread;
      }
    }
    for (final pane in cells.panes) {
      if (!shown.containsKey(pane)) cells.remove(pane);
    }
    if (cells.isEmpty) return;
    _grid.adopt(cells, (pane) => shown[pane]!);
    // Each pane's other tabs, those whose agent is gone left out.
    List<AgentThread> keptTabs(String key, int pane) => [
      if (kept[key] case final List<Object?> lists)
        if (lists.elementAtOrNull(pane) case final List<Object?> ids)
          for (final id in ids.whereType<String>())
            ?_threads
                .where(
                  (t) =>
                      t.id == id && !t.archived && !isAppFolder(t.project.path),
                )
                .firstOrNull,
    ];
    for (final MapEntry(key: pane, value: thread) in shown.entries) {
      _grid.restoreTabs(
        thread,
        keptTabs('tabs', pane),
        keptTabs('under', pane),
      );
    }
    final focused = switch (kept['focused']) {
      final int pane => shown[pane],
      _ => null,
    };
    _focus(focused ?? _grid.topLeft!);
  }

  /// A line between the panes moved: kept where it is now.
  void keepGridLines() => _save();

  /// Saves the panes whenever they change: an agent opened, split off,
  /// closed or given its id.
  @override
  void notifyListeners() {
    _sidebarProjects = null;
    if (_chatViewRestored && jsonEncode(_chatView) != _chatViewSaved) {
      _save();
    }
    super.notifyListeners();
  }

  /// Shows [thread] and focuses it: in its pane if it has one, else in
  /// place of the focused one.
  void select(AgentThread thread) {
    // A bot's: the phone's, never shown here.
    if (isAppFolder(thread.project.path)) return;
    if (_selected case final before? when !identical(before, thread)) {
      if (!identical(_agentsBack.lastOrNull, before)) _agentsBack.add(before);
      if (_agentsBack.length > _agentsKept) _agentsBack.removeAt(0);
      _agentsForward.clear();
    }
    _focus(thread);
    _followInSidebar(thread);
    notifyListeners();
  }

  /// The agents selected before the one in front, the latest last, and
  /// those gone back from: where the mouse's back and forward buttons go
  /// (#516), as a browser's history.
  final List<AgentThread> _agentsBack = [];
  final List<AgentThread> _agentsForward = [];
  static const _agentsKept = 50;

  /// Selects the agent before, or (not [back]) the one gone back from; not
  /// those archived or deleted since. Whether there was one.
  bool navigate({required bool back}) {
    final from = back ? _agentsBack : _agentsForward;
    final to = back ? _agentsForward : _agentsBack;
    while (from.isNotEmpty) {
      final thread = from.removeLast();
      if (identical(thread, _selected) ||
          thread.archived ||
          !_threads.contains(thread) ||
          !_projects.contains(thread.project)) {
        continue;
      }
      if (_selected case final here?) to.add(here);
      _focus(thread);
      _followInSidebar(thread);
      notifyListeners();
      return true;
    }
    return false;
  }

  void _focus(AgentThread thread) {
    thread._markSeen();
    _snapshots[thread] = thread._snapshot;
    // An aside shows where the one it was asked beside does, or another
    // of its asides, in its place; and that one where its aside does.
    if (!_grid.contains(thread) && !_grid.isCovered(thread)) {
      if (_familyPane(thread) case final pane?) _grid.replace(pane, thread);
    }
    if (!_grid.contains(thread)) {
      final focused = _selected;
      // Under a pane: shown there again. Else in its project's pane, the
      // focused one first; else in the focused pane.
      final covering = _grid.panes
          .where((pane) => _grid.under(pane).contains(thread))
          .firstOrNull;
      final target =
          _paneOf(thread.project) ??
          (focused != null && _grid.contains(focused) ? focused : null);
      if (covering != null) {
        _grid.raise(covering, thread);
      } else if (target != null) {
        _showInPlaceOf(target, thread);
      } else {
        _grid.show(thread);
      }
    }
    _selected = thread;
  }

  /// The pane showing an agent of [project]: the focused one if it does,
  /// else the first; null where none does.
  AgentThread? _paneOf(Project project) {
    final focused = _selected;
    if (focused != null &&
        _grid.contains(focused) &&
        focused.project == project) {
      return focused;
    }
    return _grid.panes.where((pane) => pane.project == project).firstOrNull;
  }

  /// [thread] in [target]'s pane: of several, over it, to show again once
  /// [thread] closes (see [ChatGrid.cover]); alone, in its place.
  void _showInPlaceOf(AgentThread target, AgentThread thread) {
    if (_grid.length > 1) {
      _grid.cover(target, thread);
    } else {
      _grid.replace(target, thread);
    }
  }

  /// Whether [thread] has a pane: shown, or covered by another.
  bool _hasPane(AgentThread thread) =>
      _grid.contains(thread) || _grid.isCovered(thread);

  /// Shows [thread] in the half of [target]'s pane on its [side], and
  /// focuses it; where it shows already, only focuses it. Nothing where
  /// [target]'s pane cannot be split that way (see [ChatGrid.canSplit]).
  void openBeside(AgentThread thread, AgentThread target, PaneSide side) {
    if (!_grid.contains(thread)) {
      if (!_grid.canSplit(target, side)) return;
      _grid.split(target, side, thread);
    }
    select(thread);
  }

  /// Shows [thread] in [target]'s pane (see [_showInPlaceOf]), and focuses
  /// it; where it shows already, only focuses it.
  void openInPlaceOf(AgentThread target, AgentThread thread) {
    if (!_grid.contains(target)) return;
    if (!_grid.contains(thread)) _showInPlaceOf(target, thread);
    select(thread);
  }

  /// Rearranges an existing pane: beside [target] on [side], or swapping
  /// their places. The agents keep running; the moved one stays focused.
  void rearrangePane(AgentThread thread, AgentThread target, {PaneSide? side}) {
    if (_grid.rearrange(thread, target, side: side)) select(thread);
  }

  /// Shows [covered], under [pane] (see [ChatGrid.cover]), in [pane]'s
  /// place, [pane] going under it; focused.
  void raiseCovered(AgentThread pane, AgentThread covered) {
    if (!_grid.under(pane).contains(covered)) return;
    _grid.raise(pane, covered);
    select(covered);
  }

  /// Takes [covered] from under [pane]: its tab closed, the agent goes on
  /// in the sidebar.
  void closeCovered(AgentThread pane, AgentThread covered) {
    if (!_grid.under(pane).contains(covered)) return;
    _grid.forget(covered);
    notifyListeners();
  }

  /// Whether a pane shows the agents under it as tabs above its
  /// conversation, rather than behind a layers button.
  bool get paneTabs => _paneTabs;
  bool _paneTabs = false;
  set paneTabs(bool tabs) {
    if (tabs == _paneTabs) return;
    _paneTabs = tabs;
    _save();
    notifyListeners();
  }

  /// Whether [thread]'s pane can close: another shows beside it.
  bool canClosePane(AgentThread thread) =>
      _grid.contains(thread) && _grid.length > 1;

  /// Closes [thread]'s pane: the agent it covered shows there again, else
  /// the one beside it takes its place; the last one stays. The agent goes
  /// on, in the sidebar.
  void closePane(AgentThread thread) {
    if (!canClosePane(thread)) return;
    final heir = _grid.uncover(thread) ?? _grid.remove(thread)!;
    if (identical(thread, _selected)) _focus(heir);
    notifyListeners();
  }

  /// Opens a new, empty agent in [project] (by default the current one's,
  /// if it is where the sidebar lists: else the first project there). An
  /// untouched new agent there is reused rather than piling up.
  AgentThread create({Project? project}) {
    project ??= switch (_selected?.project) {
      final current? when !isHidden(current) && listsHost(current.host) =>
        current,
      final current =>
        sidebarProjectsHere.firstOrNull ??
            (current != null && !isHidden(current) ? current : null) ??
            sidebarProjects.firstOrNull ??
            _projects.firstOrNull,
    };
    if (project == null) {
      throw StateError('No project to create an agent in');
    }
    for (final thread in _threads) {
      if (thread.project == project && _isUntouched(thread)) {
        select(thread);
        return thread;
      }
    }
    final thread = _newThread(project);
    select(thread);
    return thread;
  }

  /// A new agent in [project] for something other than the window to send
  /// to (a paired phone): listed, not shown, the window left as it is. An
  /// untouched new agent there that does not show is reused.
  AgentThread startAgent(Project project) {
    if (_reusableAgent(project) case final thread?) return thread;
    final thread = _newThread(project);
    notifyListeners();
    return thread;
  }

  /// A new agent in [project] on [kernel] and [settings] alone (by
  /// [KernelChoiceKind]'s name), not on what the user's new ones start
  /// with: a scheduled task's (see lib/schedule/). Never an untouched one
  /// of the user's; what is picked in it later is its alone. It may work in
  /// [reaches] as in its own folder. Null when [kernel] is not there, or
  /// turned off.
  AgentThread? startAgentOn(
    Project project, {
    required String kernel,
    required Map<String, String> settings,
    List<String> reaches = const [],
  }) {
    final descriptor = kernels
        .where((k) => k.id == kernel && _enabled(k))
        .firstOrNull;
    if (descriptor == null ||
        !(descriptor.availableIn?.call(project.path) ?? true)) {
      return null;
    }
    final thread = _newThread(
      project,
      setup: (descriptor, contextOn(project, settings, reaches: reaches)),
    ).._apart = true;
    notifyListeners();
    return thread;
  }

  /// How an agent in [project] starts on [settings] alone: an upstream
  /// with approvals of its own on those there too (its
  /// [kernelSettingKey]), what it then keeps put in [picked] rather than
  /// with the user's.
  KernelContext contextOn(
    Project project,
    Map<String, String> settings, {
    List<String> reaches = const [],
    void Function(String key, String value)? picked,
  }) => KernelContext(
    cwd: project.path,
    settings: settings,
    workspace: () => reaches.isEmpty
        ? _kernelWorkspace(project.path)
        : KernelWorkspace(folders: const [], reaches: reaches),
    permissionPreferences: (
      read: (scope) =>
          settings[kernelSettingKey(KernelChoiceKind.permission, scope)],
      write: (scope, choice) => picked?.call(
        kernelSettingKey(KernelChoiceKind.permission, scope),
        choice,
      ),
    ),
  );

  /// What a new agent of the user's in [project] would start on: its
  /// kernel, and its settings, by [KernelChoiceKind]'s name.
  ({KernelDescriptor kernel, Map<String, String> settings}) newAgentSetup(
    Project project,
  ) {
    final (kernel, context) = _newAgentSetup(project);
    return (kernel: kernel, settings: {...context.settings});
  }

  /// Has [pick] set [thread] up (its model, its approvals) for something
  /// other than the user: what it picks is not what their next new agents
  /// start with.
  void pickFor(AgentThread thread, VoidCallback pick) {
    final apart = thread._apart;
    thread._apart = true;
    try {
      pick();
      _sync(thread);
    } finally {
      thread._apart = apart;
    }
  }

  AgentThread? _reusableAgent(Project project) {
    for (final thread in _threads) {
      if (thread.project == project &&
          _isUntouched(thread) &&
          !_hasPane(thread)) {
        return thread;
      }
    }
    return null;
  }

  /// The models [startAgent] would offer, without listing a new thread or
  /// starting a CLI. An existing caller may be locked to another CLI.
  List<KernelOption> newAgentModels(Project project) {
    if (_reusableAgent(project) case final thread?) {
      return thread.session.models?.options ?? const [];
    }
    final (descriptor, context) = _newAgentSetup(project);
    final kernel = descriptor.create(context);
    try {
      return switch (kernel) {
        final SelectsModel selectable => selectable.model.options,
        _ => const [],
      };
    } finally {
      kernel.dispose();
    }
  }

  (KernelDescriptor, KernelContext) _newAgentSetup(Project project) {
    final kernel =
        switch (agentSetup?.call(project.path)?.kernel) {
          final id? =>
            kernels.where((k) => k.id == id && _enabled(k)).firstOrNull,
          null => null,
        } ??
        preferredKernel;
    final settings = _setUp(project.path, {
      ..._preferredSettings,
      // Settings → Models' pick, if any, over the last one.
      KernelChoiceKind.model.name: ?ModelProviders.current.defaultModel,
    });
    final cwd = project.path;
    return (
      kernel,
      KernelContext(
        cwd: cwd,
        settings: settings,
        workspace: () => _kernelWorkspace(cwd),
        permissionPreferences: _permissionPreferences(cwd),
      ),
    );
  }

  /// A new, empty agent in [project], listed here but not shown.
  AgentThread _newThread(
    Project project, {
    (KernelDescriptor, KernelContext)? setup,
  }) {
    final (kernel, context) = setup ?? _newAgentSetup(project);
    final cwd = project.path;
    final thread = AgentThread._(
      project: project,
      kernel: kernel,
      updatedAt: DateTime.now(),
      open: () => ChatSession(
        kernel: kernel,
        kernels: kernels,
        codexAgentEnabled: _codexAgentEnabled,
        allowHandoff: !isAppFolder(cwd),
        settingsForKernel: (k, id) => _branchSettings(cwd, k, id),
        kernelContext: context,
        historyCount: 0,
      ),
    );
    _add(thread);
    _listen(thread); // Opens it.
    return thread;
  }

  /// Copies [thread]'s conversation into a new agent of its project (see
  /// [ChatSession.fork]): listed, with [thread]'s settings, not shown. Null
  /// when it could not be (its conversation says why). [message], when not
  /// empty, is sent there once what it copied is read (`/fork …`). Up to
  /// the user's message [before] (by its id) when given: a fork from the
  /// turn before it.
  Future<AgentThread?> fork(
    AgentThread thread, {
    ComposerMessage? message,
    String? before,
  }) async {
    final forked = await _fork(
      thread,
      '${thread.localizedTitle(l10n())} (fork)',
      before: before,
    );
    if (forked != null && message != null && !message.isEmpty) {
      unawaited(_sendOnceRead(forked, message));
    }
    return forked;
  }

  /// Sends [message] in [thread] after what it copied, read as it opens:
  /// else it would come first.
  Future<void> _sendOnceRead(
    AgentThread thread,
    ComposerMessage message,
  ) async {
    final session = thread.session;
    if (session.loadingHistory) await _historyRead(session);
    if (_disposed || !_threads.contains(thread)) return;
    session.send(message, fromUser: true);
    notifyListeners();
  }

  /// [fork], the copy titled [title].
  Future<AgentThread?> _fork(
    AgentThread thread,
    String title, {
    String? before,
  }) async {
    final session = thread.session;
    final record = await session.fork(title: title, before: before);
    if (record == null || _disposed) return null;
    final settings = {
      for (final kind in KernelChoiceKind.values)
        if (kind != KernelChoiceKind.fast) kind.name: ?session.selected(kind),
    };
    if (settings.isNotEmpty) {
      _agentSettings[record.id] = settings;
      while (_agentSettings.length > _keptAgents) {
        _agentSettings.remove(_agentSettings.keys.first);
      }
    }
    final kernel = thread.kernel;
    final forked = AgentThread._(
      project: thread.project,
      kernel: kernel,
      record: record,
      title: title,
      updatedAt: record.updatedAt,
      open: () => _openKept(kernel, record),
    );
    _add(forked);
    _save();
    notifyListeners();
    return forked;
  }

  // --- Asides (/btw) -----------------------------------------------------

  /// The conversations asked beside others (`/btw`) or started from another
  /// conversation (`session_new`), by their session's id: [parent] the one
  /// each is listed under, [from] the one it came from (the parent, or
  /// another child of it), [at] the id of the last item of [from]'s it holds
  /// (for `/btw` cards; null for delegated sub-conversations).
  final Map<String, ({String parent, String from, String? at})> _asides = {};

  /// Sub-conversations attached before their session (or their parent's) had
  /// an id, moved into [_asides] once both ids are known (see [_keepAside]).
  final Map<AgentThread, ({AgentThread parent, AgentThread from})>
  _pendingAsides = Map.identity();

  /// What an aside's agent is told with its first message.
  static const asideNote =
      '<system-reminder>The user started this conversation with /btw, '
      'branching it off the conversation above to ask something else on '
      'the side. Take what follows as a task of its own: do not carry on '
      "the earlier conversation's work unless asked to. That conversation's "
      'agent may still be working in the same folder meanwhile: read a file '
      'again before changing it, and do not undo or overwrite what it is '
      'changing.</system-reminder>';

  /// The conversation [thread] is listed under (asked beside via [askBeside],
  /// or started from via [attachChild]); null for one that is not, or once
  /// that one is gone.
  AgentThread? parentOf(AgentThread thread) {
    if (_pendingAsides[thread] case (:final parent, from: _)) {
      return _threads.contains(parent) ? parent : null;
    }
    return switch (_asides[thread.id]) {
      (:final parent, from: _, at: _) => _threadWithId(parent),
      null => null,
    };
  }

  /// The sub-conversations listed under [thread], the first started first.
  List<AgentThread> asidesOf(AgentThread thread) {
    final result = <AgentThread>[];
    final id = thread.id;
    if (id != null) {
      for (final MapEntry(key: aside, :value) in _asides.entries) {
        if (value.parent == id) {
          if (_threadWithId(aside) case final child?) result.add(child);
        }
      }
    }
    for (final MapEntry(key: child, :value) in _pendingAsides.entries) {
      if (identical(value.parent, thread) &&
          _threads.contains(child) &&
          !result.contains(child)) {
        result.add(child);
      }
    }
    return result;
  }

  /// The sub-conversations each conversation has listed under it, of those
  /// that have.
  Map<AgentThread, List<AgentThread>> get asidesByParent {
    final byId = {for (final thread in _threads) ?thread.id: thread};
    final asides = <AgentThread, List<AgentThread>>{};
    for (final MapEntry(key: aside, :value) in _asides.entries) {
      if ((byId[value.parent], byId[aside]) case (
        final parent?,
        final child?,
      )) {
        asides.putIfAbsent(parent, () => []).add(child);
      }
    }
    for (final MapEntry(key: child, :value) in _pendingAsides.entries) {
      if (!_threads.contains(child) || !_threads.contains(value.parent)) {
        continue;
      }
      final list = asides.putIfAbsent(value.parent, () => []);
      if (!list.contains(child)) list.add(child);
    }
    return asides;
  }

  /// Lists [child] as a second-level conversation under [from] (or [from]'s
  /// parent, keeping nesting to one level), persisting once both have session
  /// ids.
  void attachChild(AgentThread child, AgentThread from) {
    final parent = parentOf(from) ?? from;
    if (identical(child, parent) ||
        !_threads.contains(child) ||
        !_threads.contains(parent)) {
      return;
    }
    final (childId, parentId) = (child.id, parent.id);
    if (childId != null && parentId != null) {
      _pendingAsides.remove(child);
      _asides[childId] = (
        parent: parentId,
        from: from.id ?? parentId,
        at: null,
      );
      _save();
    } else {
      _pendingAsides[child] = (parent: parent, from: from);
    }
    notifyListeners();
  }

  /// Moves pending sub-conversation links involving [thread] into [_asides]
  /// once session ids are available.
  void _keepAside(AgentThread thread) {
    if (_pendingAsides.isEmpty) return;
    final id = thread.id;
    if (id == null) return;
    var saved = false;
    if (_pendingAsides[thread] case (:final parent, :final from)) {
      final root = parentOf(parent) ?? parent;
      if (root.id case final parentId?) {
        _pendingAsides.remove(thread);
        _asides[id] = (parent: parentId, from: from.id ?? parentId, at: null);
        saved = true;
      }
    }
    for (final entry in [..._pendingAsides.entries]) {
      final child = entry.key;
      final childId = child.id;
      if (childId == null) continue;
      if (identical(entry.value.parent, thread) ||
          identical(entry.value.from, thread)) {
        final root = parentOf(entry.value.parent) ?? entry.value.parent;
        if (root.id case final parentId?) {
          _pendingAsides.remove(child);
          _asides[childId] = (
            parent: parentId,
            from: entry.value.from.id ?? parentId,
            at: null,
          );
          saved = true;
        }
      }
    }
    if (saved) _save();
  }

  /// The conversations asked beside [thread] where it shows them: after
  /// its item of each id.
  Map<String, List<AgentThread>> asidesAt(AgentThread thread) {
    final id = thread.id;
    if (id == null) return const {};
    final at = <String, List<AgentThread>>{};
    for (final MapEntry(key: aside, :value) in _asides.entries) {
      if (value.from != id || value.at == null) continue;
      if (_threadWithId(aside) case final child?) {
        at.putIfAbsent(value.at!, () => []).add(child);
      }
    }
    return at;
  }

  /// Whether [thread] can have a conversation asked beside it: it has
  /// something to copy.
  bool canAskBeside(AgentThread thread) =>
      thread.id != null &&
      thread.session.canFork &&
      thread.session.forkEndsAt != null;

  /// Asks [question] in a new conversation beside [from] (`/btw`): a copy
  /// of all of it so far (see [ChatSession.fork]) with its choices, told
  /// it was asked on the side, titled after the question, listed under
  /// [from] (under [from]'s, for an aside of an aside: one level only).
  /// Not shown. Null when it could not be copied ([from] says why).
  Future<AgentThread?> askBeside(
    AgentThread from,
    ComposerMessage question,
  ) async {
    final parent = parentOf(from) ?? from;
    final (parentId, fromId) = (parent.id, from.id);
    if (parentId == null || fromId == null) return null;
    final at = from.session.forkEndsAt;
    final firstLine = question.text.trim().split('\n').first;
    final aside = await _fork(
      from,
      firstLine.isEmpty ? from.localizedTitle(l10n()) : firstLine,
    );
    final id = aside?.id;
    if (aside == null || id == null) return null;
    _asides[id] = (parent: parentId, from: fromId, at: at);
    _save();
    notifyListeners();
    // After what it copied, read as it opens: else it would come first.
    final session = aside.session;
    if (session.loadingHistory) await _historyRead(session);
    if (_disposed || !_threads.contains(aside)) return aside;
    session.send(question, notes: const [asideNote], fromUser: true);
    _titleAfter(aside, question.text, question.images);
    notifyListeners();
    return aside;
  }

  /// Whether the sidebar folds the asides listed under [thread].
  bool asidesFolded(AgentThread thread) => _foldedAsides.contains(thread.id);

  /// The conversations whose asides the sidebar folds, by session id.
  final Set<String> _foldedAsides = {};

  void toggleAsidesFolded(AgentThread thread) {
    final id = thread.id;
    if (id == null) return;
    if (!_foldedAsides.remove(id)) _foldedAsides.add(id);
    _save();
    notifyListeners();
  }

  /// Whether the sidebar folds the conversations listed under [session], a
  /// conversation of the linked computer [host]. Kept here, on the computer
  /// looking at it, apart from [_foldedAsides]: those are forgotten with the
  /// sessions gone from this computer's list, which these never are in.
  bool linkedAsidesFolded(String host, String session) =>
      _foldedLinkedAsides.contains(_linkedAsideKey(host, session));

  /// The linked computers' conversations whose asides the sidebar folds, by
  /// [_linkedAsideKey].
  final Set<String> _foldedLinkedAsides = {};

  static String _linkedAsideKey(String host, String session) =>
      jsonEncode([host, session]);

  void toggleLinkedAsidesFolded(String host, String session) {
    final key = _linkedAsideKey(host, session);
    if (!_foldedLinkedAsides.remove(key)) _foldedLinkedAsides.add(key);
    _save();
    notifyListeners();
  }

  /// Makes [aside] a conversation of its own, no longer listed under the
  /// one it was asked beside, nor shown from it.
  void detach(AgentThread aside) {
    final pending = _pendingAsides.remove(aside) != null;
    final id = aside.id;
    final stored = id != null && _asides.remove(id) != null;
    if (!pending && !stored) return;
    if (stored) _save();
    notifyListeners();
  }

  /// [thread]'s and its sub-conversations' panes: where a sub-conversation
  /// shows in place of the one shown (see [_focus]). When a parent and a
  /// sibling are split side by side, opening another sibling replaces the
  /// sibling pane so the parent stays visible beside it.
  AgentThread? _familyPane(AgentThread thread) {
    final root = parentOf(thread) ?? thread;
    final family = _grid.panes
        .where(
          (pane) =>
              !identical(pane, thread) &&
              (identical(pane, root) || identical(parentOf(pane), root)),
        )
        .toList();
    if (family.isEmpty) return null;
    if (!identical(thread, root)) {
      if (family.where((pane) => !identical(pane, root)).firstOrNull
          case final sibling?) {
        return sibling;
      }
    }
    return family.first;
  }

  /// Forgets the asides of sessions gone, and those whose parent is.
  bool _forgetGoneAsides(Set<String> ids) {
    int size() =>
        _asides.length + _foldedAsides.length + _expandedGroups.length;
    final before = size();
    _asides.removeWhere(
      (id, aside) => !ids.contains(id) || !ids.contains(aside.parent),
    );
    _foldedAsides.retainAll(ids);
    final group = asidesGroup('');
    _expandedGroups.removeWhere(
      (key) =>
          key.startsWith(group) && !ids.contains(key.substring(group.length)),
    );
    return size() != before;
  }

  static bool _isUntouched(AgentThread thread) => thread.untouched;

  /// Takes the untouched [thread] off the list: nothing of it was kept, so
  /// unlike [delete] there is no session to delete.
  void _discard(AgentThread thread) {
    final listener = _listeners.remove(thread);
    if (listener != null) thread.session.removeListener(listener);
    _snapshots.remove(thread);
    if (_draftKeys.remove(thread) case final key?) _forgetDraft(key);
    _pendingAsides.remove(thread);
    _pendingAsides.removeWhere((_, value) => identical(value.parent, thread));
    _threads.remove(thread);
    _leave(thread);
    _closeIdeChats(thread);
    thread.session
      ..stop()
      ..dispose();
    notifyListeners();
  }

  /// The agents with a turn under way since last seen: one that ends
  /// without the usage limit has gone on, nothing to continue then.
  final Set<AgentThread> _turnsRun = {};

  /// Lists [thread] to go on once the usage limit it hit resets; one
  /// gone on since, or switched to another provider (whose limits are its
  /// own), is no longer to be.
  void _noteLimit(AgentThread thread) {
    final session = thread.session;
    final id = thread.id;
    if (id == null) return;
    if (!session.usageLimitApplies) {
      _turnsRun.remove(thread);
      resumes.remove(id);
      return;
    }
    if (session.isStreaming) {
      _turnsRun.add(thread);
      return;
    }
    final ran = _turnsRun.remove(thread);
    if (session.usageLimitResetsAt case final at?) {
      resumes.hit(sessionId: id, resetsAt: at);
    } else if (ran) {
      resumes.remove(id);
    }
  }

  /// Sends the agent [sessionId] its message to continue, the usage limit
  /// it stopped at reset; whether it is no longer to be (sent, gone on, or
  /// gone).
  Future<bool> _resumeAfterReset(String sessionId) async {
    final thread = _threads
        .where((thread) => thread.id == sessionId)
        .firstOrNull;
    if (thread == null || _disposed) return true;
    // Not opened since the app started, say: its conversation read first.
    final session = thread.session;
    if (session.loadingHistory) await _historyRead(session);
    if (_disposed || !_threads.contains(thread)) return true;
    // On another provider now: nothing waited for the reset.
    if (session.isStreaming || !session.usageLimitApplies) return true;
    if (session.loadingHistory || !session.canSend) return false;
    session.send(ComposerMessage(text: l10n().resumeAfterResetPrompt));
    return true;
  }

  /// Completes once [session]'s conversation is read, or a while on.
  Future<void> _historyRead(ChatSession session) {
    final read = Completer<void>();
    void listener() {
      if (!session.loadingHistory && !read.isCompleted) read.complete();
    }

    session.addListener(listener);
    final timeout = Timer(const Duration(seconds: 30), () {
      if (!read.isCompleted) read.complete();
    });
    return read.future.whenComplete(() {
      timeout.cancel();
      session.removeListener(listener);
    });
  }

  /// Titles [thread] after its first message: images alone after their
  /// file; anything else by [titler], if its kernel keeps the title
  /// (Claude Code's: the message goes to Claude).
  void _askTitle(AgentThread thread) {
    final session = thread.session;
    // Not only added at the end: a message goes before the live status.
    for (var i = 0; i < session.itemCount; i++) {
      if (session.itemAt(i) case UserMessageItem(:final text, :final images)) {
        thread._wantsTitle = false;
        // A new session there: its project is listed again.
        _unhide(thread.project.path);
        // Within [_sync], which tells the change.
        _titleAfter(thread, text, images);
        return;
      }
    }
  }

  /// Titles [thread] after [text] and [images], what it was first asked
  /// (see [_askTitle]).
  void _titleAfter(
    AgentThread thread,
    String text,
    List<ImageAttachment> images,
  ) {
    final session = thread.session;
    if (agentImageTitle(text, images, l10n()) case final title?) {
      thread._title = title;
      session.rename(title);
      return;
    }
    if (titler == null || !session.canRename) return;
    final model = session.selected(KernelChoiceKind.model);
    unawaited(
      _idOf(thread)
          .then(
            (id) => titler!(
              text,
              model: model,
              location: thread.project.path,
              session: id,
            ),
          )
          .then((title) {
            if (title == null || thread._named) return;
            if (_disposed || !_threads.contains(thread)) return;
            _retitle(thread, title);
          }),
    );
  }

  /// [thread]'s id, once its agent has told it (a new one's, as it
  /// starts), or null a while on: what its title's call is kept under.
  Future<String?> _idOf(AgentThread thread) {
    if (thread.id case final id?) return Future.value(id);
    if (!thread.isOpen) return Future.value();
    final session = thread.session;
    final told = Completer<String?>();
    void listener() {
      if (thread.id case final id? when !told.isCompleted) told.complete(id);
    }

    session.addListener(listener);
    final timeout = Timer(const Duration(seconds: 5), () {
      if (!told.isCompleted) told.complete();
    });
    return told.future.whenComplete(() {
      timeout.cancel();
      session.removeListener(listener);
    });
  }

  void rename(AgentThread thread, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed == thread._title) return;
    thread
      .._named = true
      .._wantsTitle = false;
    // Kept here too: its CLI takes the name only once running.
    if (thread._id case final id?) {
      _names[id] = trimmed;
      _save();
    }
    _retitle(thread, trimmed);
  }

  /// A new title for [thread] by [titler], from what the user asked in it
  /// (see [askedText]); null without [titler], or when it gives none.
  /// Not given to it: the title is the user's to keep, through [rename].
  Future<String?> summarizeTitle(AgentThread thread) async {
    final titler = this.titler;
    if (titler == null) return null;
    final session = thread.session;
    final text = askedText(session);
    if (text.isEmpty) return null;
    return titler(
      text,
      model: session.selected(KernelChoiceKind.model),
      location: thread.project.path,
      session: thread.id,
    );
  }

  void _retitle(AgentThread thread, String title) {
    thread._title = title;
    if (thread.isOpen) thread.session.rename(title);
    _snapshots[thread] = thread._snapshot;
    notifyListeners();
  }

  void setPinned(AgentThread thread, bool pinned) {
    _setPinned(thread, pinned);
    notifyListeners();
  }

  void setArchived(AgentThread thread, bool archived) {
    // Its asides with it: first, so the one shown gives way to it.
    for (final aside in asidesOf(thread)) {
      _setArchived(aside, archived);
    }
    _setArchived(thread, archived);
    notifyListeners();
  }

  bool _setPinned(AgentThread thread, bool pinned, {bool save = true}) {
    final changed = thread.pinned != pinned;
    thread.pinned = pinned;
    final kept = _keepMarks(thread, save: save);
    return changed || kept;
  }

  bool _setArchived(
    AgentThread thread,
    bool archived, {
    bool leave = true,
    bool save = true,
  }) {
    final changed = thread.archived != archived || (archived && thread.pinned);
    thread.archived = archived;
    if (archived) thread.pinned = false;
    // Its folder, archived with it, back on the sidebar with it.
    if (!archived && changed) _unhide(thread.project.path);
    final kept = _keepMarks(thread, save: save);
    if (archived && leave) _leave(thread);
    return changed || kept;
  }

  /// Keeps whether [thread] is pinned and archived for the next run, once
  /// its session has an id (see [_sync] for a new agent's).
  bool _keepMarks(AgentThread thread, {bool save = true}) {
    final id = thread._id;
    if (id == null) return false;
    bool mark(Set<String> ids, bool on) => on ? ids.add(id) : ids.remove(id);
    // Both, not only the first that changed.
    final pinned = mark(_pinned, thread.pinned);
    final archived = mark(_archived, thread.archived);
    // Pinned last, it is on top (see [inPinnedOrder]).
    if (pinned && thread.pinned) _setPinnedIds([id, ..._pinned]);
    if (save && (pinned || archived)) _save();
    return pinned || archived;
  }

  /// Deletes [thread]: stops its agent, and once it has stopped, deletes
  /// the session its kernel kept (deleting it again does nothing).
  void delete(AgentThread thread) {
    // Its asides with it.
    final asides = asidesOf(thread);
    if (!_delete(thread)) return;
    for (final aside in asides) {
      _delete(aside);
    }
    notifyListeners();
  }

  bool _delete(AgentThread thread, {bool leave = true, bool save = true}) {
    if (!_threads.contains(thread)) return false;
    final id = thread.id;
    final history = _handoffOf(thread);
    if (history != null) {
      _handoffs.remove(history);
      _nativeChats.removeWhere((_, value) => identical(value, history));
      for (final entry in history.ids.entries) {
        _removed.add((history.cwd, entry.key, entry.value));
      }
      if (save) _save();
    }
    if (id == WelcomeDemo.sessionId && _welcomeDemo != null) {
      _welcomeDemo = null;
      if (save) _save();
    }
    if (id != null) {
      if (history == null) {
        _removed.add((thread.project.path, thread.kernel.id, id));
      }
      _forgetDraft(id);
      resumes.remove(id);
      final kept = [_pinned.remove(id), _archived.remove(id)];
      final named = _names.remove(id) != null;
      if (save && (named || kept.contains(true))) _save();
    }
    // The demo's file is the app's, not one the kernel keeps.
    final catalog = id == WelcomeDemo.sessionId ? null : thread.kernel.catalog;
    final listener = _listeners.remove(thread);
    if (listener != null) thread.session.removeListener(listener);
    _snapshots.remove(thread);
    _turnsRun.remove(thread);
    if (_draftKeys.remove(thread) case final key?) _forgetDraft(key);
    _threads.remove(thread);
    // Its project's last agent gone, the project stays listed: no catalog
    // lists a folder with no sessions (see [_folders]). A remote one is
    // there already: it is listed only for being opened.
    final project = thread.project;
    if (_projects.contains(project) &&
        !_threads.any((t) => t.project == project && t.id != null) &&
        !isHidden(project) &&
        !_folders.contains(project.path)) {
      _folders.add(project.path);
      if (save) _save();
    }
    if (leave) _leave(thread);
    // Left: an aside no more (see [deleteAll] for those yet to leave).
    _pendingAsides.remove(thread);
    _pendingAsides.removeWhere((_, value) => identical(value.parent, thread));
    if (leave && id != null && _asides.remove(id) != null && save) _save();
    _closeIdeChats(thread, save: save);
    var stopped = Future<void>.value();
    if (thread.isOpen) {
      thread.session
        ..stop()
        ..discardChanges()
        ..dispose();
      stopped = thread.session.stopped;
    }
    if (history != null) {
      for (final descriptor in kernels) {
        if ((descriptor.catalog, history.ids[descriptor.id]) case (
          final catalog?,
          final nativeId?,
        )) {
          _deleteKept(catalog, nativeId, history.cwd, after: stopped);
        }
      }
    } else if ((catalog, id) case (final catalog?, final id?)) {
      _deleteKept(
        catalog,
        id,
        thread.record?.cwd ?? project.path,
        after: stopped,
      );
    }
    return true;
  }

  /// Deletes the session [id] of [catalog], which ran in [cwd], once [after]
  /// is done; quitting waits for it ([finishPendingDeletes]).
  void _deleteKept(
    SessionCatalog catalog,
    String id,
    String cwd, {
    required Future<void> after,
  }) {
    late final Future<void> pending;
    pending = after
        .then(
          (_) => switch (catalog) {
            final DeletesSessionIn scoped => scoped.deleteIn(id, cwd),
            _ => catalog.delete(id),
          },
        )
        .catchError((Object error) {
          debugPrint('Session $id not deleted: $error');
        })
        .whenComplete(() => _pendingDeletes.remove(pending));
    _pendingDeletes.add(pending);
    unawaited(pending);
  }

  final Set<Future<void>> _pendingDeletes = {};

  /// Waits for in-flight session deletions to finish (e.g. remote SSH RPCs)
  /// before quitting closes SSH connections.
  Future<void> finishPendingDeletes({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_pendingDeletes.isEmpty) return;
    try {
      await Future.wait([..._pendingDeletes]).timeout(timeout);
    } on TimeoutException {
      // Do not stall quit if a remote host is unreachable.
    }
  }

  void _leaveMany(Set<AgentThread> gone) {
    gone.forEach(_grid.forget);
    final shown = gone.where(_grid.contains).toList();
    for (final thread in shown) {
      // An aside: the one it was asked beside, in its place.
      if (parentOf(thread) case final parent?
          when !gone.contains(parent) &&
              !parent.archived &&
              !_hasPane(parent)) {
        _grid.replace(thread, parent);
        if (identical(thread, _selected)) _selected = parent;
        continue;
      }
      if (_grid.uncover(thread) == null) _grid.remove(thread);
    }
    if (shown.isEmpty) return;
    if (_grid.isEmpty) {
      final candidates = [
        for (final thread in _threads)
          if (!thread.archived &&
              !_deleting.contains(thread) &&
              _projects.contains(thread.project) &&
              !isAppFolder(thread.project.path))
            thread,
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (candidates.isNotEmpty) {
        _focus(candidates.first);
      } else {
        _focus(_newThread(shown.first.project));
      }
    } else if (_selected == null || gone.contains(_selected)) {
      _focus(_grid.panes.first);
    }
  }

  /// After [gone] is archived or deleted: the agent it covered shows in its
  /// pane again; else its pane closes, the one beside it taking its place;
  /// the last one shows the most recent remaining agent instead, or a new
  /// one.
  void _leave(AgentThread gone) {
    _grid.forget(gone);
    if (!_grid.contains(gone)) return;
    // An aside: the one it was asked beside, in its place.
    if (parentOf(gone) case final parent?
        when !parent.archived && !_hasPane(parent)) {
      _grid.replace(gone, parent);
      if (identical(gone, _selected)) _focus(parent);
      return;
    }
    if (_grid.uncover(gone) case final heir?) {
      if (identical(gone, _selected)) _focus(heir);
      return;
    }
    if (_grid.length > 1) {
      final heir = _grid.remove(gone)!;
      if (identical(gone, _selected)) _focus(heir);
      return;
    }
    final candidates = [
      for (final thread in _threads)
        if (!thread.archived &&
            !identical(thread, gone) &&
            !_deleting.contains(thread) &&
            _projects.contains(thread.project) &&
            !isAppFolder(thread.project.path))
          thread,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _grid.clear();
    _selected = null;
    if (candidates.isEmpty) {
      create(project: gone.project);
    } else {
      _focus(candidates.first);
    }
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _userSettings?.removeListener(_codexAgentSettingChanged);
    // Not done, then: nothing of them changed (see [_later]).
    for (final timer in _waiting) {
      timer.cancel();
    }
    if (resumes.resume == _resumeAfterReset) resumes.resume = null;
    icons.removeListener(notifyListeners);
    for (final MapEntry(key: path, value: listener) in _unreached.entries) {
      SshHosts.instance[RemoteLocation.hostOf(path)!].removeListener(listener);
    }
    if (_draftTimer?.isActive ?? false) {
      _draftTimer!.cancel();
      _writeDrafts();
    }
    for (final MapEntry(key: thread, value: listener) in _listeners.entries) {
      thread.session
        ..removeListener(listener)
        ..stop()
        ..dispose();
    }
    _codexAgentEnabled.dispose();
    super.dispose();
  }
}
