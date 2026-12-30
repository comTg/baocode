import 'package:bao_markdown/bao_markdown.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../l10n/l10n.dart';
import '../../workspace/window_controls.dart';

/// A right click opens the native composer menu. Keep the selection when the
/// click is inside it; otherwise place the caret where the click landed.
class ComposerContextMenu extends StatefulWidget {
  const ComposerContextMenu({
    super.key,
    required this.editorKey,
    required this.controller,
    required this.focusNode,
    required this.child,
    this.enabled = true,
  });

  final GlobalKey<MarkdownEditorState> editorKey;
  final MarkdownController controller;
  final FocusNode focusNode;
  final Widget child;
  final bool enabled;

  @override
  State<ComposerContextMenu> createState() => _ComposerContextMenuState();
}

class _ComposerContextMenuState extends State<ComposerContextMenu> {
  Offset? _pressedAt;

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (event) {
      _pressedAt =
          widget.enabled &&
              event.kind == PointerDeviceKind.mouse &&
              event.buttons == kSecondaryMouseButton
          ? event.position
          : null;
    },
    onPointerUp: _onPointerUp,
    onPointerCancel: (_) => _pressedAt = null,
    child: widget.child,
  );

  void _onPointerUp(PointerUpEvent event) {
    final down = _pressedAt;
    _pressedAt = null;
    if (down == null || (event.position - down).distance > kTouchSlop) return;
    final selection = widget.controller.selection;
    if (widget.editorKey.currentState?.offsetAt(event.position) case final at?
        when selection.isCollapsed ||
            at < selection.start ||
            at > selection.end) {
      widget.controller.selection = TextSelection.collapsed(offset: at);
    }
    widget.focusNode.requestFocus();
    SchedulerBinding.instance
      ..addPostFrameCallback((_) => _show(event.position))
      ..scheduleFrame();
  }

  Future<void> _show(Offset position) async {
    if (!mounted || !widget.enabled || !WindowControls.hasNativeMenus) return;
    final selected = !widget.controller.selection.isCollapsed;
    final canPaste = await WindowControls.canPaste();
    if (!mounted || !widget.enabled) return;
    final l10n = context.l10n;
    final chosen = await WindowControls.showContextMenu(position, [
      NativeMenuItem('cut', l10n.commonCut, key: 'x', enabled: selected),
      NativeMenuItem('copy', l10n.commonCopy, key: 'c', enabled: selected),
      NativeMenuItem('paste', l10n.commonPaste, key: 'v', enabled: canPaste),
      const NativeMenuItem.separator(),
      NativeMenuItem(
        'selectAll',
        l10n.commonSelectAll,
        key: 'a',
        enabled: widget.controller.length > 0,
      ),
    ]);
    if (!mounted || !widget.enabled) return;
    final editor = widget.editorKey.currentState;
    if (editor == null) return;
    widget.focusNode.requestFocus();
    switch (chosen) {
      case 'cut':
        await editor.copy(cut: true);
      case 'copy':
        await editor.copy();
      case 'paste':
        await editor.paste();
      case 'selectAll':
        widget.controller.selection = TextSelection(
          baseOffset: 0,
          extentOffset: widget.controller.length,
        );
    }
  }
}
