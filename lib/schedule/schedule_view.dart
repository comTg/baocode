import 'package:flutter/material.dart';

import '../base/smooth_scroll.dart';
import '../chat/panels/limit_reset_panel.dart' show resetTime;
import '../chat/widgets/hover_builder.dart';
import '../ide/ide_button.dart';
import '../ide/ide_switch.dart';
import '../l10n/l10n.dart';
import '../sidebar/sidebar.dart' show SidebarIconButton;
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../workspace/islands.dart';
import '../workspace/title_bar_double_click.dart';
import '../workspace/workspace.dart';
import 'schedule_editor.dart';
import 'scheduled_task.dart';
import 'task_scheduler.dart';

/// The scheduled tasks (docs/scheduled-tasks.md), in place of the chat as
/// the stashes are: a line each, or one of them to change.
class ScheduleView extends StatefulWidget {
  const ScheduleView({
    super.key,
    required this.scheduler,
    required this.workspace,
    required this.onClose,
    required this.onOpenAgent,
    this.project,
    this.leading,
    this.titleBarInset = 12,
    this.island,
  });

  final TaskScheduler scheduler;
  final Workspace workspace;
  final VoidCallback onClose;
  final ValueChanged<AgentThread> onOpenAgent;

  /// The project a new task is in at first.
  final Project? project;

  /// The title bar's first widget, right of [titleBarInset]: the
  /// sidebar's toggle.
  final Widget? leading;
  final double titleBarInset;

  /// The color of the card under the title bar (see [Island]).
  final Color? island;

  @override
  State<ScheduleView> createState() => _ScheduleViewState();
}

class _ScheduleViewState extends State<ScheduleView> {
  final _scroll = SmoothScrollController();

  /// The task shown, or a new one being made.
  String? _open;
  bool _making = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _show({String? id, bool making = false}) => setState(() {
    _open = id;
    _making = making;
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.scheduler,
    builder: (context, _) {
      final open = switch (_open) {
        final id? => widget.scheduler[id],
        null => null,
      };
      final editing = _making || open != null;
      final child = editing
          ? TaskEditor(
              key: ValueKey(open?.id),
              task: open,
              scheduler: widget.scheduler,
              workspace: widget.workspace,
              project: widget.project,
              onDone: _show,
              onOpenAgent: widget.onOpenAgent,
            )
          : _buildList(context.l10n);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildTitleBar(context.l10n, editing: editing),
          Expanded(
            child: switch (widget.island) {
              final color? => Island(color: color, child: child),
              null => child,
            },
          ),
        ],
      );
    },
  );

  Widget _buildTitleBar(AppLocalizations l10n, {required bool editing}) =>
      TitleBarDoubleClick(
        child: SizedBox(
          height: AppMetrics.titleBarHeight,
          child: Row(
            children: [
              SizedBox(width: widget.titleBarInset),
              if (widget.leading case final leading?) ...[
                leading,
                const SizedBox(width: 10),
              ],
              if (editing) ...[
                SidebarIconButton(
                  icon: Codicons.arrowLeft,
                  tooltip: l10n.scheduleBack,
                  onTap: _show,
                ),
                const SizedBox(width: 6),
              ],
              Text(
                l10n.scheduleTitle,
                style: TextStyle(
                  color: AppColors.textMuted,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              if (!editing &&
                  widget.scheduler.leading &&
                  widget.scheduler.tasks.isNotEmpty)
                SidebarIconButton(
                  icon: Codicons.add,
                  tooltip: l10n.scheduleNew,
                  onTap: () => _show(making: true),
                ),
              SidebarIconButton(
                icon: Codicons.close,
                tooltip: l10n.scheduleClose,
                onTap: widget.onClose,
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
      );

  Widget _buildList(AppLocalizations l10n) {
    final scheduler = widget.scheduler;
    final tasks = scheduler.tasks;
    if (tasks.isEmpty) {
      return Center(
        child: scheduler.leading
            ? IdeButton(
                label: l10n.scheduleNew,
                onPressed: () => _show(making: true),
              )
            : Text(
                l10n.scheduleElsewhere,
                style: TextStyle(color: AppColors.textMuted, fontSize: 13),
              ),
      );
    }
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
      children: [
        if (!scheduler.leading)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              l10n.scheduleElsewhere,
              style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
            ),
          ),
        Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.partBorder),
          ),
          child: Column(
            children: [
              for (final (i, task) in tasks.indexed) ...[
                if (i > 0) Container(height: 1, color: AppColors.partBorder),
                _TaskRow(
                  task: task,
                  enabled: scheduler.leading,
                  onTap: () => _show(id: task.id),
                  onSwitch: (on) => scheduler.setEnabled(task.id, on),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// A task in the list: whether it is on, its name, when it runs next.
class _TaskRow extends StatelessWidget {
  const _TaskRow({
    required this.task,
    required this.enabled,
    required this.onTap,
    required this.onSwitch,
  });

  final ScheduledTask task;
  final bool enabled;
  final VoidCallback onTap;
  final ValueChanged<bool> onSwitch;

  @override
  Widget build(BuildContext context) => HoverBuilder(
    cursor: SystemMouseCursors.click,
    builder: (context, hovered) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        color: hovered ? AppColors.hover : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            IdeSwitch(
              value: task.enabled,
              // One whose only time went by has none to be turned on for.
              enabled:
                  enabled &&
                  (task.enabled || task.time.next(DateTime.now()) != null),
              semanticLabel: task.name,
              onChanged: onSwitch,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                task.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: task.enabled
                      ? AppColors.textPrimary
                      : AppColors.textMuted,
                  fontSize: 13,
                ),
              ),
            ),
            if (task.nextAt case final at?) ...[
              const SizedBox(width: 12),
              Text(
                resetTime(at, context.l10n),
                style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}
