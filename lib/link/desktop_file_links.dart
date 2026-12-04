import 'dart:async';
import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';

import '../chat/chat_models.dart' show ImageAttachment;
import '../chat/side_panel/file_link.dart';
import '../chat/side_panel/file_open.dart';
import '../chat/widgets/code_citation.dart' show CodeCitationScope;
import '../chat/widgets/image_thumbnails.dart' show showImagePreview;
import '../chat/widgets/text_preview.dart' show showTextDialog;
import '../ide/host_paths.dart';
import '../ide/ide_dialog.dart';
import '../l10n/l10n.dart';
import '../remote/remote_location.dart';
import 'desktop_link.dart';

/// File links in a linked session ask that host for a read-only preview.
class DesktopFileLinks extends StatefulWidget {
  const DesktopFileLinks({
    super.key,
    required this.link,
    required this.session,
    required this.project,
    required this.child,
  });

  final DesktopLink link;
  final DesktopSession session;
  final ProjectInfo project;
  final Widget child;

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
    bool current() => mounted && id == _request;
    final paths = hostPathsFor(widget.project.path);
    try {
      final reply = await widget.link.filePreview(widget.session, request.path);
      if (!current() || reply == null) return;
      final path = switch (reply['path']) {
        final String path when path.isNotEmpty => path,
        _ => request.path,
      };
      switch (reply) {
        case {'text': final String text}:
          await showTextDialog(
            context,
            title: paths.basename(path),
            text: text,
            range: request.range,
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
      if (current()) {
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
