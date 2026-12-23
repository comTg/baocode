import 'dart:async';

import 'package:flutter/material.dart';

import '../base/smooth_scroll.dart';
import '../chat/chat_session.dart';
import '../chat/composer/composer_picker.dart';
import '../chat/composer/kernel_option_text.dart';
import '../chat/composer/session_model_picker.dart';
import '../chat/panels/limit_reset_panel.dart' show resetTime;
import '../chat/widgets/hover_builder.dart';
import '../ide/ide_button.dart';
import '../ide/ide_dialog.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_menu.dart';
import '../ide/ide_spinning.dart';
import '../kernel/agent_kernel.dart';
import '../kernel/kernel_types.dart';
import '../l10n/l10n.dart';
import '../settings/pages/settings_dropdown.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/workbench_theme.dart' show themeColors;
import '../workspace/agent_worktree.dart';
import '../workspace/workspace.dart';
import 'schedule_text.dart';
import 'scheduled_task.dart';
import 'task_scheduler.dart';
import 'task_setup.dart';
import 'task_time.dart';
import 'tasks_folder.dart';

/// A task to change, or a new one ([task] null): what it asks, on what,
/// when and where, laid out as a message is; under it, its last runs.
class TaskEditor extends StatefulWidget {
  const TaskEditor({
    super.key,
    required this.task,
    required this.scheduler,
    required this.workspace,
    required this.onDone,
    required this.onOpenAgent,
    this.project,
  });

  final ScheduledTask? task;
  final TaskScheduler scheduler;
  final Workspace workspace;
  final VoidCallback onDone;
  final ValueChanged<AgentThread> onOpenAgent;

  /// Where a new one works at first.
  final Project? project;

  /// Whether a project's runs can have worktrees; replaceable under test.
  @visibleForTesting
  static Future<bool> Function(Workspace workspace, Project project)
  canWorktree = canHaveAgentWorktree;

  @override
  State<TaskEditor> createState() => _TaskEditorState();
}

class _TaskEditorState extends State<TaskEditor> {
  final _scroll = SmoothScrollController();
  late final _name = TextEditingController(text: widget.task?.name);
  late final _prompt = TextEditingController(text: widget.task?.prompt);

  late var _parts = switch (widget.task?.time) {
    final time? => TaskTimeParts.of(time),
    null => const TaskTimeParts(repeat: TaskRepeat.daily),
  };
  late final _time = TextEditingController(text: _clock(_parts.minutes));
  late final _minute = TextEditingController(text: '${_parts.minute}');
  late final _date = TextEditingController(
    text: _day(_parts.date ?? DateTime.now()),
  );
  late final _cron = TextEditingController(text: _parts.cron);

  late Project? _project = switch (widget.task) {
    final task? => widget.workspace.projectAt(task.project),
    null => widget.project ?? _projects.firstOrNull ?? _noProject,
  };

  /// The conversation it goes on in; null for a new one each time.
  late String? _session = widget.task?.session;

  /// Whether each new one works in a worktree of its own, and whether the
  /// project can have it so.
  late bool _worktree = widget.task?.worktree ?? false;
  bool _canWorktree = false;

  /// A conversation never sent anything, for its model and approvals to be
  /// picked as in any other. What it is on is the task's alone.
  ChatSession? _setup;
  final _codexEnabled = ValueNotifier(false);
  Map<String, String> _settings = {};
  bool _attached = false;

  /// What it is on, to tell when its approvals are others.
  (String, String?)? _on;

  /// The approvals the user picked, kept while another model has none
  /// such.
  String? _approval;
  bool _settling = false;

  static String _two(int n) => n.toString().padLeft(2, '0');
  static String _clock(int minutes) =>
      '${_two(minutes ~/ 60)}:${_two(minutes % 60)}';
  static String _day(DateTime at) =>
      '${at.year}-${_two(at.month)}-${_two(at.day)}';

  /// Those a task can work in: the sidebar's.
  List<Project> get _projects => [
    for (final project in widget.workspace.sidebarProjects)
      if (!TasksFolder.holds(project.path)) project,
  ];

  /// Where one of no project works; null where there is no such folder.
  Project? get _noProject => switch (TasksFolder.path) {
    final path? => widget.workspace.projectAt(path),
    null => null,
  };

  @override
  void initState() {
    super.initState();
    _codexEnabled.value = widget.workspace.codexAgentEnabled;
    final task = widget.task;
    _approval = task?.settings[KernelChoiceKind.permission.name];
    for (final field in [_name, _prompt]) {
      field.addListener(() => setState(() {}));
    }
    _setUp(kernel: task?.kernel, settings: task?.settings);
    unawaited(_lookForRepository());
  }

  Future<void> _lookForRepository() async {
    final project = _project;
    if (project == null || TasksFolder.holds(project.path)) return;
    // A remote one is not connected to for it: it is offered, and said to
    // have failed where it could not be made.
    final can =
        project.host != null ||
        await TaskEditor.canWorktree(widget.workspace, project);
    if (mounted && project == _project) setState(() => _canWorktree = can);
  }

  @override
  void dispose() {
    _letGo();
    _codexEnabled.dispose();
    for (final field in [_name, _prompt, _time, _minute, _date, _cron]) {
      field.dispose();
    }
    _scroll.dispose();
    super.dispose();
  }

  // --- What it runs on -------------------------------------------------------

  void _letGo() {
    _setup
      ?..removeListener(_setupChanged)
      ..dispose();
    _setup = null;
    _attached = false;
    _on = null;
  }

  /// A conversation of [_project]'s to pick in: on [kernel] and [settings],
  /// what they leave out as the user's new ones start.
  void _setUp({String? kernel, Map<String, String>? settings}) {
    _letGo();
    final project = _project;
    if (project == null) return;
    final workspace = widget.workspace;
    final fresh = workspace.newAgentSetup(project);
    _settings = {
      ...fresh.settings,
      ...?settings,
      // Always to do what it is asked, neither to plan nor to talk.
    }..remove(KernelChoiceKind.mode.name);
    final descriptor =
        workspace.kernels.where((k) => k.id == kernel).firstOrNull ??
        fresh.kernel;
    _setup = TaskSetup.conversation(
      workspace,
      project,
      kernel: descriptor,
      settings: _settings,
      codexAgentEnabled: _codexEnabled,
    )..addListener(_setupChanged);
    _follow();
    _settle();
  }

  /// Native Codex lists its models once it runs; the others know theirs.
  void _follow() {
    final setup = _setup!;
    final codex = setup.kernel.id == 'codex';
    if (codex == _attached) return;
    _attached = codex;
    if (!codex) return setup.detach();
    if (_project case final project? when TasksFolder.holds(project.path)) {
      try {
        // It runs there.
        TasksFolder.make();
      } on Object {
        // It says so itself, as it does not start.
      }
    }
    setup.attach();
  }

  void _setupChanged() {
    if (!mounted || _settling) return;
    _settle();
    setState(() {});
  }

  /// On another agent or model, the approvals picked, or those that wait on
  /// no one where it has none such; and the model kept, once it is listed.
  void _settle() {
    final setup = _setup!;
    if (setup.models == null) return;
    final first = _on == null;
    if (first && TaskSetup.modelOf(setup, _settings) == TaskModel.offered) {
      _quietly(() => TaskSetup.pickModel(setup, _settings));
    }
    final on = (setup.kernel.id, setup.selected(KernelChoiceKind.model));
    if (on == _on) return;
    _on = on;
    _quietly(() => TaskSetup.settleApprovals(setup, wanted: _approval));
  }

  void _quietly(VoidCallback pick) {
    _settling = true;
    try {
      pick();
    } finally {
      _settling = false;
    }
  }

  void _pickKernel(KernelDescriptor kernel) {
    final setup = _setup!;
    // Not run for what is not to list its models by it.
    if (kernel.id != 'codex' && _attached) {
      _attached = false;
      setup.detach();
    }
    setup.setKernel(kernel);
    _follow();
  }

  void _pickProject(Project project) {
    if (project == _project) return;
    final setup = _setup;
    setState(() {
      _project = project;
      _session = null;
      _worktree = _canWorktree = false;
      _setUp(
        kernel: setup?.kernel.id,
        settings: setup == null ? null : TaskSetup.of(setup, _settings),
      );
    });
    unawaited(_lookForRepository());
  }

  // --- Saving ------------------------------------------------------------------

  /// The time its fields say; null for none.
  TaskTime? get _when => switch (_parts.repeat) {
    TaskRepeat.once => switch ((_dayOf(_date.text), _minutesOf(_time.text))) {
      (final date?, final minutes?) =>
        _parts.copyWith(date: date, minutes: minutes).time,
      _ => null,
    },
    TaskRepeat.hourly => switch (int.tryParse(_minute.text.trim())) {
      final minute? when minute >= 0 && minute < 60 =>
        _parts.copyWith(minutes: _parts.hour * 60 + minute).time,
      _ => null,
    },
    TaskRepeat.cron => _parts.copyWith(cron: _cron.text).time,
    _ => switch (_minutesOf(_time.text)) {
      final minutes? => _parts.copyWith(minutes: minutes).time,
      null => null,
    },
  };

  static int? _minutesOf(String text) {
    final match = RegExp(r'^(\d{1,2})[:：](\d{2})$').firstMatch(text.trim());
    if (match == null) return null;
    final (hour, minute) = (int.parse(match[1]!), int.parse(match[2]!));
    return hour < 24 && minute < 60 ? hour * 60 + minute : null;
  }

  static DateTime? _dayOf(String text) {
    final match = RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})$')
        .firstMatch(text.trim());
    if (match == null) return null;
    final (year, month, day) = (
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
    final date = DateTime(year, month, day);
    // Not the 30th of February as the 2nd of March.
    return date.month == month && date.day == day ? date : null;
  }

  /// The task as its fields say; null while they do not make one.
  ScheduledTask? get _made {
    final project = _project;
    final setup = _setup;
    final time = _when;
    final prompt = _prompt.text.trim();
    if (project == null || time == null || prompt.isEmpty) return null;
    final had = widget.task;
    // Only one gone by already may be of no time to come.
    if (time != had?.time && time.next(DateTime.now()) == null) return null;
    if (_session == null && setup == null) return null;
    // Its models not listed (yet): as it was, else not to be made.
    final listed = setup?.models != null;
    if (_session == null && !listed && had == null) return null;
    final name = _name.text.trim();
    return ScheduledTask(
      id: had?.id ?? widget.scheduler.newId(),
      name: name.isEmpty ? prompt.split('\n').first.trim() : name,
      prompt: prompt,
      time: time,
      project: project.path,
      session: _session,
      worktree: _session == null && _worktree,
      kernel: setup?.kernel.id ?? had?.kernel ?? 'claude-code',
      settings: setup != null && listed
          ? TaskSetup.of(setup, _settings)
          : had?.settings ?? const {},
      enabled: had == null || had.enabled || time != had.time,
    );
  }

  void _save(ScheduledTask task) {
    widget.scheduler.put(task);
    widget.onDone();
  }

  void _run(ScheduledTask task) {
    widget.scheduler.put(task);
    unawaited(widget.scheduler.runNow(task.id));
  }

  Future<void> _delete(ScheduledTask task) async {
    final l10n = context.l10n;
    final choice = await showIdeDialog(
      context,
      message: l10n.scheduleDeleteTitle(task.name),
      buttons: [l10n.commonDelete],
    );
    if (choice != 0 || !mounted) return;
    widget.onDone();
    widget.scheduler.remove(task.id);
  }

  // --- Shown -----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final task = widget.task;
    final leading = widget.scheduler.leading;
    final made = leading ? _made : null;
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                IgnorePointer(
                  ignoring: !leading,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildName(l10n),
                      const SizedBox(height: 12),
                      _buildPrompt(l10n),
                      const SizedBox(height: 12),
                      _buildWhen(l10n),
                      const SizedBox(height: 10),
                      _buildWhere(l10n),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    IdeButton(
                      label: task == null
                          ? l10n.scheduleCreate
                          : l10n.commonSave,
                      onPressed: made == null ? null : () => _save(made),
                    ),
                    if (task != null) ...[
                      const SizedBox(width: 8),
                      IdeButton(
                        label: l10n.scheduleRunNow,
                        secondary: true,
                        onPressed: made == null || task.activeRun != null
                            ? null
                            : () => _run(made),
                      ),
                      const Spacer(),
                      IdeButton(
                        label: l10n.commonDelete,
                        secondary: true,
                        onPressed: leading
                            ? () => unawaited(_delete(task))
                            : null,
                      ),
                    ],
                  ],
                ),
                if (task != null && task.runs.isNotEmpty) ...[
                  const SizedBox(height: 24),
                  for (final run in task.runs)
                    _RunRow(
                      run: run,
                      onTap: switch (widget.workspace.threadOfSession(
                        run.session,
                      )) {
                        final thread? => () => widget.onOpenAgent(thread),
                        null => null,
                      },
                    ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildName(AppLocalizations l10n) => TextField(
    controller: _name,
    autofocus: widget.task == null,
    style: TextStyle(
      color: AppColors.textPrimary,
      fontSize: 18,
      fontWeight: FontWeight.w600,
    ),
    cursorColor: AppColors.text,
    decoration: InputDecoration(
      isDense: true,
      border: InputBorder.none,
      contentPadding: EdgeInsets.zero,
      hintText: l10n.scheduleName,
      hintStyle: TextStyle(
        color: AppColors.textFaint,
        fontSize: 18,
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  /// The prompt, and what it is sent on under it, as in the composer.
  Widget _buildPrompt(AppLocalizations l10n) {
    final setup = _setup;
    return Container(
      decoration: BoxDecoration(
        color: themeColors['input.background'],
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.borderStrong),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _prompt,
            minLines: 5,
            maxLines: 16,
            style: TextStyle(
              color: themeColors['input.foreground'],
              fontSize: 13,
              height: 1.5,
            ),
            cursorColor: AppColors.text,
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              contentPadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
              hintText: l10n.schedulePrompt,
              hintStyle: TextStyle(
                color: themeColors['input.placeholderForeground'],
                fontSize: 13,
              ),
            ),
          ),
          // A conversation there is goes on on what it is on.
          if (_session == null && setup != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
              child: Wrap(
                spacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final picker in _buildPickers(l10n, setup))
                    _apart(picker),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// [picker] in a semantics node of its own, which its menu hangs under:
  /// in one node with another's, only one of the menus would.
  static Widget _apart(Widget picker) =>
      Semantics(container: true, child: picker);

  List<Widget> _buildPickers(AppLocalizations l10n, ChatSession setup) {
    final kernel = setup.kernelChoice;
    final approvals = setup.permissions;
    KernelOption localized(KernelOption option) => localizedKernelOption(
      l10n,
      setup.kernel.id,
      KernelChoiceKind.permission,
      option,
    );
    return [
      if (kernel != null)
        ComposerPicker(
          options: kernel.options,
          selected: kernel.selected,
          onSelected: (option) => _pickKernel(
            widget.workspace.kernels.firstWhere((k) => k.id == option.id),
          ),
        ),
      if (approvals != null)
        ComposerPicker(
          options: [for (final option in approvals.options) localized(option)],
          selected: localized(approvals.selected),
          menuWidth: 290,
          onSelected: (option) {
            if (setup.permissionScope == null) _approval = option.id;
            approvals.onSelected(option);
          },
        ),
      if (setup.models != null || setup.health.noModel)
        SessionModelPicker(session: setup),
    ];
  }

  Widget _buildWhen(AppLocalizations l10n) {
    final when = _when;
    final repeat = _parts.repeat;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SettingsDropdown(
          current: repeat.label(l10n),
          semanticLabel: '${l10n.scheduleRepeat}: ${repeat.label(l10n)}',
          entries: () => [
            for (final other in TaskRepeat.values)
              IdeMenuAction(
                other.label(l10n),
                checked: other == repeat,
                onSelected: () => setState(() {
                  // From what it was to the expression that says so.
                  if (other == TaskRepeat.cron && when is CronAt) {
                    _cron.text = when.source;
                  }
                  _parts = _parts.copyWith(repeat: other);
                }),
              ),
          ],
        ),
        if (repeat == TaskRepeat.weekly)
          SettingsDropdown(
            current: l10n.scheduleWeekday('${_parts.weekday}'),
            semanticLabel: l10n.scheduleWeekday('${_parts.weekday}'),
            entries: () => [
              for (var day = 1; day <= 7; day++)
                IdeMenuAction(
                  l10n.scheduleWeekday('$day'),
                  checked: day == _parts.weekday,
                  onSelected: () =>
                      setState(() => _parts = _parts.copyWith(weekday: day)),
                ),
            ],
          ),
        if (repeat == TaskRepeat.once)
          _Field(
            controller: _date,
            label: l10n.scheduleDate,
            width: 104,
            valid: _dayOf(_date.text) != null,
            onChanged: () => setState(() {}),
          ),
        switch (repeat) {
          TaskRepeat.cron => _Field(
            controller: _cron,
            label: l10n.scheduleCron,
            hint: '0 9 * * 1-5',
            width: 160,
            valid: when != null || _cron.text.isEmpty,
            onChanged: () => setState(() {}),
          ),
          TaskRepeat.hourly => _Field(
            controller: _minute,
            label: l10n.scheduleMinute,
            width: 44,
            valid: when != null,
            onChanged: () => setState(() {}),
          ),
          _ => _Field(
            controller: _time,
            label: l10n.scheduleTime,
            width: 62,
            valid: _minutesOf(_time.text) != null,
            onChanged: () => setState(() {}),
          ),
        },
        // What an expression comes to is not to be read off it.
        if (repeat == TaskRepeat.cron)
          if (when?.next(DateTime.now()) case final next?)
            Text(
              l10n.scheduleNext(resetTime(next, l10n)),
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
      ],
    );
  }

  static const _newChat = '';
  static const _newWorktree = '\u0001';

  Widget _buildWhere(AppLocalizations l10n) {
    final project = _project;
    final noProject = _noProject;
    final name = project == null ? null : TasksFolder.nameOf(project, l10n);
    final workspace = widget.workspace;
    final chats = [
      for (final thread in workspace.threads)
        if (thread.project == project &&
            thread.id != null &&
            (!thread.archived || thread.id == _session))
          thread,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final options = [
      KernelOption(_newChat, l10n.scheduleNewChat, Codicons.add, ''),
      if (_canWorktree || _worktree)
        KernelOption(
          _newWorktree,
          l10n.scheduleNewWorktree,
          Codicons.worktree,
          '',
        ),
      for (final thread in chats)
        KernelOption(
          thread.id!,
          thread.localizedTitle(l10n),
          Codicons.commentDiscussion,
          '',
        ),
    ];
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SettingsDropdown(
          current: name ?? l10n.scheduleProject,
          semanticLabel: '${l10n.scheduleProject}: ${name ?? ''}',
          entries: () => [
            if (noProject != null) ...[
              IdeMenuAction(
                TasksFolder.nameOf(noProject, l10n),
                checked: noProject == project,
                onSelected: () => _pickProject(noProject),
              ),
              if (_projects.isNotEmpty) const IdeMenuSeparator(),
            ],
            for (final other in _projects)
              IdeMenuAction(
                other.name,
                checked: other == project,
                onSelected: () => _pickProject(other),
              ),
          ],
        ),
        _apart(
          ComposerPicker(
            options: options,
            selected: options.firstWhere(
              (option) =>
                  option.id ==
                  (_session ?? (_worktree ? _newWorktree : _newChat)),
              orElse: () => KernelOption(
                _session!,
                l10n.scheduleReasonSessionGone,
                Codicons.warning,
                '',
                caution: true,
              ),
            ),
            describes: false,
            menuWidth: 300,
            searchPlaceholder: l10n.scheduleSearchChats,
            onSelected: (option) => setState(() {
              _worktree = option.id == _newWorktree;
              _session = switch (option.id) {
                _newChat || _newWorktree => null,
                final id => id,
              };
            }),
          ),
        ),
      ],
    );
  }
}

/// A short field: its border the theme's error's while what it has is no
/// use.
class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    required this.width,
    required this.valid,
    required this.onChanged,
    this.hint,
  });

  final TextEditingController controller;
  final String label;
  final double width;
  final bool valid;
  final VoidCallback onChanged;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    OutlineInputBorder border(Color color) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(6),
      borderSide: BorderSide(color: color),
    );
    final wrong = themeColors['errorForeground'];
    final style = TextStyle(
      color: AppColors.text,
      fontSize: 12.5,
      height: 16 / 12.5,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Semantics(
      label: label,
      textField: true,
      child: SizedBox(
        width: width,
        height: 26,
        child: TextField(
          controller: controller,
          onChanged: (_) => onChanged(),
          style: style,
          cursorColor: AppColors.text,
          cursorHeight: 14,
          textAlignVertical: TextAlignVertical.center,
          decoration: InputDecoration(
            isDense: true,
            hintText: hint,
            hintStyle: style.copyWith(color: AppColors.textFaint),
            // As tall as the dropdowns beside it, whatever the theme's.
            visualDensity: VisualDensity.standard,
            constraints: const BoxConstraints.tightFor(height: 26),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 8,
              vertical: 5,
            ),
            enabledBorder: border(valid ? AppColors.borderStrong : wrong),
            focusedBorder: border(valid ? AppColors.accent : wrong),
          ),
        ),
      ),
    );
  }
}

/// A run: how it went, when, and why not where it did not; a click opens
/// its conversation.
class _RunRow extends StatelessWidget {
  const _RunRow({required this.run, required this.onTap});

  final TaskRun run;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (icon, color) = switch (run.state) {
      TaskRunState.starting ||
      TaskRunState.running => (Codicons.loading, AppColors.textMuted),
      TaskRunState.waiting => (Codicons.question, AppColors.accent),
      TaskRunState.done => (Codicons.check, AppColors.added),
      TaskRunState.failed => (Codicons.error, themeColors['errorForeground']),
      TaskRunState.skipped => (Codicons.debugStepOver, AppColors.textFaint),
      TaskRunState.stopped => (Codicons.stopCircle, AppColors.textFaint),
    };
    final mark = Icon(icon, size: 14, color: color);
    return HoverBuilder(
      cursor: onTap == null
          ? SystemMouseCursors.basic
          : SystemMouseCursors.click,
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: hovered && onTap != null
                ? AppColors.hover
                : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              IdeHover(
                message: run.label(l10n),
                child: icon == Codicons.loading ? IdeSpinning(mark) : mark,
              ),
              const SizedBox(width: 10),
              Text(
                resetTime(run.planned, l10n),
                style: TextStyle(color: AppColors.text, fontSize: 12.5),
              ),
              if (run.why(l10n) case final why?) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    why,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
