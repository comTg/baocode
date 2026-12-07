import 'dart:async';
import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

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
import '../ide/ide_notifications.dart';
import '../ide/markdown/markdown_preview.dart' show isMarkdownPath;
import '../ide/transfer_progress.dart';
import '../l10n/l10n.dart';
import '../remote/remote_location.dart';
import '../theme/app_theme.dart';
import '../workspace/editor_launcher.dart' show openExternal;
import '../workspace/window_controls.dart';
import 'desktop_downloads.dart';
import 'desktop_link.dart';
import 'linked_project_files.dart';

/// File links in a linked session ask that host for a read-only preview:
/// in the side panel, where there is one ([onOpenInPanel]), else a dialog.
class DesktopFileLinks extends StatefulWidget {
  const DesktopFileLinks({
    super.key,
    required this.link,
    required this.session,
    required this.project,
    required this.child,
    this.onOpenInPanel,
    this.openBrowser = openExternal,
    this.openFile = openExternal,
    this.downloads,
  });

  final DesktopLink link;
  final DesktopSession session;
  final ProjectInfo project;
  final Widget child;

  /// Shows a file in the side panel's files page, as a local chat's links
  /// do: its path the host's, in full.
  final ValueChanged<FileOpenRequest>? onOpenInPanel;
  final Future<bool> Function(String) openBrowser;

  /// Opens a file downloaded from the host in its default app here.
  final Future<bool> Function(String) openFile;

  /// Where files downloaded from the host go; the user's Downloads folder
  /// when null.
  final String? downloads;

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
    if (request.local) return;
    if (widget.onOpenInPanel case final open?) {
      // Relative to the project's folder, as the host finds it there.
      final paths = hostPathsFor(widget.project.path);
      final path = paths.isAbsolute(request.path)
          ? request.path
          : paths.normalize(paths.join(widget.project.path, request.path));
      return open(FileOpenRequest(path, range: request.range, readOnly: true));
    }
    unawaited(_preview(request));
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
          await _noPreview(context.l10n.desktopLinkFilePreviewTooLarge, path);
        case {'binary': true}:
          await _noPreview(context.l10n.desktopLinkFilePreviewBinary, path);
        default:
          await _error(context.l10n.desktopLinkFilePreviewError, path);
      }
    } on Object {
      if (mounted && id == _request) {
        await _error(context.l10n.desktopLinkFilePreviewError, request.path);
      }
    }
  }

  /// [path] has no preview here ([message] says why): offered to be saved
  /// on this computer instead, where the host can send it.
  Future<void> _noPreview(String message, String path) async {
    final files = widget.link.projectFilesOf(widget.project);
    if (!canSaveDownloads || files == null) return _error(message, path);
    final l10n = context.l10n;
    final choice = await showIdeDialog(
      context,
      message: message,
      detail: path,
      buttons: [l10n.desktopLinkFileDownload, l10n.commonClose],
      cancel: null,
      type: IdeDialogType.info,
    );
    if (choice == 0 && mounted) {
      await downloadLinkedFile(
        context,
        files,
        path,
        folder: widget.downloads,
        openFile: widget.openFile,
      );
    }
  }

  Future<void> _error(String message, String path) =>
      _showError(context, message, path);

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

Future<void> _showError(BuildContext context, String message, String path) =>
    showIdeDialog(
      context,
      message: message,
      detail: path,
      buttons: [context.l10n.commonClose],
      cancel: null,
      type: IdeDialogType.error,
    );

/// Saves [path], a file of [files]' host, on this computer ([saveDownload]:
/// in [folder], the Downloads folder by default), its progress shown and
/// cancellable. Then tells where it went, with buttons to open it and show
/// it in the file manager; [open]: opens it at once (Open in Default App).
/// Where it went; null when given up, or failed (as a dialog tells).
Future<String?> downloadLinkedFile(
  BuildContext context,
  LinkedProjectFiles files,
  String path, {
  String? folder,
  Future<bool> Function(String) openFile = openExternal,
  bool open = false,
}) async {
  final l10n = context.l10n;
  final notifications = IdeNotificationsScope.maybeOf(context);
  final name = files.paths.basename(path);
  final String? saved;
  try {
    saved = await withTransferProgress(
      context,
      (_, _) => l10n.desktopLinkFileDownloading(name),
      (transfer) async {
        final pieces = await files.download(path);
        transfer.onProgress(0, 1);
        return saveDownload(
          name,
          pieces,
          folder: folder,
          onProgress: (received) => transfer.onFile(received, pieces.size),
          cancel: transfer.cancel,
        );
      },
      cancellable: true,
    );
  } on Object {
    if (context.mounted) {
      await _showError(context, l10n.desktopLinkFileDownloadError, path);
    }
    return null;
  }
  if (saved == null) return null; // Given up.
  final file = saved;
  Future<void> openIt() async {
    if (await openFile(file)) return;
    notifications?.notify(
      IdeSeverity.error,
      l10n.openInDefaultAppFailed(p.basename(file)),
    );
  }

  Future<void> reveal() async {
    if (await WindowControls.revealInFileManager(file)) return;
    notifications?.notify(
      IdeSeverity.error,
      l10n.revealFailed(p.basename(file)),
    );
  }

  final reveals = WindowControls.canRevealInFileManager;
  if (open) unawaited(openIt());
  if (notifications != null) {
    // The user may be elsewhere by now: told, not interrupted.
    notifications.notify(
      IdeSeverity.info,
      l10n.desktopLinkFileDownloaded(file),
      primary: [
        if (!open)
          IdeNotificationAction(
            l10n.openInDefaultApp,
            () => unawaited(openIt()),
          ),
        if (reveals)
          IdeNotificationAction(
            l10n.revealInFileManager,
            () => unawaited(reveal()),
          ),
      ],
    );
    return file;
  }
  if (open || !context.mounted) return file;
  final choice = await showIdeDialog(
    context,
    message: l10n.desktopLinkFileDownloaded(file),
    buttons: [
      l10n.openInDefaultApp,
      if (reveals) l10n.revealInFileManager,
      l10n.commonClose,
    ],
    cancel: null,
    type: IdeDialogType.info,
  );
  if (choice == 0) await openIt();
  if (choice == 1 && reveals) await reveal();
  return file;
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
