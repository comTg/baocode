part of 'sidebar.dart';

// The conversations of the computers this one is linked to (see
// lib/link/desktop_link.dart), in the sidebar's list: among this one's
// where it lists everything (All), or alone, switched to one of them.

/// A linked computer's conversation, as it is picked.
typedef _LinkedId = ({String host, String session});

class _LinkedProject {
  _LinkedProject(this.host, this.info);

  final LinkedDesktop host;
  final ProjectInfo info;
  final List<_LinkedRow> rows = [];

  String get groupId => 'linkedDesktop:${host.id}:${info.id}';

  /// Its icon's slot, which the picker floats under.
  Object get iconSlot => (#linkedIcon, groupId);

  /// Among other computers' projects: which one's it is too.
  String get label => '${info.name} · ${host.name}';

  DateTime? get activity {
    if (info.lastActivity case final at?) return at;
    DateTime? latest;
    for (final row in rows) {
      for (final one in row.withChildren) {
        final at = one.session.updatedAt;
        if (latest == null || at.isAfter(latest)) latest = at;
      }
    }
    return latest;
  }
}

class _LinkedRow {
  _LinkedRow(this.project, this.session);

  final _LinkedProject project;
  final SessionSummary session;

  /// The conversations listed under this one, the last active first.
  final List<_LinkedRow> children = [];

  Key get key => ValueKey((project.host.id, session.id));

  _LinkedId get id => (host: project.host.id, session: session.id);

  /// Under which the fold of [children] is kept here, as a group's is (see
  /// [Workspace.toggleCollapsed]), and whether all of them show
  /// ([Workspace.isExpanded]).
  String get childrenGroup =>
      Workspace.linkedAsidesGroup(project.host.id, session.id);

  ThreadIndicator get indicator => switch (session.status) {
    LinkSessionStatus.running => ThreadIndicator.running,
    LinkSessionStatus.needsInput => ThreadIndicator.needsInput,
    LinkSessionStatus.idle =>
      session.unread ? ThreadIndicator.unread : ThreadIndicator.idle,
  };

  Iterable<_LinkedRow> get withChildren sync* {
    yield this;
    yield* children;
  }
}

/// [host]'s [infos] with [sessions] under them, at most one level deep:
/// a session whose [SessionSummary.parentId] names another listed session of
/// the same host follows it (across projects too). Orphans, self-references
/// and cycles stay top-level.
List<_LinkedProject> _groupLinkedSessions(
  LinkedDesktop host,
  List<ProjectInfo> infos,
  Iterable<SessionSummary> sessions,
) {
  final projects = <String, _LinkedProject>{
    for (final info in infos) info.id: _LinkedProject(host, info),
  };
  final rows = <_LinkedRow>[];
  final byId = <String, _LinkedRow>{};
  for (final session in sessions) {
    final project = projects[session.project];
    if (project == null) continue;
    final row = _LinkedRow(project, session);
    rows.add(row);
    byId[session.id] = row;
  }
  for (final row in rows) {
    final parentId = row.session.parentId;
    final parent = parentId != null && parentId != row.session.id
        ? byId[parentId]
        : null;
    final parentLink = parent?.session.parentId;
    final parentHasParent =
        parent != null &&
        parentLink != null &&
        parentLink != parent.session.id &&
        byId.containsKey(parentLink);
    if (parent == null || parentHasParent) {
      row.project.rows.add(row);
    } else {
      parent.children.add(row);
    }
  }
  for (final row in rows) {
    row.children.sort(_newerLinkedFirst);
  }
  return projects.values.toList();
}

int _newerLinkedFirst(_LinkedRow a, _LinkedRow b) =>
    b.session.updatedAt.compareTo(a.session.updatedAt);

/// A project's conversations, or the pinned ones: as ordered by hand on
/// their computer, else the newest first.
int _linkedSidebarOrder(_LinkedRow a, _LinkedRow b) =>
    switch ((a.session.sidebarOrder, b.session.sidebarOrder)) {
      (final a?, final b?) => a.compareTo(b),
      (null, final int _) => -1,
      (final int _, null) => 1,
      _ => _newerLinkedFirst(a, b),
    };

extension _LinkedList on _SidebarState {
  /// The computer the list is switched to.
  LinkedDesktop? get _filteredDesktop => widget.linkedDesktop?.filteredHost;

  /// A linked computer's list searched: every match is listed, nothing
  /// folded or left under Show More.
  bool get _searchingLinked => _linkedSearch?.trim().isNotEmpty ?? false;

  /// What the list shows of the linked computers: the one switched to, or,
  /// listing All, each as it last told (while connected).
  List<(LinkedDesktop, LinkState)> _linkedStates() {
    final link = widget.linkedDesktop;
    if (link == null) return const [];
    if (link.filteredHost case final host?) {
      final state = _linkedStateOf(host);
      return state == null ? const [] : [(host, state)];
    }
    if (!_workspace.sidebarAllSelected) return const [];
    return [
      for (final host in link.hosts)
        if (link.stateOf(host.id) case final state?) (host, state),
    ];
  }

  List<_LinkedProject> _linkedProjects() => [
    for (final (host, state) in _linkedStates())
      ..._groupLinkedSessions(host, state.projects, state.sessions),
  ];

  /// [project]'s group; its pinned conversations are in the pinned one.
  _Group _linkedGroup(_LinkedProject project, String label) => _Group(
    project.groupId,
    label,
    const [],
    linkedProject: project,
    linkedSessions: [
      for (final row in project.rows)
        if (!row.session.pinned) row,
    ]..sort(_linkedSidebarOrder),
  );

  /// Each computer's pinned conversations, in its order.
  List<_LinkedRow> _linkedPinned(List<_LinkedProject> projects) {
    final byHost = <String, List<_LinkedRow>>{};
    for (final project in projects) {
      for (final row in project.rows) {
        if (row.session.pinned) (byHost[project.host.id] ??= []).add(row);
      }
    }
    return [
      for (final rows in byHost.values) ...(rows..sort(_linkedSidebarOrder)),
    ];
  }

  /// The list switched to [host]: its pinned conversations, then its
  /// projects, those the search matches.
  List<_Group> _filteredGroups(LinkedDesktop host) {
    final state = _linkedStates().firstOrNull?.$2;
    if (state == null) return const [];
    final query = _linkedSearch?.trim().toLowerCase() ?? '';
    final names = {
      for (final project in state.projects)
        project.id: project.name.toLowerCase(),
    };
    // Searched first, then nested: a match whose parent is not one stays
    // top-level, and a parent does not bring back its children.
    final projects = _groupLinkedSessions(host, state.projects, [
      for (final session in state.sessions)
        if (session.title.toLowerCase().contains(query) ||
            (names[session.project]?.contains(query) ?? false))
          session,
    ]);
    final pinned = _linkedPinned(projects);
    return [
      if (pinned.isNotEmpty)
        _Group(
          _pinnedGroup,
          context.l10n.sidebarPinned,
          const [],
          linkedSessions: pinned,
        ),
      for (final project in projects)
        if (project.rows.isNotEmpty || names[project.info.id]!.contains(query))
          _linkedGroup(project, project.info.name),
    ];
  }

  /// This computer's projects and the linked ones': the pinned on top, then
  /// by their latest activity. Ordered by hand, the linked ones come first:
  /// they cannot be dragged into this computer's order.
  List<_Group> _mergeProjectGroups(
    List<_Group> local,
    List<_LinkedProject> linked,
  ) {
    if (linked.isEmpty) return local;
    bool pinned(_Group group) => switch (group.project) {
      final project? => _workspace.isPinnedProject(project),
      null => group.linkedProject?.info.pinned == true,
    };
    final remote = [
      for (final project in linked) _linkedGroup(project, project.label),
    ];
    final top = [...local.where(pinned), ...remote.where(pinned)];
    final localRest = [...local.where((group) => !pinned(group))];
    final remoteRest = [...remote.where((group) => !pinned(group))];
    if (_workspace.projectSort == ProjectSort.manual) {
      return [...top, ...remoteRest, ...localRest];
    }
    final activity = _workspace.sidebarProjectActivity();
    final ranked =
        [
          for (final (index, group) in [...localRest, ...remoteRest].indexed)
            (
              index: index,
              group: group,
              time: group.linkedProject?.activity ?? activity[group.project],
            ),
        ]..sort((a, b) {
          final (ta, tb) = (a.time, b.time);
          if (ta != null && tb != null && ta != tb) return tb.compareTo(ta);
          if ((ta == null) != (tb == null)) return ta == null ? 1 : -1;
          return a.index.compareTo(b.index);
        });
    return [...top, for (final entry in ranked) entry.group];
  }

  /// Whether [row] is the linked conversation open.
  bool _isLinkedOpen(_LinkedRow row) {
    final link = widget.linkedDesktop;
    return link?.host?.id == row.project.host.id &&
        link?.session?.id == row.session.id;
  }

  bool _linkedAsidesFolded(_LinkedRow row) =>
      !_searchingLinked && _workspace.isCollapsed(row.childrenGroup);

  /// The conversations listed under [row], as this computer's are (see
  /// [_SidebarState._asidesListed]).
  _Asides<_LinkedRow> _linkedAsidesListed(_LinkedRow row) => _searchingLinked
      ? (head: row.children, more: null, tail: const <_LinkedRow>[])
      : _asidesShown(
          row.children,
          folded: _workspace.isCollapsed(row.childrenGroup),
          expanded: _workspace.isExpanded(row.childrenGroup),
          open: _isLinkedOpen,
          statusOf: (child) => child.indicator.status,
        );

  /// As [_SidebarState._activeRow], and the open one: kept past a project's
  /// most recent, its children's too.
  bool _keptLinked(_LinkedRow row) => row.withChildren.any(
    (one) =>
        _isLinkedOpen(one) ||
        one.indicator.status.index <= ThreadStatus.running.index,
  );

  VoidCallback? _newChatOn(_LinkedProject? project) {
    final link = widget.linkedDesktop;
    final create = widget.onNewLinkedChat;
    if (project == null ||
        link == null ||
        create == null ||
        !link.canCreateSessionOn(project.host.id)) {
      return null;
    }
    return () {
      if (!link.canCreateSessionOn(project.host.id)) return;
      link.focusHost(project.host.id);
      create(project.info);
    };
  }

  /// The state [host] last told, as its conversations are listed by: its
  /// last list stays while it is reconnected to.
  LinkState? _linkedStateOf(LinkedDesktop host) {
    final link = widget.linkedDesktop;
    if (link == null) return null;
    final live = link.host?.id == host.id ? link.state : link.stateOf(host.id);
    return live ?? link.lastStateOf(host.id);
  }

  /// A plain click opens [row]'s conversation; a modifier one only picks it,
  /// among those of its own computer.
  void _tapLinked(_LinkedRow row) {
    _listFocus.requestFocus();
    final keyboard = HardwareKeyboard.instance;
    final id = row.id;
    final range = keyboard.isShiftPressed;
    final toggle =
        !range &&
        (ideUsesMacKeys ? keyboard.isMetaPressed : keyboard.isControlPressed);
    _update(() {
      // This computer's and another's are not picked together.
      _listSelection.select(null);
      if (range) {
        _linkedSelection.range(id, [
          for (final one in _orderedLinked)
            if (one.id.host == id.host) one.id,
        ]);
      } else if (toggle &&
          _linkedSelection.values.every((one) => one.host == id.host)) {
        _linkedSelection.toggle(id);
      } else {
        _linkedSelection.select(id);
      }
    });
    if (range || toggle) return;
    widget.linkedDesktop!.openSessionOn(id.host, id.session);
    widget.onOpened?.call();
  }

  /// What [row]'s menu acts on, as [_SidebarState._targetsFor] does here.
  List<_LinkedRow> _linkedTargets(_LinkedRow row) {
    final picked = _linkedSelection.values;
    return picked.length < 2 || !picked.contains(row.id)
        ? [row]
        : [
            for (final one in _orderedLinked)
              if (picked.contains(one.id)) one,
          ];
  }

  Widget _buildLinkedRow(_ListRow item) {
    final row = item.linked!;
    final group = item.group;
    final host = row.project.host;
    final folded = _linkedAsidesFolded(row);
    var indicator = row.indicator;
    if (folded) {
      for (final child in row.children) {
        if (child.indicator.index < indicator.index) {
          indicator = child.indicator;
        }
      }
    }
    // Named where the heading does not say its project.
    final project =
        !group.isProject ||
            (item.aside && !identical(row.project, group.linkedProject))
        ? row.project
        : null;
    final tags = _hostTags(_linkedStateOf(host));
    return _LinkedSessionRow(
      session: row.session,
      indicator: indicator,
      selected:
          _linkedSelection.values.contains(row.id) ||
          (_linkedSelection.values.isEmpty &&
              _listSelection.values.isEmpty &&
              !_onOwnPage &&
              _isLinkedOpen(row)),
      tags: _tagsOn(row.session, tags),
      menuWidth: tags.isEmpty ? 184 : 216,
      summarizingTitle: _linkedSummarizing.contains(row.id),
      asideLine: item.asideLine,
      asides: row.children.isEmpty || item.aside || _searchingLinked
          ? null
          : (
              count: row.children.length,
              folded: folded,
              onToggle: () => _workspace.toggleCollapsed(row.childrenGroup),
            ),
      projectName: _filteredDesktop == null
          ? project?.label
          : project?.info.name,
      projectIcon: project == null
          ? null
          : _linkedRowIcon(project.info, _workspace),
      projectLabel: row.project.label,
      menu: (anchor) => _linkedSessionMenu(anchor, row, aside: item.aside),
      onTap: () => _tapLinked(row),
    );
  }

  /// The search over a linked computer's list: its projects and
  /// conversations filtered in place, by their names.
  Widget _buildLinkedSearch() {
    final l10n = context.l10n;
    const size = 24.0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              _setLinkedSearch(null),
        },
        child: TextFormField(
          // Kept as the speed search takes the row and gives it back.
          initialValue: _linkedSearch,
          autofocus: true,
          style: const TextStyle(fontSize: 12.5),
          textAlignVertical: TextAlignVertical.center,
          onChanged: _setLinkedSearch,
          decoration: InputDecoration(
            isDense: true,
            constraints: const BoxConstraints.tightFor(height: size),
            contentPadding: EdgeInsets.zero,
            hintText: l10n.sidebarSearch,
            prefixIconConstraints: const BoxConstraints.tightFor(width: size),
            prefixIcon: const Icon(Codicons.search, size: 14),
            suffixIconConstraints: const BoxConstraints.tightFor(width: size),
            suffixIcon: SidebarIconButton(
              icon: Codicons.close,
              size: size,
              tooltip: l10n.sidePanelCloseSearch,
              onTap: () => _setLinkedSearch(null),
            ),
            border: const OutlineInputBorder(),
          ),
        ),
      ),
    );
  }

  Widget _buildNoLinkedProjects(LinkedDesktop host) {
    // Nothing told of it yet: nothing to say of it.
    if (_linkedStates().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Text(
        _linkedSearch?.isNotEmpty ?? false
            ? context.l10n.findNoResults
            : context.l10n.sidebarNoProjectsOn(host.name),
        textAlign: TextAlign.center,
        style: TextStyle(color: AppColors.textFaint, fontSize: 12),
      ),
    );
  }
}

/// A linked computer's project's icon on its heading, as this computer's
/// are; a picture of that computer's own library shows as its folder.
Widget _linkedProjectIcon(ProjectInfo project, Workspace workspace) {
  final icon = ProjectIcon.fromJson(project.icon);
  return SizedBox.square(
    dimension: _HeaderIcon.extent,
    child: Center(
      child: ProjectIconView(
        icon: icon is LibraryIcon ? null : icon,
        library: workspace.icons,
        size: _HeaderIcon.iconSize,
        color: AppColors.textMuted,
      ),
    ),
  );
}

/// Before the project's name on a conversation's row, where it has one.
Widget? _linkedRowIcon(ProjectInfo project, Workspace workspace) =>
    switch (ProjectIcon.fromJson(project.icon)) {
      null || LibraryIcon() => null,
      final icon => ProjectIconView(
        icon: icon,
        library: workspace.icons,
        size: 14,
        color: AppColors.textFaint,
      ),
    };

/// The tags [state]'s computer has for its conversations.
List<ThreadTag> _hostTags(LinkState? state) => [
  for (final tag in state?.tags ?? const <Map<String, Object?>>[])
    ?ThreadTag.fromJson(tag),
];

/// [session]'s, among its computer's [tags].
List<ThreadTag> _tagsOn(SessionSummary session, List<ThreadTag> tags) => [
  for (final id in session.tags) ?tags.where((tag) => tag.id == id).firstOrNull,
];

/// What a linked conversation's menu does, on its own computer.
extension _LinkedMenu on _SidebarState {
  /// What can be done to [row]'s conversation from here, or to those picked
  /// with it, as this computer's menu has it: none of what its computer
  /// takes none of. [anchor] is the row's, for the tag picker.
  List<SidebarMenuItem> _linkedSessionMenu(
    BuildContext anchor,
    _LinkedRow row, {
    required bool aside,
  }) {
    final link = widget.linkedDesktop!;
    final host = row.project.host;
    final l10n = context.l10n;
    final sessions = [for (final one in _linkedTargets(row)) one.session];
    final count = sessions.length;
    final actions = link.supportsSessionActionsOn(host.id);
    final tagging = link.supportsSessionMenuOn(host.id);
    final pinned = sessions.every((session) => session.pinned);
    // Children first: a conversation takes its asides with it.
    Future<void> remove(Future<void> Function(SessionSummary) action) =>
        _runLinked(host, sessions.reversed.toList(), action);
    final pin = SidebarMenuItem(
      count > 1
          ? pinned
                ? l10n.sidebarUnpinCount(count)
                : l10n.sidebarPinCount(count)
          : pinned
          ? l10n.sidebarUnpin
          : l10n.sidebarPin,
      icon: pinned ? Icons.push_pin : Icons.push_pin_outlined,
      onSelected: () => unawaited(
        _runLinked(
          host,
          sessions,
          (session) => link.pinSession(host.id, session.id, !pinned),
        ),
      ),
    );
    final archive = SidebarMenuItem(
      count > 1 ? l10n.sidebarArchiveCount(count) : l10n.sidebarArchive,
      icon: Icons.inventory_2_outlined,
      onSelected: () => unawaited(
        remove((session) => link.archiveSession(host.id, session.id)),
      ),
    );
    final delete = SidebarMenuItem(
      count > 1 ? l10n.sidebarDeleteCount(count) : l10n.commonDelete,
      icon: Icons.delete_outline_rounded,
      destructive: true,
      onSelected: () => unawaited(_deleteLinked(host, sessions)),
    );
    // Several: only what is done to them all, saying how many.
    if (count > 1) {
      return [
        if (actions) ...[pin, archive],
        if (tagging) ..._linkedTagItems(anchor, host, sessions),
        if (actions) delete,
      ];
    }
    final session = sessions.single;
    final open = link.host?.id == host.id && link.session?.id == session.id
        ? link.session
        : null;
    final summarizing = _linkedSummarizing.contains(row.id);
    return [
      if (actions)
        SidebarMenuItem(
          l10n.commonRename,
          icon: Icons.edit_outlined,
          onSelected: () => unawaited(_renameLinked(host, session)),
        ),
      // Titled from what was said: nothing before the first message.
      if (tagging && session.sessionId != null)
        SidebarMenuItem(
          summarizing ? l10n.chatTitleSummarizing : l10n.chatTitleSummarize,
          icon: summarizing ? null : Codicons.sparkle,
          leading: summarizing
              ? IdeSpinning(
                  Icon(Codicons.loading, size: 14, color: AppColors.textMuted),
                )
              : null,
          onSelected: summarizing
              ? () {}
              : () => unawaited(_summarizeLinked(host, session)),
        ),
      if (actions && !aside) pin,
      if (actions) archive,
      if (tagging) ..._linkedTagItems(anchor, host, sessions),
      // Not offered where the one open says it cannot be copied.
      if (link.supportsForkOn(host.id) &&
          session.sessionId != null &&
          !(open != null && open.ready && !open.canFork))
        SidebarMenuItem(
          l10n.sidebarFork,
          icon: Codicons.repoForked,
          onSelected: () => unawaited(_forkLinked(host, session)),
        ),
      if (session.sessionId case final id?)
        SidebarMenuItem(
          l10n.sidebarCopySessionId,
          icon: Icons.content_copy_rounded,
          onSelected: () =>
              unawaited(Clipboard.setData(ClipboardData(text: id))),
        ),
      if (actions) delete,
    ];
  }

  List<SidebarMenuItem> _linkedTagItems(
    BuildContext anchor,
    LinkedDesktop host,
    List<SessionSummary> sessions,
  ) {
    final tags = _hostTags(_linkedStateOf(host));
    void openPicker(Rect rect) => ThreadTagPicker.openOn(
      context,
      targets: _LinkedTagTargets(this, host, {
        for (final session in sessions) session.id,
      }),
      anchor: rect,
      closeOnCreate: true,
    );
    Rect rect() => switch (anchor.findRenderObject()) {
      final RenderBox box when box.attached && box.hasSize =>
        box.localToGlobal(Offset.zero) & box.size,
      _ => Rect.zero,
    };
    if (tags.isEmpty) {
      return [
        SidebarMenuItem(
          context.l10n.sidebarAddTag,
          icon: Icons.label_outline_rounded,
          onSelected: () => openPicker(rect()),
        ),
      ];
    }
    bool has(SessionSummary session, ThreadTag tag) =>
        session.tags.contains(tag.id);
    return [
      const SidebarMenuItem.divider(),
      SidebarMenuItem.custom(
        builder: (menuContext, close) => ThreadTagMenuSection(
          tags: tags,
          isSelected: (tag) => sessions.every((one) => has(one, tag)),
          isPartial: (tag) =>
              sessions.length > 1 &&
              sessions.any((one) => has(one, tag)) &&
              !sessions.every((one) => has(one, tag)),
          onToggle: (tag) {
            final allHave = sessions.every((one) => has(one, tag));
            close();
            unawaited(_tagLinked(host, sessions, tag.id, !allHave));
          },
          onCreate: () {
            final at = rect();
            close();
            openPicker(at);
          },
          // The tags themselves are its computer's to edit.
          onEdit: null,
        ),
      ),
      const SidebarMenuItem.divider(),
    ];
  }

  /// Does [action] to each of [targets] on [host], one after another; what
  /// could not be done is told, once.
  Future<void> _runLinked<T>(
    LinkedDesktop host,
    List<T> targets,
    Future<void> Function(T) action,
  ) async {
    var failed = 0;
    for (final target in targets) {
      try {
        await action(target);
      } on Object {
        failed++;
      }
    }
    if (failed == 0 || !mounted) return;
    final l10n = context.l10n;
    await showIdeDialog(
      context,
      message: targets.length == 1
          ? l10n.desktopLinkSessionActionError(host.name)
          : l10n.desktopLinkSessionsActionError(
              failed,
              targets.length,
              host.name,
            ),
      buttons: const [],
      cancel: l10n.commonOk,
      type: IdeDialogType.error,
    );
  }

  Future<void> _renameLinked(LinkedDesktop host, SessionSummary session) async {
    final l10n = context.l10n;
    final result = await showIdeInputDialog(
      context,
      message: l10n.commonRename,
      buttons: [l10n.commonRename],
      inputs: [IdeDialogInput(value: session.title)],
      type: IdeDialogType.question,
    );
    final title = result?.button == 0 ? result!.values.first.trim() : '';
    if (title.isEmpty || title == session.title || !mounted) return;
    await _runLinked(
      host,
      [session],
      (session) =>
          widget.linkedDesktop!.renameSession(host.id, session.id, title),
    );
  }

  /// Asked first, once: nothing here undoes it.
  Future<void> _deleteLinked(
    LinkedDesktop host,
    List<SessionSummary> sessions,
  ) async {
    final l10n = context.l10n;
    final one = sessions.length == 1;
    final choice = await showIdeDialog(
      context,
      message: one
          ? l10n.desktopLinkDeletePrompt(sessions.single.title, host.name)
          : l10n.desktopLinkDeleteCountPrompt(sessions.length, host.name),
      detail: one
          ? l10n.desktopLinkDeleteDetail
          : l10n.desktopLinkDeleteCountDetail,
      buttons: [l10n.commonDelete],
    );
    if (choice != 0 || !mounted) return;
    await _runLinked(
      host,
      sessions.reversed.toList(),
      (session) => widget.linkedDesktop!.deleteSession(host.id, session.id),
    );
  }

  /// Puts [tag] on those of [sessions] without it, or takes it off those
  /// with it.
  Future<void> _tagLinked(
    LinkedDesktop host,
    List<SessionSummary> sessions,
    String tag,
    bool applied,
  ) => _runLinked(
    host,
    [
      for (final session in sessions)
        if (session.tags.contains(tag) != applied) session,
    ],
    (session) =>
        widget.linkedDesktop!.tagSession(host.id, session.id, tag, applied),
  );

  /// A new tag on [host], made on the first of [sessions] and put on the
  /// others.
  Future<void> _createLinkedTag(
    LinkedDesktop host,
    List<SessionSummary> sessions, {
    required String label,
    required String? color,
  }) {
    final link = widget.linkedDesktop!;
    String? tag;
    return _runLinked(host, sessions, (session) async {
      if (tag case final made?) {
        await link.tagSession(host.id, session.id, made, true);
      } else {
        tag = await link.createTag(
          host.id,
          session.id,
          label: label,
          color: color,
        );
      }
    });
  }

  /// As [_SidebarState._summarizeTitle]; its computer names it.
  Future<void> _summarizeLinked(
    LinkedDesktop host,
    SessionSummary session,
  ) async {
    final id = (host: host.id, session: session.id);
    if (!_linkedSummarizing.add(id)) return;
    _update(() {});
    String? title;
    var gone = false;
    try {
      title = await widget.linkedDesktop!.summarizeSessionTitle(
        host.id,
        session.id,
      );
    } on LinkRemoteException catch (error) {
      // Archived or deleted there while it was made.
      gone = error.code == LinkErrors.notFound;
    } on Object {
      title = null;
    }
    if (!mounted) return;
    _update(() => _linkedSummarizing.remove(id));
    if (title == null && !gone) {
      showNoticeToast(context, context.l10n.chatTitleSummarizeFailed);
    }
  }

  /// Copies it there and shows the copy, as this computer's Fork does.
  Future<void> _forkLinked(LinkedDesktop host, SessionSummary session) =>
      _runLinked(host, [session], (session) async {
        await widget.linkedDesktop!.forkSessionOn(host.id, session.id);
        if (mounted) widget.onOpened?.call();
      });
}

/// What a linked computer's project's menu does, on that computer.
extension _LinkedProjectMenu on _SidebarState {
  /// As this computer's projects have it, less what is of its own disk: none
  /// of what its computer takes none of.
  List<SidebarMenuItem> _linkedProjectMenu(_LinkedProject project) {
    final link = widget.linkedDesktop!;
    final host = project.host.id;
    final info = project.info;
    final l10n = context.l10n;
    final offered = link.supportsProjectMenuOn(host);
    final pinned = info.pinned ?? false;
    return [
      if (_newChatOn(project) case final create?)
        SidebarMenuItem(
          l10n.sidebarNewAgentHere,
          icon: Icons.add_rounded,
          onSelected: create,
        ),
      if (offered) ...[
        SidebarMenuItem(
          l10n.commonRename,
          icon: Icons.edit_outlined,
          onSelected: () => unawaited(_renameLinkedProject(project)),
        ),
        SidebarMenuItem(
          pinned ? l10n.sidebarUnpin : l10n.sidebarPin,
          icon: pinned ? Icons.push_pin : Icons.push_pin_outlined,
          onSelected: () => unawaited(
            _runLinkedProject(
              project,
              () => link.pinProject(host, info.id, !pinned),
            ),
          ),
        ),
        SidebarMenuItem(
          l10n.sidebarChangeIcon,
          icon: Icons.emoji_emotions_outlined,
          onSelected: () => _openLinkedIconPicker(project),
        ),
      ],
      SidebarMenuItem(
        l10n.workspaceCopyPath,
        icon: Icons.content_copy_rounded,
        onSelected: () =>
            unawaited(Clipboard.setData(ClipboardData(text: info.path))),
      ),
      if (offered) ...[
        SidebarMenuItem(
          l10n.sidebarArchiveAll,
          icon: Icons.inventory_2_outlined,
          onSelected: () => unawaited(
            _runLinkedProject(
              project,
              () => link.archiveProject(host, info.id),
            ),
          ),
        ),
        SidebarMenuItem(
          l10n.sidebarRemoveFromList,
          icon: Icons.visibility_off_outlined,
          onSelected: () => unawaited(_hideLinkedProject(project)),
        ),
      ],
    ];
  }

  /// Whether its computer did [action]; told when it could not.
  Future<bool> _runLinkedProject(
    _LinkedProject project,
    Future<void> Function() action,
  ) async {
    try {
      await action();
      return true;
    } on Object {
      // Told below.
    }
    if (!mounted) return false;
    final l10n = context.l10n;
    await showIdeDialog(
      context,
      message: l10n.desktopLinkProjectActionError(
        project.info.name,
        project.host.name,
      ),
      buttons: const [],
      cancel: l10n.commonOk,
      type: IdeDialogType.error,
    );
    return false;
  }

  Future<void> _renameLinkedProject(_LinkedProject project) async {
    final l10n = context.l10n;
    final info = project.info;
    final result = await showIdeInputDialog(
      context,
      message: l10n.commonRename,
      buttons: [l10n.commonRename],
      inputs: [IdeDialogInput(value: info.name)],
      type: IdeDialogType.question,
    );
    final name = result?.button == 0 ? result!.values.first.trim() : '';
    if (name.isEmpty || name == info.name || !mounted) return;
    await _runLinkedProject(
      project,
      () => widget.linkedDesktop!.renameProject(project.host.id, info.id, name),
    );
  }

  /// Off its computer's list at once, and back on it by Undo.
  Future<void> _hideLinkedProject(_LinkedProject project) async {
    final link = widget.linkedDesktop!;
    Future<bool> hide(bool hidden) => _runLinkedProject(
      project,
      () => link.hideProject(project.host.id, project.info.id, hidden),
    );
    if (!await hide(true) || !mounted) return;
    showUndoToast(
      context,
      context.l10n.sidebarProjectRemoved(project.info.name),
      onUndo: () => unawaited(hide(false)),
      shown: Workspace.deleteDelay,
    );
  }

  /// As [_SidebarState._openIconPicker], without the pictures: they are in
  /// this computer's library.
  void _openLinkedIconPicker(_LinkedProject project) {
    final box = _box(project.iconSlot) ?? _box(project.groupId);
    if (box == null) return;
    final link = widget.linkedDesktop!;
    final id = project.info.id;
    ProjectIconPicker.toggleFor(
      context,
      workspace: _workspace,
      target: IconPickerTarget(
        icon: () => ProjectIcon.fromJson(
          _linkedStateOf(project.host)?.projects
              .where((one) => one.id == id)
              .firstOrNull
              ?.icon,
        ),
        setIcon: (icon) => unawaited(
          _runLinkedProject(
            project,
            () => link.setProjectIcon(project.host.id, id, icon?.toJson()),
          ),
        ),
        changes: link,
        pictures: false,
      ),
      of: project.iconSlot,
      anchor: box.localToGlobal(Offset.zero) & box.size,
    );
  }
}

/// Conversations of [host]'s, as the tag picker tags them.
class _LinkedTagTargets implements ThreadTagTargets {
  _LinkedTagTargets(this._sidebar, this._host, this._ids);

  final _SidebarState _sidebar;
  final LinkedDesktop _host;
  final Set<String> _ids;

  List<SessionSummary> get _sessions => [
    for (final session
        in _sidebar._linkedStateOf(_host)?.sessions ?? const <SessionSummary>[])
      if (_ids.contains(session.id)) session,
  ];

  @override
  Listenable get changes => _sidebar.widget.linkedDesktop!;

  @override
  List<ThreadTag> get tags => _hostTags(_sidebar._linkedStateOf(_host));

  @override
  List<Set<String>> get tagged => [
    for (final session in _sessions) session.tags.toSet(),
  ];

  @override
  Workspace? get library => null;

  @override
  void create({required String label, required String? color}) => unawaited(
    _sidebar._createLinkedTag(_host, _sessions, label: label, color: color),
  );

  @override
  void setApplied(String tagId, bool applied) =>
      unawaited(_sidebar._tagLinked(_host, _sessions, tagId, applied));

  @override
  void clear() => unawaited(
    _sidebar._runLinked(
      _host,
      [
        for (final session in _sessions)
          if (session.tags.isNotEmpty) session,
      ],
      (session) async {
        for (final tag in session.tags) {
          await _sidebar.widget.linkedDesktop!.tagSession(
            _host.id,
            session.id,
            tag,
            false,
          );
        }
      },
    ),
  );
}

/// A linked computer's conversation's row, laid out as [_ThreadRow] lays
/// out this computer's: nothing here drags it.
class _LinkedSessionRow extends StatelessWidget {
  const _LinkedSessionRow({
    required this.session,
    required this.indicator,
    required this.selected,
    required this.onTap,
    required this.menu,
    required this.projectLabel,
    this.tags = const [],
    this.menuWidth = 184,
    this.summarizingTitle = false,
    this.projectName,
    this.projectIcon,
    this.asideLine,
    this.asides,
  });

  final SessionSummary session;

  /// The most urgent mark among it and its folded children.
  final ThreadIndicator indicator;
  final bool selected;
  final VoidCallback onTap;

  /// Its right click's menu (see [_LinkedMenu._linkedSessionMenu]), given
  /// the row's context; none when empty.
  final List<SidebarMenuItem> Function(BuildContext row) menu;
  final double menuWidth;

  /// As [_ThreadRow.tags] and [_ThreadRow.summarizingTitle].
  final List<ThreadTag> tags;
  final bool summarizingTitle;

  /// Its project and computer, as its hover says.
  final String projectLabel;

  /// Beside the title, where the heading does not say it.
  final String? projectName;
  final Widget? projectIcon;

  /// As [_ThreadRow.asideLine] and [_ThreadRow.asides].
  final SidebarAsideLine? asideLine;
  final ({int count, bool folded, VoidCallback onToggle})? asides;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    child: SidebarMenu(
      width: menuWidth,
      items: () => menu(context),
      placement: (side: FloatingSide.bottom, align: FloatingAlign.end),
      builder: (context, sidebarMenu) => CustomPaint(
        foregroundPainter: asideLine == null
            ? null
            : SidebarAsideTreeLinePainter(
                line: asideLine!,
                color: _ThreadRow._asideTreeLineColor(),
              ),
        child: IdeListRow(
          selected: selected,
          keepSelectionActive: true,
          highlighted: sidebarMenu.isOpen,
          onTap: onTap,
          onContextMenu: (position) {
            if (menu(context).isNotEmpty) sidebarMenu.open(position);
          },
          builder: (context, hovered) =>
              _buildContent(context, hovered, sidebarMenu.isOpen),
        ),
      ),
    ),
  );

  Widget _buildContent(BuildContext context, bool hovered, bool menuOpen) {
    final l10n = context.l10n;
    final active = hovered || menuOpen;
    final foreground = selected
        ? IdeListColors.activeSelectionForeground
        : active
        ? IdeListColors.hoverForeground
        : IdeListColors.foreground;
    final aside = asideLine != null;
    final time = relativeTime(session.updatedAt, DateTime.now(), l10n);
    final onSolidSelection =
        selected && !themeColors.dark && foreground.computeLuminance() > 0.5;
    Widget gap(Widget child) =>
        Padding(padding: const EdgeInsets.only(left: 6), child: child);
    return Padding(
      padding: EdgeInsets.only(
        left: aside
            ? _ThreadRow._baseLeftPadding +
                  _ThreadRow._leadingTotal +
                  _asideIndent
            : _ThreadRow._baseLeftPadding,
        right: 4,
      ),
      child: GiveWayRow(
        children: [
          GiveWay(
            !aside || indicator != ThreadIndicator.idle
                ? Padding(
                    padding: const EdgeInsets.only(
                      right: _ThreadRow._leadingSlotGap,
                    ),
                    child: SizedBox(
                      width: _ThreadRow._leadingSlotWidth,
                      child: Center(
                        child: switch (asides) {
                          final asides? when active => _AsidesArrow(
                            folded: asides.folded,
                            tooltip: asides.folded
                                ? l10n.sidebarUnfoldAsides(asides.count)
                                : l10n.sidebarFoldAsides,
                            onTap: asides.onToggle,
                          ),
                          _ => StatusIndicator.from(indicator),
                        },
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          if (tags.isNotEmpty)
            GiveWay(
              priority: 5,
              compact: ThreadTagStrip(
                tags: tags,
                compact: true,
                onSolidSelection: onSolidSelection,
              ),
              ThreadTagStrip(tags: tags, onSolidSelection: onSolidSelection),
            ),
          GiveWay.fill(
            minWidth: _ThreadRow._titleMinWidth,
            _RowHover(
              content: (context) =>
                  _buildHover([projectLabel, ?indicator.label(l10n), time]),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _buildTitle(foreground, hovered),
              ),
            ),
          ),
          if (summarizingTitle)
            GiveWay(
              gap(
                IdeHover(
                  message: l10n.chatTitleSummarizing,
                  child: IdeSpinning(
                    Icon(
                      Codicons.loading,
                      size: 12,
                      color: selected ? foreground : AppColors.textMuted,
                    ),
                  ),
                ),
              ),
            ),
          if (asides case (:final count, folded: true, :final onToggle))
            GiveWay(
              priority: 4,
              gap(
                IdeHover(
                  message: l10n.sidebarUnfoldAsides(count),
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onToggle,
                      child: _TagPill(
                        color: selected ? foreground : AppColors.textMuted,
                        icon: Codicons.commentDiscussion,
                        label: '$count',
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (SidebarTimes.shown.value)
            GiveWay(
              priority: 1,
              gap(
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 26),
                  child: Text(
                    session.status == LinkSessionStatus.needsInput ? '' : time,
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    style: TextStyle(
                      color: selected
                          ? ThemeSurfaceStyle.current?.selectedTimeColor ??
                                foreground.withValues(
                                  alpha: foreground.a * 0.72,
                                )
                          : AppColors.textFaint,
                      fontSize: 11,
                      fontWeight: selected && ThemeSurfaceStyle.current != null
                          ? FontWeight.w500
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          const GiveWay(SizedBox(width: 2)),
        ],
      ),
    );
  }

  /// The whole title, its tags, and [more], as the row has no room for.
  Widget _buildHover(List<String> more) => tags.isEmpty
      ? Text([session.title, ...more].join('\n'))
      : ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(session.title),
              const SizedBox(height: 5),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final tag in tags)
                    ThreadTagChip(tag: tag, maxLabelWidth: 160),
                ],
              ),
              const SizedBox(height: 4),
              Text(more.join('\n')),
            ],
          ),
        );

  Widget _buildTitle(Color foreground, bool hovered) {
    const strutStyle = StrutStyle(
      fontSize: 12.5,
      height: 1.4,
      forceStrutHeight: true,
    );
    final style = TextStyle(
      color: foreground,
      fontSize: 12.5,
      fontWeight: session.unread ? FontWeight.w600 : FontWeight.normal,
    );
    final name = projectName;
    if (name == null) {
      return HoverScrollText(
        session.title,
        style: style,
        strutStyle: strutStyle,
        hovered: hovered,
        initialPause: Duration.zero,
      );
    }
    final icon = projectIcon;
    return HoverScrollText.rich(
      TextSpan(
        children: [
          TextSpan(text: session.title),
          const TextSpan(text: '  '),
          if (icon != null) ...[
            WidgetSpan(alignment: PlaceholderAlignment.middle, child: icon),
            const TextSpan(text: ' '),
          ],
          TextSpan(
            text: name,
            style: TextStyle(
              color: selected ? foreground : AppColors.textFaint,
              fontSize: 11.5,
              fontWeight: FontWeight.normal,
            ),
          ),
        ],
      ),
      text: '${session.title}\u0000$name\u0000${icon != null ? 14 : 0}',
      placeholderDimensions: icon == null
          ? null
          : const [
              PlaceholderDimensions(
                size: Size.square(14),
                alignment: PlaceholderAlignment.middle,
              ),
            ],
      style: style,
      strutStyle: strutStyle,
      hovered: hovered,
      initialPause: Duration.zero,
    );
  }
}
