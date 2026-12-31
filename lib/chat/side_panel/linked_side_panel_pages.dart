part of 'side_panel_view.dart';

/// The tabs, quick entries and keyboard shortcuts must agree, including
/// when the paired computer only offers file browsing.
List<SidePanelSection> linkedPanelSections(
  LinkedSessionTools? tools,
  DesktopSession session,
) => [
  SidePanelSection.files,
  if (tools?.gitChanges == true) SidePanelSection.changes,
  if (tools?.taskOutput == true) SidePanelSection.terminal,
  if (tools?.sessionUsage == true) SidePanelSection.usage,
  // As [isOrchestratorSectionOffered] here; only a host that shows its
  // boards says there is one.
  if (session.hasOrchestratorBoard) SidePanelSection.orchestrator,
];

class LinkedSidePanelRail extends StatefulWidget {
  const LinkedSidePanelRail({
    super.key,
    required this.session,
    required this.tools,
    required this.onSelect,
  });

  final DesktopSession session;
  final LinkedSessionTools? tools;
  final ValueChanged<SidePanelSection> onSelect;

  @override
  State<LinkedSidePanelRail> createState() => _LinkedSidePanelRailState();
}

class _LinkedSidePanelRailState extends State<LinkedSidePanelRail> {
  Future<int>? _count;
  String? _branch;
  bool _running = false;
  int _commands = 0;
  int _pendingFiles = 0;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    _update(refresh: true);
  }

  @override
  void didUpdateWidget(LinkedSidePanelRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      oldWidget.session.removeListener(_changed);
      widget.session.addListener(_changed);
    }
    _update(
      refresh:
          oldWidget.tools != widget.tools ||
          oldWidget.session != widget.session,
    );
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final previous = _count;
    final commands = _commands;
    _update();
    if (_count != previous || _commands != commands) setState(() {});
  }

  // Never run git for each streaming delta. Refresh on opening the rail,
  // switching branches, or when a turn or background command ends.
  void _update({bool refresh = false}) {
    final session = widget.session;
    final tools = widget.tools;
    final commands = session.commandTasks
        .where((t) => t.status == 'running')
        .length;
    if (!session.ready || tools == null || !tools.gitChanges) {
      _count = null;
    } else if (refresh ||
        _count == null ||
        _branch != session.branch ||
        (_running && !session.isStreaming) ||
        session.changes.length < _pendingFiles ||
        commands < _commands) {
      // A failed badge request must not interrupt chat, even if the rail
      // goes away before the next build. The changes page can retry.
      _count = tools.changeCount().catchError((Object _) => 0);
    }
    _commands = commands;
    _pendingFiles = session.changes.length;
    _running = session.isStreaming;
    _branch = session.branch;
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
    key: ObjectKey(widget.tools),
    future: _count,
    // The members at work, told apart from the conversation.
    builder: (context, snapshot) => ListenableBuilder(
      listenable: widget.session.orchestratorBoard,
      builder: (context, _) => _SectionRail(
        sections: linkedPanelSections(widget.tools, widget.session),
        onSelect: widget.onSelect,
        terminalLabel: context.l10n.desktopLinkTaskOutput,
        count: (section) => switch (section) {
          SidePanelSection.changes => snapshot.data ?? 0,
          SidePanelSection.terminal => _commands,
          SidePanelSection.orchestrator =>
            widget.session.orchestratorBoard.snapshot.stoppableRunningCount,
          _ => 0,
        },
      ),
    ),
  );
}

class _LinkedChangesPage extends StatefulWidget {
  const _LinkedChangesPage({
    super.key,
    required this.panel,
    required this.tools,
    required this.running,
    required this.branch,
  });

  final AgentSidePanel panel;
  final LinkedSessionTools tools;
  final bool running;
  final String? branch;

  @override
  State<_LinkedChangesPage> createState() => _LinkedChangesPageState();
}

class _LinkedChangesPageState extends State<_LinkedChangesPage> {
  late Future<List<LinkedGitRepository>> _status = widget.tools.status();
  ({String repository, LinkedGitChange change})? _selected;

  void _refresh({bool keepSelection = true}) {
    _status = widget.tools.status();
    if (!keepSelection) _selected = null;
  }

  @override
  void didUpdateWidget(_LinkedChangesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.branch != widget.branch) {
      _refresh(keepSelection: false);
    } else if (oldWidget.running && !widget.running) {
      _refresh();
    }
  }

  bool _isSelected(LinkedGitRepository repo, LinkedGitChange change) =>
      _selected?.repository == repo.id &&
      _selected?.change.path == change.path &&
      _selected?.change.group == change.group;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _status,
    builder: (context, snapshot) {
      final l10n = context.l10n;
      final repositories = snapshot.data ?? const <LinkedGitRepository>[];
      final selected =
          repositories.any(
            (repo) => repo.changes.any((change) => _isSelected(repo, change)),
          )
          ? _selected?.change
          : null;
      final String? message =
          snapshot.connectionState == ConnectionState.waiting
          ? null
          : snapshot.hasError
          ? l10n.desktopLinkGitStatusError
          : repositories.isEmpty
          ? l10n.branchBarNotRepository
          : null;
      return _Page(
        panel: widget.panel,
        list: ListView(
          children: [
            for (final repo in repositories) ...[
              IdeViewTitle(
                [repo.label, ?repo.branch].join(' · '),
                border: AgentSidePanelView._titleBorder,
              ),
              for (final group in LinkedGitGroup.values)
                if (repo.changes
                        .where((change) => change.group == group)
                        .toList()
                    case final changes when changes.isNotEmpty) ...[
                  _LinkedSectionNote(switch (group) {
                    LinkedGitGroup.conflict => l10n.scmGroupMerge,
                    LinkedGitGroup.staged => l10n.scmGroupStaged,
                    LinkedGitGroup.unstaged => l10n.scmChanges,
                    LinkedGitGroup.untracked => l10n.desktopLinkGitUntracked,
                  }),
                  for (final change in changes)
                    _LinkedSideRow(
                      icon: FileIcon(change.path, size: 16),
                      label: change.path,
                      tooltip: change.oldPath == null
                          ? change.path
                          : '${change.oldPath} → ${change.path}',
                      trailing: change.status,
                      selected: _isSelected(repo, change),
                      onTap: () => setState(() {
                        _selected = (repository: repo.id, change: change);
                      }),
                    ),
                ],
              if (repo.changes.isEmpty && !repo.truncated)
                _LinkedSectionNote(l10n.desktopLinkGitClean),
              if (repo.truncated)
                _LinkedSectionNote(l10n.desktopLinkGitTruncated),
            ],
          ],
        ),
        tabs: _LinkedPaneTitle(
          selected?.path ?? l10n.sidePanelChanges,
          panel: widget.panel,
          onRefresh: snapshot.connectionState == ConnectionState.waiting
              ? null
              : () => setState(_refresh),
        ),
        body: snapshot.connectionState == ConnectionState.waiting
            ? const _LinkedPageLoading()
            : message != null
            ? _EmptySection(message)
            : selected != null
            ? _LinkedChangePreview(
                key: ValueKey((
                  _status,
                  _selected?.repository,
                  selected.path,
                  selected.group,
                )),
                tools: widget.tools,
                repository: _selected!.repository,
                change: selected,
                panel: widget.panel,
              )
            : _EmptySection(
                repositories.any((repo) => repo.changes.isNotEmpty)
                    ? l10n.desktopLinkGitSelectChange
                    : repositories.any((repo) => repo.truncated)
                    ? l10n.desktopLinkGitTruncated
                    : l10n.desktopLinkGitClean,
              ),
      );
    },
  );
}

class _LinkedChangePreview extends StatefulWidget {
  const _LinkedChangePreview({
    super.key,
    required this.tools,
    required this.repository,
    required this.change,
    required this.panel,
  });

  final LinkedSessionTools tools;
  final String repository;
  final LinkedGitChange change;
  final AgentSidePanel panel;

  @override
  State<_LinkedChangePreview> createState() => _LinkedChangePreviewState();
}

class _LinkedChangePreviewState extends State<_LinkedChangePreview> {
  late final _diff = widget.tools.diff(widget.repository, widget.change);

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _diff,
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const _LinkedPageLoading();
      }
      final l10n = context.l10n;
      return switch (snapshot.data) {
        LinkedGitText(:final original, :final modified) => IdeCodeDiff(
          path: widget.change.path,
          original: original,
          modified: modified,
          highlights: widget.panel.highlights,
        ),
        LinkedGitUnavailable.binary => _EmptySection(
          l10n.desktopLinkFilePreviewBinary,
        ),
        LinkedGitUnavailable.tooLarge => _EmptySection(
          l10n.desktopLinkFilePreviewTooLarge,
        ),
        null => _EmptySection(l10n.desktopLinkGitDiffError),
      };
    },
  );
}

class _LinkedTasksPage extends StatelessWidget {
  const _LinkedTasksPage({
    super.key,
    required this.panel,
    required this.conversation,
    required this.tools,
    required this.tasks,
    required this.selected,
  });

  final AgentSidePanel panel;
  final Object conversation;
  final LinkedSessionTools tools;
  final List<LinkTask> tasks;
  final Object? selected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final listed = [...tasks]
      ..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    final task =
        listed.where((task) => task.id == selected).firstOrNull ??
        listed.firstOrNull;
    String label(LinkTask task) => task.description.isEmpty
        ? task.command ?? l10n.desktopLinkTaskOutput
        : task.description;
    return _Page(
      panel: panel,
      list: ListView(
        children: [
          IdeViewTitle(
            l10n.desktopLinkTaskOutput,
            border: AgentSidePanelView._titleBorder,
          ),
          for (final row in listed)
            _LinkedSideRow(
              icon: AppIcon(switch (row.status) {
                'running' => Codicons.clock,
                'succeeded' => Codicons.check,
                'failed' => Codicons.error,
                _ => Codicons.terminal,
              }, size: 14),
              label: label(row),
              tooltip: row.command ?? label(row),
              selected: row.id == task?.id,
              onTap: () => panel.openTerminal(conversation, row.id),
            ),
        ],
      ),
      tabs: _LinkedPaneTitle(
        task == null ? l10n.desktopLinkTaskOutput : label(task),
        panel: panel,
      ),
      body: task == null
          ? _EmptySection(l10n.sidePanelNoTerminals)
          : _LinkedTaskLog(
              key: ValueKey((tools, task.id)),
              tools: tools,
              task: task,
            ),
    );
  }
}

/// Pulls only the selected command's bounded log tail, only while visible.
/// A log is text, not a terminal: output can't issue local terminal actions.
class _LinkedTaskLog extends StatefulWidget {
  const _LinkedTaskLog({super.key, required this.tools, required this.task});

  final LinkedSessionTools tools;
  final LinkTask task;

  @override
  State<_LinkedTaskLog> createState() => _LinkedTaskLogState();
}

class _LinkedTaskLogState extends State<_LinkedTaskLog> {
  final _scroll = ScrollController();
  Timer? _next;
  LinkedTaskOutput? _output;
  bool _failed = false;
  bool _reading = false;
  bool _again = false;

  bool get _running => widget.task.status == 'running';

  @override
  void initState() {
    super.initState();
    if (widget.task.output) unawaited(_read());
  }

  @override
  void didUpdateWidget(_LinkedTaskLog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.task.output &&
        (!oldWidget.task.output ||
            oldWidget.task.status != widget.task.status)) {
      // Fetch the end once more when a task finishes, even mid-poll.
      unawaited(_read());
    }
  }

  Future<void> _read() async {
    _next?.cancel();
    if (_reading) {
      _again = true;
      return;
    }
    _reading = true;
    try {
      final result = await widget.tools.output(
        widget.task.id,
        have: _output?.revision,
      );
      if (mounted && (result != null || _failed)) {
        final atEnd = !_scroll.hasClients || _scroll.position.extentAfter < 24;
        setState(() {
          _output = result ?? _output;
          _failed = false;
        });
        if (atEnd) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _scroll.hasClients) {
              _scroll.jumpTo(_scroll.position.maxScrollExtent);
            }
          });
        }
      }
    } catch (_) {
      if (mounted && !_failed) setState(() => _failed = true);
    } finally {
      _reading = false;
      if (mounted && _again) {
        _again = false;
        unawaited(_read());
      } else if (mounted && _running && widget.task.output) {
        _next = Timer(const Duration(seconds: 1), () {
          // How long it has run, whether or not it printed more.
          setState(() {});
          unawaited(_read());
        });
      }
    }
  }

  @override
  void dispose() {
    _next?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final task = widget.task;
    final l10n = context.l10n;
    final output = _output?.text;
    final text = output?.isNotEmpty == true ? output! : task.summary ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _LinkedSectionNote(switch (task.status) {
          'running' => l10n.stripRunningElapsed(
            AgentStep.formatDuration(switch (DateTime.now().difference(
              task.startedAt,
            )) {
              final elapsed when !elapsed.isNegative => elapsed,
              _ => Duration.zero,
            }, l10n: l10n),
          ),
          'succeeded' => l10n.sidePanelTaskCompleted,
          'failed' => l10n.sidePanelTaskFailed,
          _ => task.status,
        }),
        if (_failed)
          Row(
            children: [
              Expanded(
                child: _LinkedSectionNote(l10n.sidePanelOutputUnavailable),
              ),
              IdeActionButton(
                icon: Codicons.refresh,
                tooltip: l10n.commonRefresh,
                onPressed: () => unawaited(_read()),
              ),
            ],
          ),
        if (_output?.truncated == true)
          _LinkedSectionNote(l10n.desktopLinkTaskOutputTruncated),
        Expanded(
          child: SingleChildScrollView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: SelectableText(
              [
                if (task.command case final command?) '\$ $command',
                if (text.isNotEmpty)
                  text
                else if (!_failed)
                  _running || (_output == null && task.output)
                      ? l10n.sidePanelWaitingOutput
                      : l10n.sidePanelOutputUnavailable,
              ].map(removeAnsiEscapeCodes).join('\n'),
              style: TextStyle(fontFamily: AppFonts.mono, fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }
}

class _LinkedPaneTitle extends StatelessWidget {
  const _LinkedPaneTitle(this.title, {required this.panel, this.onRefresh});

  final String title;
  final AgentSidePanel panel;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) => IdeViewTitle(
    title,
    border: AgentSidePanelView._titleBorder,
    actions: [
      if (onRefresh case final refresh?)
        IdePaneAction(
          icon: Codicons.refresh,
          tooltip: context.l10n.commonRefresh,
          onPressed: refresh,
        ),
      IdePaneAction(
        icon: panel.listShown
            ? Codicons.layoutSidebarLeft
            : Codicons.layoutSidebarLeftOff,
        tooltip: panel.listShown
            ? context.l10n.sidePanelHideList
            : context.l10n.sidePanelShowList,
        onPressed: panel.toggleList,
      ),
    ],
  );
}

class _LinkedSideRow extends StatelessWidget {
  const _LinkedSideRow({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.selected,
    required this.onTap,
    this.trailing,
  });

  final Widget icon;
  final String label;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;
  final String? trailing;

  @override
  Widget build(BuildContext context) => IdeListRow(
    selected: selected,
    tooltip: tooltip,
    onTap: onTap,
    builder: (context, _) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          icon,
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
          if (trailing case final trailing?) ...[
            const SizedBox(width: 6),
            Text(
              trailing,
              style: TextStyle(fontSize: 11, color: AppColors.textMuted),
            ),
          ],
        ],
      ),
    ),
  );
}

class _LinkedSectionNote extends StatelessWidget {
  const _LinkedSectionNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
    child: Text(
      text,
      style: TextStyle(fontSize: 12, color: AppColors.textMuted),
    ),
  );
}

class _LinkedPageLoading extends StatelessWidget {
  const _LinkedPageLoading();

  @override
  Widget build(BuildContext context) => const Center(
    child: SizedBox.square(
      dimension: 18,
      child: CircularProgressIndicator(strokeWidth: 2),
    ),
  );
}
