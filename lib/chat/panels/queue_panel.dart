import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../ide/ide_hover.dart';
import '../../kernel/queued_messages.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/ui_zoom.dart';
import '../chat_models.dart';
import '../widgets/hover_builder.dart';

/// The messages sent while the agent works, docked above the composer
/// until their turn: each to be clicked to preview in full, dragged into
/// another place, taken back to edit, sent at once (the turn running stopped
/// for it), or taken back.
class QueuePanel extends StatefulWidget {
  const QueuePanel({
    super.key,
    required this.messages,
    this.takenUp,
    this.isStreaming = true,
    this.onSetHeld,
    this.enabled = true,
    this.onMove,
    this.onEdit,
    this.onSendNow,
    this.onRemove,
  });

  /// With their ids, the next first.
  final List<(String, UserMessageItem)> messages;

  /// When they are taken up, as the header says; null where that is not
  /// known (a linked computer's queue, taken up as its own setting has it).
  final QueuedMessages? takenUp;
  final bool isStreaming;
  final void Function(String id, bool held)? onSetHeld;

  /// Whether queue actions can be taken (previews are always available).
  final bool enabled;

  /// Puts the message [id] at [index] among those queued.
  final void Function(String id, int index)? onMove;
  final ValueChanged<String>? onEdit;
  final ValueChanged<String>? onSendNow;
  final ValueChanged<String>? onRemove;

  @override
  State<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends State<QueuePanel> {
  final Set<String> _expanded = {};

  @override
  void didUpdateWidget(QueuePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_expanded.isNotEmpty) {
      final ids = {for (final (id, _) in widget.messages) id};
      _expanded.removeWhere((id) => !ids.contains(id));
    }
  }

  void _toggle(String id) {
    setState(() {
      if (!_expanded.remove(id)) _expanded.add(id);
    });
  }

  VoidCallback? _action(ValueChanged<String>? callback, String id) =>
      callback == null ? null : () => callback(id);

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final messages = widget.messages;
    final move = widget.onMove;
    final held = messages.where((row) => row.$2.held).length;
    final setHeld = widget.onSetHeld;
    // UiZoom.zoomed multiplies the media ratio by the window's UI scale.
    final viewRatio = View.of(context).devicePixelRatio;
    final zoom = MediaQuery.devicePixelRatioOf(context) / viewRatio;
    final padding = const EdgeInsets.fromLTRB(4, 0, 4, 4) * zoom;
    final rows = [
      for (final (index, (id, message)) in messages.indexed)
        _QueuedRow(
          key: ValueKey(id),
          index: index,
          zoom: zoom,
          message: message,
          expanded: _expanded.contains(id),
          movable: widget.onMove != null,
          enabled: widget.enabled,
          onToggle: () => _toggle(id),
          onHold:
              setHeld == null ||
                  message.fromAgent != null ||
                  message.fromSession != null
              ? null
              : () => setHeld(id, !message.held),
          isStreaming: widget.isStreaming,
          onEdit: _action(widget.onEdit, id),
          onSendNow: _action(widget.onSendNow, id),
          onRemove: _action(widget.onRemove, id),
        ),
    ];
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: AppColors.bubbleFill,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.bubbleBorder()),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
            child: Row(
              children: [
                Icon(
                  Icons.schedule_rounded,
                  size: 13,
                  color: AppColors.textMuted,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    held == messages.length
                        ? l10n.queuedAllHeld(held)
                        : held > 0
                        ? l10n.queuedMixed(messages.length - held, held)
                        : switch (widget.takenUp) {
                            QueuedMessages.afterTurn =>
                              l10n.queuedMessagesAfterTurn(messages.length),
                            QueuedMessages.duringTurn =>
                              l10n.queuedMessagesDuringTurn(messages.length),
                            null => l10n.queuedMessages(messages.length),
                          },
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
          _QueueViewport(
            zoom: zoom,
            maxHeight: _expanded.isEmpty ? 150 : 280,
            child: move == null
                ? ListView(shrinkWrap: true, padding: padding, children: rows)
                : ReorderableListView(
                    shrinkWrap: true,
                    padding: padding,
                    buildDefaultDragHandles: false,
                    proxyDecorator: (child, index, animation) {
                      final proxy = Material(
                        color: AppColors.surface,
                        elevation: 3,
                        borderRadius: BorderRadius.circular(5 * zoom),
                        child: child,
                      );
                      return zoom == 1
                          ? proxy
                          : ExcludeSemantics(
                              child: _QueueDragProxy(zoom: zoom, child: proxy),
                            );
                    },
                    // The target index is after the source is taken out.
                    onReorderItem: (oldIndex, newIndex) {
                      if (widget.enabled) move(messages[oldIndex].$1, newIndex);
                    },
                    children: rows,
                  ),
          ),
        ],
      ),
    );
  }
}

class _QueueViewport extends StatelessWidget {
  const _QueueViewport({
    required this.zoom,
    required this.maxHeight,
    required this.child,
  });

  final double zoom;
  final double maxHeight;
  final Widget child;

  // Flutter compares window pointer positions with the rows' local sizes.
  // Lay out the list in window units, but draw its rows at the UI zoom.
  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: maxHeight),
    child: UiZoom(scale: 1 / zoom, child: child),
  );
}

class _QueueDragProxy extends SingleChildRenderObjectWidget {
  const _QueueDragProxy({required this.zoom, required super.child});

  final double zoom;

  @override
  _RenderQueueDragProxy createRenderObject(BuildContext context) =>
      _RenderQueueDragProxy(
        Overlay.of(context).context.findRenderObject()! as RenderBox,
        zoom,
      );

  @override
  void updateRenderObject(BuildContext context, _RenderQueueDragProxy proxy) {
    proxy.zoom = zoom;
    proxy.markNeedsPaint();
  }
}

class _RenderQueueDragProxy extends RenderProxyBox {
  _RenderQueueDragProxy(this.overlay, this.zoom);

  final RenderBox overlay;
  double zoom;

  // Flutter lays out the proxy in window units, but the overlay treats them
  // as zoomed units. Undo that zoom around the overlay's origin, not the row's.
  Matrix4 get _correction {
    final origin = localToGlobal(Offset.zero, ancestor: overlay);
    final shift = origin / zoom - origin;
    return Matrix4.diagonal3Values(1 / zoom, 1 / zoom, 1)
      ..setTranslationRaw(shift.dx, shift.dy, 0);
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      context.pushTransform(needsCompositing, offset, _correction, super.paint);

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) =>
      transform.multiply(_correction);

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) => false;
}

class _QueuedRow extends StatelessWidget {
  const _QueuedRow({
    super.key,
    required this.index,
    required this.zoom,
    required this.message,
    required this.expanded,
    required this.movable,
    required this.enabled,
    required this.onToggle,
    required this.onEdit,
    required this.onHold,
    required this.isStreaming,
    required this.onSendNow,
    required this.onRemove,
  });

  /// Where it is in the queue.
  final int index;
  final double zoom;
  final UserMessageItem message;
  final bool expanded;
  final bool movable;
  final bool enabled;
  final VoidCallback onToggle;
  final VoidCallback? onEdit;
  final VoidCallback? onHold;
  final bool isStreaming;
  final VoidCallback? onSendNow;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final fullText = message.text.trim();
    final summary = fullText.replaceAll(RegExp(r'\s+'), ' ');
    final imagesLabel = message.images.isNotEmpty
        ? l10n.queuedImages(message.images.length)
        : null;
    final collapsedLabel = [
      if (summary.isNotEmpty) summary,
      ?imagesLabel,
    ].join(' · ');
    final row = HoverBuilder(
      builder: (context, hovered) => _draggable(
        context,
        Container(
          padding: const EdgeInsets.fromLTRB(4, 3, 4, 3),
          decoration: BoxDecoration(
            color: hovered || expanded
                ? AppColors.bubbleHover
                : message.held
                ? AppColors.caution.withValues(alpha: 0.08)
                : null,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Row(
            crossAxisAlignment: expanded
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
            children: [
              if (movable) ...[
                // The handle says the row drags; the whole row does.
                Padding(
                  padding: EdgeInsets.only(top: expanded ? 3 : 0),
                  child: MouseRegion(
                    cursor: enabled
                        ? SystemMouseCursors.grab
                        : MouseCursor.defer,
                    child: Opacity(
                      opacity: enabled && hovered ? 0.9 : 0.45,
                      child: Icon(
                        Codicons.gripper,
                        size: 13,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              if (message.held) ...[
                Text(
                  l10n.queuedHeldBadge,
                  style: TextStyle(
                    color: AppColors.caution,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                // A click previews the full message in place; editing is via
                // the pencil button so tapping never pulls it out of order.
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onToggle,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: expanded
                        ? ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 160),
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (fullText.isNotEmpty)
                                    Text(
                                      fullText,
                                      style: TextStyle(
                                        color: AppColors.text,
                                        fontSize: 12.5,
                                        height: 1.4,
                                      ),
                                    ),
                                  if (imagesLabel != null) ...[
                                    if (fullText.isNotEmpty)
                                      const SizedBox(height: 4),
                                    Text(
                                      imagesLabel,
                                      style: TextStyle(
                                        color: AppColors.textMuted,
                                        fontSize: 11.5,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          )
                        : Text(
                            collapsedLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: AppColors.text,
                              fontSize: 12.5,
                            ),
                          ),
                  ),
                ),
              ),
              if (onEdit != null || onSendNow != null || onRemove != null)
                const SizedBox(width: 6),
              if (onHold case final hold?)
                _Action(
                  icon: message.held ? Codicons.play : Codicons.debugPause,
                  tooltip: message.held
                      ? (isStreaming ? l10n.queuedUnhold : l10n.queuedSend)
                      : l10n.queuedHold,
                  onTap: enabled ? hold : null,
                ),
              if (onEdit case final edit?)
                _Action(
                  icon: Codicons.edit,
                  tooltip: l10n.queuedEdit,
                  onTap: enabled ? edit : null,
                ),
              if (onSendNow case final sendNow?
                  when isStreaming || !message.held || onHold == null)
                _Action(
                  icon: Codicons.arrowUp,
                  tooltip: l10n.queuedSendNow,
                  onTap: enabled ? sendNow : null,
                ),
              if (onRemove case final remove?)
                _Action(
                  icon: Codicons.trash,
                  tooltip: l10n.queuedRemove,
                  onTap: enabled ? remove : null,
                ),
            ],
          ),
        ),
      ),
    );
    return UiZoom(scale: zoom, child: row);
  }

  /// Drags the row at once with a mouse; after a long press with a finger,
  /// where dragging would otherwise scroll the list.
  Widget _draggable(BuildContext context, Widget child) {
    if (!movable || !enabled) return child;
    return switch (Theme.of(context).platform) {
      TargetPlatform.iOS || TargetPlatform.android || TargetPlatform.fuchsia =>
        ReorderableDelayedDragStartListener(index: index, child: child),
      _ => ReorderableDragStartListener(index: index, child: child),
    };
  }
}

class _Action extends StatelessWidget {
  const _Action({required this.icon, required this.tooltip, this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return IdeHover(
      message: tooltip,
      child: HoverBuilder(
        cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        builder: (context, hovered) => Semantics(
          button: true,
          enabled: onTap != null,
          label: tooltip,
          child: GestureDetector(
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.all(3),
              margin: const EdgeInsets.only(left: 2),
              decoration: BoxDecoration(
                color: hovered ? AppColors.bubbleHover : null,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Icon(icon, size: 14, color: AppColors.textMuted),
            ),
          ),
        ),
      ),
    );
  }
}
