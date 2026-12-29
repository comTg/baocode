part of 'sidebar.dart';

class _LinkedProject {
  _LinkedProject(this.host, this.info);

  final LinkedDesktop host;
  final ProjectInfo info;
  final List<_LinkedRow> rows = [];

  String get id => _linkedGroupId(host.id, info.id);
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
  ThreadStatus get status => _linkedStatus(session);

  Iterable<_LinkedRow> get withChildren sync* {
    yield this;
    yield* children;
  }

  bool keepBeforeMore(bool Function(_LinkedRow row) keep) =>
      withChildren.any(keep);

  /// Whether its [children] are folded under it (see
  /// [Workspace.linkedAsidesFolded]).
  bool foldedIn(Workspace workspace) =>
      children.isNotEmpty &&
      workspace.linkedAsidesFolded(project.host.id, session.id);

  String get childrenGroup =>
      Workspace.linkedAsidesGroup(project.host.id, session.id);

  /// The [children] listed under it.
  _Asides<_LinkedRow> childrenListed(
    Workspace workspace,
    bool Function(_LinkedRow row) open,
  ) => _asidesShown(
    children,
    folded: foldedIn(workspace),
    expanded: workspace.isExpanded(childrenGroup),
    open: open,
    statusOf: (child) => child.status,
  );

  /// What it needs, its folded children's too: the most pressing (see
  /// [ThreadStatus]'s order).
  ThreadStatus statusIn(Workspace workspace) {
    var status = this.status;
    if (foldedIn(workspace)) {
      for (final child in children) {
        if (child.status.index < status.index) status = child.status;
      }
    }
    return status;
  }

  /// Its row's fold toggle (see [_ThreadRow.asides]): none without children.
  ({int count, bool folded, VoidCallback onToggle})? asidesIn(
    Workspace workspace,
  ) => children.isEmpty
      ? null
      : (
          count: children.length,
          folded: foldedIn(workspace),
          onToggle: () =>
              workspace.toggleLinkedAsidesFolded(project.host.id, session.id),
        );
}

/// [host]'s [infos] with [sessions] under them, at most one level deep:
/// a session whose [SessionSummary.parentId] names another listed session of
/// the same host follows it (across projects too), the last active first.
/// Orphans, self-references and cycles stay top-level.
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

String _linkedGroupId(String host, String project) =>
    'linkedDesktop:$host:$project';

int _newerLinkedFirst(_LinkedRow a, _LinkedRow b) =>
    b.session.updatedAt.compareTo(a.session.updatedAt);

int _linkedSidebarOrder(_LinkedRow a, _LinkedRow b) =>
    switch ((a.session.sidebarOrder, b.session.sidebarOrder)) {
      (final a?, final b?) => a.compareTo(b),
      (null, final int _) => -1,
      (final int _, null) => 1,
      _ => _newerLinkedFirst(a, b),
    };

extension _MergedLinkedConversations on _SidebarState {
  List<_LinkedProject> _linkedProjects() {
    final link = widget.linkedDesktop;
    if (!_workspace.sidebarAllSelected ||
        link == null ||
        link.filteredHost != null) {
      return const [];
    }
    final result = <_LinkedProject>[];
    for (final host in link.hosts) {
      final snapshot = link.stateOf(host.id);
      if (snapshot == null) continue;
      result.addAll(
        _groupLinkedSessions(host, snapshot.projects, snapshot.sessions),
      );
    }
    return result;
  }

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

  bool _isPinnedProject(_Group group) => switch (group.project) {
    final project? => _workspace.isPinnedProject(project),
    null => group.linkedProject?.info.pinned == true,
  };

  List<_Group> _mergeProjectGroups(
    List<_Group> local,
    List<_LinkedProject> linked,
  ) {
    if (linked.isEmpty) return local;
    final remote = [
      for (final project in linked)
        _Group(
          project.id,
          project.label,
          const [],
          linkedProject: project,
          linkedSessions: [
            for (final row in project.rows)
              if (!row.session.pinned) row,
          ]..sort(_linkedSidebarOrder),
        ),
    ];
    // Keep each machine's pin and manual order. Remote projects can't be
    // dragged into the local manual order, so show them before that order.
    final pinned = [
      ...local.where(_isPinnedProject),
      ...remote.where(_isPinnedProject),
    ];
    final localRest = local.where((group) => !_isPinnedProject(group));
    final remoteRest = remote.where((group) => !_isPinnedProject(group));
    if (_workspace.projectSort == ProjectSort.manual) {
      return [...pinned, ...remoteRest, ...localRest];
    }
    final rest = [...localRest, ...remoteRest];
    final activity = _workspace.sidebarProjectActivity();
    final ranked =
        [
          for (final (index, group) in rest.indexed)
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
    return [...pinned, for (final entry in ranked) entry.group];
  }

  bool _isLinkedSelected(_LinkedRow row) {
    final link = widget.linkedDesktop;
    return link?.host?.id == row.project.host.id &&
        link?.session?.id == row.session.id;
  }

  Widget _buildMergedLinkedRow(
    _LinkedRow row, {
    required bool showProject,
    required bool aside,
  }) => _LinkedSessionRow(
    session: row.session,
    aside: aside,
    selected: _isLinkedSelected(row),
    status: row.statusIn(_workspace),
    asides: aside ? null : row.asidesIn(_workspace),
    projectLabel: showProject ? row.project.label : null,
    menu: () => _linkedSessionMenu(
      context,
      widget.linkedDesktop!,
      row.project.host,
      row.session,
    ),
    onTap: () {
      widget.linkedDesktop!.openSessionOn(row.project.host.id, row.session.id);
      widget.onOpened?.call();
    },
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
}

Widget _linkedProjectIcon(ProjectInfo project, Workspace workspace) {
  final icon = ProjectIcon.fromJson(project.icon);
  return SizedBox.square(
    dimension: 24,
    child: Center(
      child: ProjectIconView(
        icon: icon is LibraryIcon ? null : icon,
        library: workspace.icons,
        size: 22,
        color: AppColors.textMuted,
      ),
    ),
  );
}

/// What can be done to [host]'s conversation [session] from here, as its
/// row's menu has it there: none where the host takes none of it.
List<SidebarMenuItem> _linkedSessionMenu(
  BuildContext context,
  DesktopLink link,
  LinkedDesktop host,
  SessionSummary session,
) {
  if (!link.supportsSessionActionsOn(host.id)) return const [];
  final l10n = context.l10n;
  Future<void> run(Future<void> Function() action) async {
    try {
      await action();
    } on Object {
      if (!context.mounted) return;
      await showIdeDialog(
        context,
        message: l10n.desktopLinkSessionActionError(host.name),
        buttons: const [],
        cancel: l10n.commonOk,
        type: IdeDialogType.error,
      );
    }
  }

  Future<void> rename() async {
    final result = await showIdeInputDialog(
      context,
      message: l10n.commonRename,
      buttons: [l10n.commonRename],
      inputs: [IdeDialogInput(value: session.title)],
      type: IdeDialogType.question,
    );
    final title = result?.button == 0 ? result!.values.first.trim() : '';
    if (title.isEmpty || title == session.title) return;
    await run(() => link.renameSession(host.id, session.id, title));
  }

  Future<void> delete() async {
    final choice = await showIdeDialog(
      context,
      message: l10n.desktopLinkDeletePrompt(session.title, host.name),
      detail: l10n.desktopLinkDeleteDetail,
      buttons: [l10n.commonDelete],
    );
    if (choice != 0) return;
    await run(() => link.deleteSession(host.id, session.id));
  }

  return [
    SidebarMenuItem(
      l10n.commonRename,
      icon: Icons.edit_outlined,
      onSelected: () => unawaited(rename()),
    ),
    SidebarMenuItem(
      session.pinned ? l10n.sidebarUnpin : l10n.sidebarPin,
      icon: session.pinned ? Icons.push_pin : Icons.push_pin_outlined,
      onSelected: () => unawaited(
        run(() => link.pinSession(host.id, session.id, !session.pinned)),
      ),
    ),
    SidebarMenuItem(
      l10n.sidebarArchive,
      icon: Icons.inventory_2_outlined,
      onSelected: () =>
          unawaited(run(() => link.archiveSession(host.id, session.id))),
    ),
    SidebarMenuItem(
      l10n.commonDelete,
      icon: Icons.delete_outline_rounded,
      destructive: true,
      onSelected: () => unawaited(delete()),
    ),
  ];
}

ThreadStatus _linkedStatus(SessionSummary session) => switch (session.status) {
  LinkSessionStatus.running => ThreadStatus.running,
  LinkSessionStatus.needsInput => ThreadStatus.needsInput,
  LinkSessionStatus.idle =>
    session.unread ? ThreadStatus.unread : ThreadStatus.idle,
};

class _LinkedConversations extends StatefulWidget {
  const _LinkedConversations({
    super.key,
    required this.link,
    required this.workspace,
    required this.hostSwitcher,
    this.onNewChat,
    this.onOpened,
  });

  final DesktopLink link;
  final Workspace workspace;
  final Widget hostSwitcher;
  final ValueChanged<ProjectInfo?>? onNewChat;
  final VoidCallback? onOpened;

  @override
  State<_LinkedConversations> createState() => _LinkedConversationsState();
}

class _LinkedConversationsState extends State<_LinkedConversations> {
  final _scroll = SmoothScrollController();
  bool _searching = false;
  String _query = '';

  Workspace get _workspace => widget.workspace;

  void _closeSearch() => setState(() {
    _searching = false;
    _query = '';
  });

  void _filter(String text) {
    final query = text.trim().toLowerCase();
    if (query == _query) return;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _query = query);
  }

  // Its groups and their conversations fold in the workspace.
  void _workspaceChanged() => setState(() {});

  @override
  void initState() {
    super.initState();
    widget.workspace.addListener(_workspaceChanged);
  }

  @override
  void didUpdateWidget(_LinkedConversations old) {
    super.didUpdateWidget(old);
    if (!identical(old.workspace, widget.workspace)) {
      old.workspace.removeListener(_workspaceChanged);
      widget.workspace.addListener(_workspaceChanged);
    }
  }

  @override
  void dispose() {
    widget.workspace.removeListener(_workspaceChanged);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final snapshot = widget.link.state;
    final newChat = widget.link.canCreateSession ? widget.onNewChat : null;
    final infos = snapshot?.projects ?? const <ProjectInfo>[];
    final projectsById = {for (final project in infos) project.id: project};
    // Filter first, then nest: a matching child whose parent was filtered out
    // stays top-level, and one that does not match is not brought back.
    final filtered = <SessionSummary>[];
    for (final session in snapshot?.sessions ?? const <SessionSummary>[]) {
      final project = projectsById[session.project];
      if (project == null) continue;
      if (project.name.toLowerCase().contains(_query) ||
          session.title.toLowerCase().contains(_query)) {
        filtered.add(session);
      }
    }
    final grouped = snapshot == null
        ? const <_LinkedProject>[]
        : _groupLinkedSessions(widget.link.host!, infos, filtered);
    final projects = [
      for (final project in grouped)
        if (project.rows.isNotEmpty ||
            project.info.name.toLowerCase().contains(_query))
          project,
    ];
    final groups = [
      for (final project in projects)
        if (project.rows.isNotEmpty) project.id,
    ];
    final expand = groups.every(_workspace.isCollapsed);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, AppMetrics.contentInset, 8, 6),
          child: _NewAgentButton(
            onTap: newChat == null ? null : () => newChat(null),
          ),
        ),
        if (_searching)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): _closeSearch,
              },
              child: TextField(
                autofocus: true,
                style: const TextStyle(fontSize: 12.5),
                onChanged: _filter,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: l10n.sidebarSearch,
                  prefixIcon: const Icon(Codicons.search, size: 14),
                  suffixIcon: SidebarIconButton(
                    icon: Codicons.close,
                    tooltip: l10n.sidePanelCloseSearch,
                    onTap: _closeSearch,
                  ),
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
          )
        else
          _NavRow(
            icon: Codicons.search,
            label: l10n.sidebarSearch,
            onTap: () => setState(() => _searching = true),
          ),
        const SizedBox(height: 4),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 2),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: widget.hostSwitcher,
                ),
              ),
              if (_query.isEmpty && groups.length > 1)
                _CollapseGroupsButton(
                  expand: expand,
                  onTap: () => _workspace.setCollapsed(groups, !expand),
                ),
            ],
          ),
        ),
        if (snapshot != null && projects.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              _query.isEmpty
                  ? l10n.sidebarNoProjectsOn(widget.link.host!.name)
                  : l10n.findNoResults,
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textFaint, fontSize: 12),
            ),
          ),
        if (projects.isNotEmpty)
          Expanded(
            child: ScrollEdgeFade(
              child: CustomScrollView(
                controller: _scroll,
                slivers: [
                  for (final project in projects)
                    ..._projectRows(project, newChat),
                  const SliverToBoxAdapter(child: SizedBox(height: 12)),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Iterable<Widget> _projectRows(
    _LinkedProject project,
    ValueChanged<ProjectInfo?>? newChat,
  ) sync* {
    final id = project.id;
    final info = project.info;
    final roots = project.rows;
    final filtering = _query.isNotEmpty;
    final collapsed =
        roots.isNotEmpty && !filtering && _workspace.isCollapsed(id);
    final selected = widget.link.session?.id;
    final statuses = <ThreadStatus, int>{};
    if (collapsed) {
      for (final row in roots) {
        for (final one in row.withChildren) {
          if (one.status != ThreadStatus.idle) {
            statuses.update(
              one.status,
              (count) => count + 1,
              ifAbsent: () => 1,
            );
          }
        }
      }
    }
    yield SliverToBoxAdapter(
      key: ValueKey(id),
      child: _GroupHeader(
        label: info.name,
        projectPath: info.path,
        count: roots.length,
        collapsed: collapsed,
        statuses: statuses,
        located:
            collapsed &&
            roots.any(
              (row) =>
                  row.withChildren.any((one) => one.session.id == selected),
            ),
        pinned: info.pinned == true,
        light: roots.isEmpty,
        onToggle: filtering || roots.isEmpty
            ? null
            : () => _workspace.toggleCollapsed(id),
        onCreate: newChat == null ? null : () => newChat(info),
        icon: _linkedProjectIcon(info, _workspace),
      ),
    );
    if (collapsed || roots.isEmpty) return;
    final expanded = _workspace.isExpanded(id);
    final recent = filtering || roots.length <= _recentSessions
        ? roots
        : [
            for (final (index, row) in roots.indexed)
              if (index < _recentSessions ||
                  row.keepBeforeMore(
                    (one) =>
                        one.session.id == selected ||
                        one.session.pinned ||
                        one.session.status != LinkSessionStatus.idle,
                  ))
                row,
          ];
    final shown = expanded ? roots : recent;
    // Each conversation, [more] null; and the toggle of [row]'s children,
    // [more] how many it shows, 0 to show fewer again.
    Iterable<({_LinkedRow row, bool aside, int? more})> entries(
      Iterable<_LinkedRow> roots,
    ) sync* {
      for (final root in roots) {
        yield (row: root, aside: false, more: null);
        // Searching, every match is listed, folded or not.
        final (:head, :more, :tail) = filtering
            ? (head: root.children, more: null, tail: const <_LinkedRow>[])
            : root.childrenListed(
                _workspace,
                (child) => child.session.id == selected,
              );
        for (final child in head) {
          yield (row: child, aside: true, more: null);
        }
        if (more != null) yield (row: root, aside: true, more: more);
        for (final child in tail) {
          yield (row: child, aside: true, more: null);
        }
      }
    }

    Widget sessionRows(
      List<({_LinkedRow row, bool aside, int? more})> rows,
      String key,
    ) => SliverVariedExtentList.builder(
      key: ValueKey(key),
      itemExtentBuilder: (index, _) => index >= rows.length
          ? null
          : rows[index].more == null
          ? IdeListColors.rowHeight
          : _moreRowHeight,
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final (:row, :aside, :more) = rows[index];
        if (more != null) {
          return _MoreRow(
            key: ValueKey(row.childrenGroup),
            count: more,
            aside: true,
            onTap: () => _workspace.toggleExpanded(row.childrenGroup),
          );
        }
        final session = row.session;
        return _LinkedSessionRow(
          key: ValueKey(session.id),
          session: session,
          aside: aside,
          selected: session.id == selected,
          status: filtering ? row.status : row.statusIn(_workspace),
          asides: aside || filtering ? null : row.asidesIn(_workspace),
          menu: () => _linkedSessionMenu(
            context,
            widget.link,
            widget.link.host!,
            session,
          ),
          onTap: () {
            widget.link.openSession(session.id);
            widget.onOpened?.call();
          },
        );
      },
    );
    final more = roots.length - recent.length;
    final toggle =
        more > 0 || (!filtering && expanded && roots.length > _recentSessions);
    if (!toggle) {
      yield sessionRows([...entries(shown)], '$id.sessions');
      return;
    }
    final headCount = math.min(_recentSessions, shown.length);
    yield sessionRows([...entries(shown.take(headCount))], '$id.sessions');
    yield SliverToBoxAdapter(
      key: ValueKey('$id.more'),
      child: _MoreRow(
        count: expanded ? 0 : more,
        onTap: () => _workspace.toggleExpanded(id),
      ),
    );
    final older = [...entries(shown.skip(headCount))];
    if (older.isNotEmpty) {
      yield sessionRows(older, '$id.olderSessions');
    }
  }
}

class _LinkedSessionRow extends StatelessWidget {
  const _LinkedSessionRow({
    super.key,
    required this.session,
    required this.selected,
    required this.status,
    required this.onTap,
    this.aside = false,
    this.asides,
    this.projectLabel,
    this.menu,
  });

  final SessionSummary session;
  final bool selected;
  final ThreadStatus status;
  final VoidCallback onTap;
  final bool aside;

  /// Given, it has [count] conversations listed under it: folded or
  /// unfolded as a conversation of this computer's (see [_ThreadRow.asides]).
  final ({int count, bool folded, VoidCallback onToggle})? asides;
  final String? projectLabel;

  /// Its right click's menu (see [_linkedSessionMenu]); none when empty.
  final List<SidebarMenuItem> Function()? menu;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final time = relativeTime(session.updatedAt, DateTime.now(), l10n);
    final statusLabel = switch (status) {
      ThreadStatus.needsInput => l10n.sidebarNeedsInput,
      ThreadStatus.running => l10n.sidebarRunning,
      ThreadStatus.unread => l10n.sidebarUnread,
      ThreadStatus.idle => null,
    };
    return Semantics(
      button: true,
      selected: selected,
      child: SidebarMenu(
        items: menu ?? () => const [],
        placement: (side: FloatingSide.bottom, align: FloatingAlign.end),
        builder: (context, sidebarMenu) =>
            _row(context, l10n, time, statusLabel, sidebarMenu),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    AppLocalizations l10n,
    String time,
    String? statusLabel,
    SidebarMenuState sidebarMenu,
  ) => IdeListRow(
    selected: selected,
    keepSelectionActive: true,
    onTap: onTap,
    onContextMenu: menu == null
        ? null
        : (position) {
            if (menu!().isNotEmpty) sidebarMenu.open(position);
          },
    builder: (context, hovered) {
      final active = hovered || sidebarMenu.isOpen;
      final foreground = selected
          ? IdeListColors.activeSelectionForeground
          : hovered
          ? IdeListColors.hoverForeground
          : IdeListColors.foreground;
      return Padding(
        padding: EdgeInsets.only(left: aside ? 8 + _asideIndent : 8, right: 6),
        child: GiveWayRow(
          children: [
            GiveWay(
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: SizedBox(
                  width: 14,
                  child: Center(
                    child: switch (asides) {
                      final asides? when active => _AsidesArrow(
                        folded: asides.folded,
                        tooltip: asides.folded
                            ? l10n.sidebarUnfoldAsides(asides.count)
                            : l10n.sidebarFoldAsides,
                        onTap: asides.onToggle,
                      ),
                      _ => Semantics(
                        label: statusLabel,
                        child: StatusIndicator(status),
                      ),
                    },
                  ),
                ),
              ),
            ),
            GiveWay.fill(
              minWidth: _ThreadRow._titleMinWidth,
              _RowHover(
                content: (context) => Text(
                  [session.title, ?projectLabel, ?statusLabel, time].join('\n'),
                ),
                child: Text(
                  session.title,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: foreground,
                    fontSize: 12.5,
                    fontWeight: session.unread
                        ? FontWeight.w600
                        : FontWeight.normal,
                  ),
                ),
              ),
            ),
            // The last to give way: what is not listed under it.
            if (asides case (:final count, folded: true, :final onToggle))
              GiveWay(
                priority: 4,
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: IdeHover(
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
            if (projectLabel case final label?)
              GiveWay(
                priority: 2,
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppColors.textFaint, fontSize: 11),
                  ),
                ),
              ),
            if (SidebarTimes.shown.value && status != ThreadStatus.needsInput)
              GiveWay(
                priority: 1,
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(
                    time,
                    maxLines: 1,
                    style: TextStyle(color: AppColors.textFaint, fontSize: 11),
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );
}
