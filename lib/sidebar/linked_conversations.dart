part of 'sidebar.dart';

class _LinkedProject {
  _LinkedProject(this.host, this.info);

  final LinkedDesktop host;
  final ProjectInfo info;
  final List<_LinkedRow> rows = [];

  String get id => _linkedGroupId(host.id, info.id);
  String get label => '${info.name} · ${host.name}';
  DateTime? get activity =>
      info.lastActivity ?? rows.firstOrNull?.session.updatedAt;
}

class _LinkedRow {
  const _LinkedRow(this.project, this.session);

  final _LinkedProject project;
  final SessionSummary session;

  Key get key => ValueKey((project.host.id, session.id));
  ThreadStatus get status => _linkedStatus(session);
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
      final projects = {
        for (final info in snapshot.projects)
          info.id: _LinkedProject(host, info),
      };
      for (final session in snapshot.sessions) {
        if (projects[session.project] case final project?) {
          project.rows.add(_LinkedRow(project, session));
        }
      }
      result.addAll(projects.values);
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

  Widget _buildMergedLinkedRow(_LinkedRow row, {required bool showProject}) =>
      _LinkedSessionRow(
        session: row.session,
        selected: _isLinkedSelected(row),
        status: row.status,
        projectLabel: showProject ? row.project.label : null,
        menu: () => _linkedSessionMenu(
          context,
          widget.linkedDesktop!,
          row.project.host,
          row.session,
        ),
        onTap: () {
          widget.linkedDesktop!.openSessionOn(
            row.project.host.id,
            row.session.id,
          );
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

  String _groupId(ProjectInfo project) =>
      _linkedGroupId(widget.link.host!.id, project.id);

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

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final snapshot = widget.link.state;
    final newChat = widget.link.canCreateSession ? widget.onNewChat : null;
    final sessionsByProject = <String, List<SessionSummary>>{};
    // The host sends sessions in descending order of activity.
    for (final session in snapshot?.sessions ?? const <SessionSummary>[]) {
      (sessionsByProject[session.project] ??= []).add(session);
    }
    final projects = <(ProjectInfo, List<SessionSummary>)>[];
    for (final project in snapshot?.projects ?? const <ProjectInfo>[]) {
      final sessions =
          sessionsByProject[project.id] ?? const <SessionSummary>[];
      if (project.name.toLowerCase().contains(_query)) {
        projects.add((project, sessions));
      } else {
        final matches = sessions
            .where((s) => s.title.toLowerCase().contains(_query))
            .toList();
        if (matches.isNotEmpty) projects.add((project, matches));
      }
    }
    final groups = [
      for (final (project, sessions) in projects)
        if (sessions.isNotEmpty) _groupId(project),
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
                  for (final (project, sessions) in projects)
                    ..._projectRows(project, sessions, newChat),
                  const SliverToBoxAdapter(child: SizedBox(height: 12)),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Iterable<Widget> _projectRows(
    ProjectInfo project,
    List<SessionSummary> sessions,
    ValueChanged<ProjectInfo?>? newChat,
  ) sync* {
    final id = _groupId(project);
    final filtering = _query.isNotEmpty;
    final collapsed =
        sessions.isNotEmpty && !filtering && _workspace.isCollapsed(id);
    final selected = widget.link.session?.id;
    final statuses = <ThreadStatus, int>{};
    if (collapsed) {
      for (final session in sessions) {
        final status = _linkedStatus(session);
        if (status != ThreadStatus.idle) {
          statuses.update(status, (count) => count + 1, ifAbsent: () => 1);
        }
      }
    }
    yield SliverToBoxAdapter(
      key: ValueKey(id),
      child: _GroupHeader(
        label: project.name,
        projectPath: project.path,
        count: sessions.length,
        collapsed: collapsed,
        statuses: statuses,
        located: collapsed && sessions.any((session) => session.id == selected),
        pinned: project.pinned == true,
        light: sessions.isEmpty,
        onToggle: filtering || sessions.isEmpty
            ? null
            : () => _workspace.toggleCollapsed(id),
        onCreate: newChat == null ? null : () => newChat(project),
        icon: _linkedProjectIcon(project, _workspace),
      ),
    );
    if (collapsed || sessions.isEmpty) return;
    final expanded = _workspace.isExpanded(id);
    final recent = filtering || sessions.length <= _recentSessions
        ? sessions
        : [
            for (final (index, session) in sessions.indexed)
              if (index < _recentSessions ||
                  session.id == selected ||
                  session.pinned ||
                  session.status != LinkSessionStatus.idle)
                session,
          ];
    final shown = expanded ? sessions : recent;
    Widget sessionRows(int start, int end, String key) =>
        SliverFixedExtentList.builder(
          key: ValueKey(key),
          itemExtent: IdeListColors.rowHeight,
          itemCount: end - start,
          itemBuilder: (context, index) {
            final session = shown[start + index];
            return _LinkedSessionRow(
              key: ValueKey(session.id),
              session: session,
              selected: session.id == selected,
              status: _linkedStatus(session),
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
    final more = sessions.length - recent.length;
    final toggle =
        more > 0 ||
        (!filtering && expanded && sessions.length > _recentSessions);
    if (!toggle) {
      yield sessionRows(0, shown.length, '$id.sessions');
      return;
    }
    yield sessionRows(0, _recentSessions, '$id.sessions');
    yield SliverToBoxAdapter(
      key: ValueKey('$id.more'),
      child: _MoreRow(
        label: expanded
            ? context.l10n.sidebarShowLess
            : context.l10n.sidebarShowMore(more),
        onTap: () => _workspace.toggleExpanded(id),
      ),
    );
    if (shown.length > _recentSessions) {
      yield sessionRows(_recentSessions, shown.length, '$id.olderSessions');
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
    this.projectLabel,
    this.menu,
  });

  final SessionSummary session;
  final bool selected;
  final ThreadStatus status;
  final VoidCallback onTap;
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
      final foreground = selected
          ? IdeListColors.activeSelectionForeground
          : hovered
          ? IdeListColors.hoverForeground
          : IdeListColors.foreground;
      return Padding(
        padding: const EdgeInsets.only(left: 8, right: 6),
        child: GiveWayRow(
          children: [
            GiveWay(
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: SizedBox(
                  width: 14,
                  child: Center(
                    child: Semantics(
                      label: statusLabel,
                      child: StatusIndicator(status),
                    ),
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
