part of 'sidebar.dart';

// The conversations of the computers this one is linked to (see
// lib/link/desktop_link.dart), in the sidebar's list: among this one's
// where it lists everything (All), or alone, switched to one of them.

class _LinkedProject {
  _LinkedProject(this.host, this.info);

  final LinkedDesktop host;
  final ProjectInfo info;
  final List<_LinkedRow> rows = [];

  String get groupId => 'linkedDesktop:${host.id}:${info.id}';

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
      // Its last list stays while it is reconnected to.
      final state = link.host?.id == host.id
          ? link.state
          : link.stateOf(host.id);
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

  Widget _buildLinkedRow(_ListRow item) {
    final row = item.linked!;
    final group = item.group;
    final link = widget.linkedDesktop!;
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
    return _LinkedSessionRow(
      session: row.session,
      indicator: indicator,
      selected: !_onOwnPage && _isLinkedOpen(row),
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
      menu: () => _linkedSessionMenu(context, link, host, row.session),
      onTap: () {
        link.openSessionOn(host.id, row.session.id);
        widget.onOpened?.call();
      },
    );
  }

  /// The Search row over a linked computer's list: its projects and
  /// conversations filtered in place, by their names.
  Widget _buildLinkedSearch() {
    final l10n = context.l10n;
    if (_linkedSearch == null) {
      return _NavRow(
        icon: Codicons.search,
        label: l10n.sidebarSearch,
        onTap: () => _setLinkedSearch(''),
      );
    }
    const size = IdeListColors.rowHeight;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              _setLinkedSearch(null),
        },
        child: TextField(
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

/// A linked computer's conversation's row, laid out as [_ThreadRow] lays
/// out this computer's: nothing here tags, drags or multi-selects it.
class _LinkedSessionRow extends StatelessWidget {
  const _LinkedSessionRow({
    required this.session,
    required this.indicator,
    required this.selected,
    required this.onTap,
    required this.menu,
    required this.projectLabel,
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

  /// Its right click's menu (see [_linkedSessionMenu]); none when empty.
  final List<SidebarMenuItem> Function() menu;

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
      items: menu,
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
            if (menu().isNotEmpty) sidebarMenu.open(position);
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
          GiveWay.fill(
            minWidth: _ThreadRow._titleMinWidth,
            _RowHover(
              content: (context) => Text(
                [
                  session.title,
                  projectLabel,
                  ?indicator.label(l10n),
                  time,
                ].join('\n'),
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _buildTitle(foreground, hovered),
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
