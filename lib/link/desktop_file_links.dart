import 'dart:async';
import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';

import '../chat/chat_models.dart' show ImageAttachment;
import '../chat/side_panel/file_link.dart';
import '../chat/side_panel/file_open.dart';
import '../chat/side_panel/shown_files.dart';
import '../chat/side_panel/web_page_opener.dart';
import '../chat/widgets/code_citation.dart' show CodeCitationScope;
import '../chat/widgets/image_thumbnails.dart' show showImagePreview;
import '../chat/widgets/text_preview.dart' show showTextDialog;
import '../ide/host_paths.dart';
import '../ide/ide_button.dart';
import '../ide/ide_dialog.dart';
import '../ide/markdown/markdown_preview.dart' show isMarkdownPath;
import '../l10n/l10n.dart';
import '../remote/remote_location.dart';
import '../theme/app_theme.dart';
import '../workspace/editor_launcher.dart' show openExternal;
import 'desktop_link.dart';

/// File links in a linked session ask that host for a read-only preview.
class DesktopFileLinks extends StatefulWidget {
  const DesktopFileLinks({
    super.key,
    required this.link,
    required this.session,
    required this.project,
    required this.child,
    this.openBrowser = openExternal,
  });

  final DesktopLink link;
  final DesktopSession session;
  final ProjectInfo project;
  final Widget child;
  final Future<bool> Function(String) openBrowser;

  @override
  State<DesktopFileLinks> createState() => _DesktopFileLinksState();
}

class _DesktopFileLinksState extends State<DesktopFileLinks> {
  late final _existence = FileExistence((path) async {
    final reply = await widget.link.filePreview(
      widget.session,
      path,
      stat: true,
    );
    return reply?['exists'] == true;
  });
  int _request = 0;

  @override
  void dispose() {
    _existence.dispose();
    super.dispose();
  }

  void _open(FileOpenRequest request) {
    if (!request.local) unawaited(_preview(request));
  }

  Future<void> _preview(FileOpenRequest request) async {
    final id = ++_request;
    final paths = hostPathsFor(widget.project.path);
    try {
      final reply = await widget.link.filePreview(widget.session, request.path);
      if (!mounted || id != _request || reply == null) return;
      final path = switch (reply['path']) {
        final String path when path.isNotEmpty => path,
        _ => request.path,
      };
      switch (reply) {
        case {'text': final String text}:
          final name = paths.basename(path);
          final openBrowser = widget.openBrowser;
          await showTextDialog(
            context,
            title: name,
            text: text,
            range: request.range,
            markdown: isMarkdownPath(name),
            banner: webPageOpener.matches(name)
                ? (context) => _htmlBanner(context, text, openBrowser)
                : null,
          );
        case {'data': final String data, 'type': final String type}:
          showImagePreview(
            context,
            ImageAttachment(
              bytes: base64Decode(data),
              mediaType: type,
              name: paths.basename(path),
            ),
          );
        case {'tooLarge': true}:
          await _error(context.l10n.desktopLinkFilePreviewTooLarge, path);
        case {'binary': true}:
          await _error(context.l10n.desktopLinkFilePreviewBinary, path);
        default:
          await _error(context.l10n.desktopLinkFilePreviewError, path);
      }
    } on Object {
      if (mounted && id == _request) {
        await _error(context.l10n.desktopLinkFilePreviewError, request.path);
      }
    }
  }

  Future<void> _error(String message, String path) async {
    await showIdeDialog(
      context,
      message: message,
      detail: path,
      buttons: [context.l10n.commonClose],
      cancel: null,
      type: IdeDialogType.error,
    );
  }

  @override
  Widget build(BuildContext context) => FileOpenScope(
    // Preserve relative paths: only the host knows the workspace's folders.
    root: '.',
    paths: hostPathsFor(widget.project.path),
    host: RemoteLocation.hostOf(widget.project.id),
    local: false,
    allowLocal: false,
    existence: _existence,
    onOpen: _open,
    child: CodeCitationScope(
      onOpen: (path, start, end) =>
          _open(FileOpenRequest(path, range: FileLineRange(start, end))),
      child: widget.child,
    ),
  );
}

Widget _htmlBanner(
  BuildContext context,
  String text,
  Future<bool> Function(String) openBrowser,
) => Padding(
  padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
  child: Wrap(
    spacing: 10,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      IdeButton(
        label: context.l10n.fileLinkOpenInBrowser,
        onPressed: () => unawaited(_openHtml(context, text, openBrowser)),
      ),
      Text(
        context.l10n.desktopLinkHtmlPreviewHint,
        style: TextStyle(color: AppColors.textMuted, fontSize: 12),
      ),
    ],
  ),
);

Future<void> _openHtml(
  BuildContext context,
  String text,
  Future<bool> Function(String) openBrowser,
) async {
  try {
    // Pass only a local cache path to the platform opener, never the host's
    // filename. The BOM keeps UTF-8 when the document declares no charset.
    final path = ShownFiles.text('\uFEFF$text', name: 'preview.html');
    if (path != null && await openBrowser(path)) return;
  } on Exception {
    // The source remains available if caching or opening fails.
  }
  if (!context.mounted) return;
  await showIdeDialog(
    context,
    message: context.l10n.desktopLinkHtmlPreviewError,
    buttons: [context.l10n.commonClose],
    cancel: null,
    type: IdeDialogType.error,
  );
}
