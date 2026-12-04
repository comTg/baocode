import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../../base/smooth_scroll.dart';
import '../../ide/ide_button.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../side_panel/file_link.dart';
import '../side_panel/file_open.dart';
import 'code_citation.dart' show CodeBlockIconButton;
import 'markdown_view.dart';

/// Shows [text] whole: what a tag or a row shows shortened (a long paste,
/// lines of a file, a stash). Where the chat's files open (the side panel,
/// the IDE), as a file there named [name] (else [title]; see
/// [FileOpenScope.showText]); else over the window, under [title].
Future<void> showTextPreview(
  BuildContext context, {
  required String title,
  required String text,
  String? name,
}) async {
  if (FileOpenScope.find(context)?.showText(text, name: name ?? title) ??
      false) {
    return;
  }
  return showTextDialog(context, title: title, text: text);
}

/// [text] whole, over the window, under [title]. Selectable, with a button
/// to copy all of it. [markdown] renders it by default, except when [range]
/// asks for numbered source lines. [banner] adds controls above the content.
Future<void> showTextDialog(
  BuildContext context, {
  required String title,
  required String text,
  FileLineRange? range,
  bool markdown = false,
  WidgetBuilder? banner,
}) => showGeneralDialog<void>(
  context: context,
  barrierDismissible: true,
  barrierLabel: context.l10n.commonDismiss,
  barrierColor: const Color(0x80000000),
  transitionDuration: Duration.zero,
  pageBuilder: (context, _, _) => TextPreview(
    title: title,
    text: text,
    range: range,
    markdown: markdown,
    banner: banner,
  ),
);

class TextPreview extends StatefulWidget {
  const TextPreview({
    super.key,
    required this.title,
    required this.text,
    this.range,
    this.markdown = false,
    this.banner,
  });

  final String title;
  final String text;
  final FileLineRange? range;
  final bool markdown;
  final WidgetBuilder? banner;

  @override
  State<TextPreview> createState() => _TextPreviewState();
}

class _TextPreviewState extends State<TextPreview> {
  late final List<String> _lines = widget.text.split('\n');
  final _scroll = SmoothScrollController();
  final _list = ListController();
  late bool _source = !widget.markdown || widget.range != null;
  bool _copied = false;
  Timer? _copiedTimer;

  /// Characters shown of a line: a paste may be one line of megabytes,
  /// which laid out whole would stall the window. Copying takes it all.
  static const _lineLength = 20000;

  @override
  void initState() {
    super.initState();
    _jumpToRange();
  }

  void _toggleSource() {
    setState(() => _source = !_source);
    if (_source) _jumpToRange();
  }

  void _jumpToRange() {
    if (widget.range case final range?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_list.isAttached || !_scroll.hasClients) return;
        _list.jumpToItem(
          index: (range.start - 3).clamp(0, _lines.length - 1),
          scrollController: _scroll,
          alignment: 0,
        );
      });
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _list.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _copy() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.text)));
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final size = MediaQuery.sizeOf(context);
    final style = AppFonts.uiCodeStyle(12.5)
        .copyWith(color: AppColors.text, height: 1.5);
    final numbers = style.copyWith(color: AppColors.textFaint);
    final gutter = '${_lines.length}'.length * 8.0 + 16;
    final range = widget.range;
    Widget lineAt(BuildContext context, int i) {
      final line = _lines[i];
      final row = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectionContainer.disabled(
            child: SizedBox(
              width: gutter,
              child: Text(
                '${i + 1}',
                textAlign: TextAlign.right,
                style: numbers,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Text(
              line.length > _lineLength
                  ? '${line.substring(0, _lineLength)}…'
                  : line,
              style: style,
            ),
          ),
        ],
      );
      if (range == null || i + 1 < range.start || i + 1 > range.end) return row;
      return ColoredBox(
        color: AppColors.accent.withValues(alpha: .15),
        child: row,
      );
    }

    // As tall as a few lines; more fill the room it has.
    final shrinkWrap = _lines.length <= 60;
    const padding = EdgeInsets.fromLTRB(0, 10, 16, 12);
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.min(880, size.width - 80),
          maxHeight: math.max(160, size.height * 0.8),
        ),
        child: Container(
          decoration: BoxDecoration(
            color: themeColors['editorWidget.background'],
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: themeColors['editorWidget.border']),
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            type: MaterialType.transparency,
            child: Focus(
              autofocus: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 10, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: AppColors.textPrimary,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (widget.markdown) ...[
                          IdeButton(
                            label: _source
                                ? l10n.markdownShowPreview
                                : l10n.sidePanelSource,
                            secondary: true,
                            onPressed: _toggleSource,
                          ),
                          const SizedBox(width: 8),
                        ],
                        CodeBlockIconButton(
                          icon: _copied ? Codicons.check : Codicons.copy,
                          tooltip: l10n.commonCopy,
                          onTap: _copy,
                        ),
                        const SizedBox(width: 2),
                        CodeBlockIconButton(
                          icon: Codicons.close,
                          tooltip: l10n.commonClose,
                          onTap: () => Navigator.of(context).pop(),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    height: 1,
                    color: themeColors['editorWidget.border'],
                  ),
                  if (widget.banner case final banner?) banner(context),
                  Flexible(
                    child: SelectionArea(
                      child: Scrollbar(
                        controller: _scroll,
                        child: !_source
                            ? SingleChildScrollView(
                                controller: _scroll,
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  10,
                                  16,
                                  12,
                                ),
                                child: MarkdownView(widget.text),
                              )
                            : range == null
                            ? ListView.builder(
                                controller: _scroll,
                                shrinkWrap: shrinkWrap,
                                padding: padding,
                                itemCount: _lines.length,
                                itemBuilder: lineAt,
                              )
                            : SuperListView.builder(
                                controller: _scroll,
                                listController: _list,
                                shrinkWrap: shrinkWrap,
                                padding: padding,
                                itemCount: _lines.length,
                                itemBuilder: lineAt,
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
