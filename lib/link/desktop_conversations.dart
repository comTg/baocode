import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';

import '../chat/chat_history_view.dart';
import '../ide/ide_button.dart';
import '../kernel/kernel_types.dart';
import '../l10n/l10n.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'desktop_link.dart';
import 'desktop_pairing_dialog.dart';

class DesktopConversationList extends StatefulWidget {
  const DesktopConversationList({
    super.key,
    required this.link,
    required this.switcher,
    this.onOpened,
  });

  final DesktopLink link;
  final Widget switcher;
  final VoidCallback? onOpened;

  @override
  State<DesktopConversationList> createState() =>
      _DesktopConversationListState();
}

class _DesktopConversationListState extends State<DesktopConversationList> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final link = widget.link;
    final snapshot = link.state;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
          child: TextField(
            onChanged: (query) =>
                setState(() => _query = query.trim().toLowerCase()),
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              isDense: true,
              hintText: l10n.sidebarSearch,
              prefixIcon: const Icon(Codicons.search, size: 14),
              prefixIconConstraints: const BoxConstraints(minWidth: 28),
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        widget.switcher,
        if (snapshot != null && snapshot.sessions.isEmpty)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              l10n.desktopLinkNoSessions,
              style: TextStyle(color: AppColors.textMuted),
            ),
          ),
        if (snapshot != null)
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
              children: [
                for (final project in snapshot.projects)
                  ..._projectRows(context, project, snapshot.sessions),
              ],
            ),
          ),
      ],
    );
  }

  Iterable<Widget> _projectRows(
    BuildContext context,
    ProjectInfo project,
    List<SessionSummary> sessions,
  ) sync* {
    final matchesProject = project.name.toLowerCase().contains(_query);
    final shown = sessions
        .where(
          (session) =>
              session.project == project.id &&
              (matchesProject || session.title.toLowerCase().contains(_query)),
        )
        .toList();
    if (shown.isEmpty) return;
    yield Padding(
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 5),
      child: Row(
        children: [
          Icon(Codicons.folderOpened, size: 15, color: AppColors.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              project.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
    for (final session in shown) {
      final selected = session.id == widget.link.session?.id;
      final attention = session.status == LinkSessionStatus.needsInput;
      final running = session.status == LinkSessionStatus.running;
      yield Semantics(
        selected: selected,
        button: true,
        child: InkWell(
          onTap: () {
            widget.link.openSession(session.id);
            widget.onOpened?.call();
          },
          borderRadius: BorderRadius.circular(6),
          child: Ink(
            decoration: BoxDecoration(
              color: selected ? AppColors.hover : null,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
              child: Row(
                children: [
                  if (attention || running)
                    Icon(
                      Codicons.circleFilled,
                      size: 9,
                      color: attention ? AppColors.accent : AppColors.textMuted,
                      semanticLabel: attention
                          ? context.l10n.desktopLinkApproval
                          : null,
                    )
                  else
                    Icon(
                      Codicons.comment,
                      size: 14,
                      color: AppColors.textMuted,
                    ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      session.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: selected ? AppColors.text : AppColors.textMuted,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
  }
}

class DesktopConversationView extends StatelessWidget {
  const DesktopConversationView({
    super.key,
    required this.link,
    required this.host,
    this.onShowSidebar,
  });

  final DesktopLink link;
  final LinkedDesktop host;
  final VoidCallback? onShowSidebar;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final session = link.session;
    final title = link.state?.sessions
        .where((summary) => summary.id == session?.id)
        .firstOrNull
        ?.title;
    final status = link.connecting
        ? l10n.sidebarHostConnecting
        : link.connected
        ? l10n.desktopLinkRunningOn(host.name)
        : l10n.sidebarHostDisconnected;
    final path = link.connected
        ? switch (link.path) {
            LinkPathKind.lan => l10n.mobilePathLan,
            LinkPathKind.direct => l10n.mobilePathDirect,
            LinkPathKind.relay => l10n.mobilePathRelay,
            LinkPathKind.none => null,
          }
        : null;
    return Material(
      color: AppColors.conversationSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: AppColors.bubbleBorder()),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(
              children: [
                if (onShowSidebar != null)
                  IconButton(
                    onPressed: onShowSidebar,
                    icon: const Icon(Codicons.layoutSidebarLeft, size: 17),
                    tooltip: l10n.windowShowSidebar,
                  ),
                Expanded(
                  child: Text(
                    title ?? host.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.text,
                      fontWeight: FontWeight.w600,
                      fontSize: 16,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: AppColors.bubbleBorder()),
              ),
              child: Row(
                children: [
                  Icon(
                    Codicons.circleFilled,
                    size: 8,
                    color: link.connected
                        ? const Color(0xff61bf6b)
                        : AppColors.textFaint,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      status,
                      style: TextStyle(color: AppColors.textMuted),
                    ),
                  ),
                  if (path != null)
                    Text(path, style: TextStyle(color: AppColors.textMuted)),
                  if (!link.connected && !link.connecting)
                    IdeButton(
                      label: l10n.remoteRetry,
                      onPressed: link.reconnect,
                      secondary: true,
                    ),
                ],
              ),
            ),
          ),
          if (link.connectionError case final error?)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 3, 14, 4),
              child: Text(
                desktopLinkError(l10n, error),
                style: TextStyle(color: AppColors.textMuted),
              ),
            ),
          if (session == null)
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    link.state?.sessions.isEmpty == true
                        ? l10n.desktopLinkNoSessions
                        : l10n.desktopLinkSelectSession,
                    style: TextStyle(color: AppColors.textMuted),
                  ),
                ),
              ),
            )
          else
            Expanded(
              child: _DesktopSessionView(
                key: ObjectKey(session),
                link: link,
                session: session,
                host: host,
              ),
            ),
        ],
      ),
    );
  }
}

class _DesktopSessionView extends StatefulWidget {
  const _DesktopSessionView({
    super.key,
    required this.link,
    required this.session,
    required this.host,
  });

  final DesktopLink link;
  final DesktopSession session;
  final LinkedDesktop host;

  @override
  State<_DesktopSessionView> createState() => _DesktopSessionViewState();
}

class _DesktopSessionViewState extends State<_DesktopSessionView> {
  final _draft = TextEditingController();
  bool _sending = false;
  String? _sendId;
  String? _pendingText;
  String? _answering;
  String? _answered;
  String? _error;

  Future<void> _send() async {
    final text = _draft.text.trim();
    if (_sending || text.isEmpty || !widget.session.ready) return;
    if (_pendingText != text) {
      _sendId = encodeKey(randomBytes(16));
      _pendingText = text;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.link.send(widget.session, text, _sendId!);
      if (!mounted) return;
      if (_draft.text.trim() == text) _draft.clear();
      _pendingText = null;
      _sendId = null;
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkSendError);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _answer(String request, ApprovalDecision decision) async {
    if (_answering != null || _answered == request) return;
    setState(() {
      _answering = request;
      _error = null;
    });
    try {
      await widget.link.answer(widget.session, request, decision);
      if (mounted) setState(() => _answered = request);
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkAnswerError);
    } finally {
      if (mounted) setState(() => _answering = null);
    }
  }

  Future<void> _earlier() async {
    setState(() => _error = null);
    try {
      await widget.link.earlier();
    } on Object {
      if (mounted) {
        setState(() => _error = context.l10n.desktopLinkSessionError);
      }
    }
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final current = widget.session;
    final link = widget.link;
    final enabled = link.connected && current.ready;
    final interaction = current.interaction;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (link.sessionError != null)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Text(l10n.desktopLinkSessionError),
                IdeButton(
                  label: l10n.remoteRetry,
                  onPressed: link.retrySession,
                ),
              ],
            ),
          ),
        if (current.hasEarlier)
          Center(
            child: IdeButton(
              label: l10n.chatLoadEarlier,
              secondary: true,
              spinning: link.readingEarlier,
              onPressed: enabled && !link.readingEarlier
                  ? () => unawaited(_earlier())
                  : null,
            ),
          ),
        Expanded(
          child: current.opening && current.itemCount == 0
              ? const Center(
                  child: SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : ChatHistoryView(feed: current),
        ),
        if (interaction case {'t': 'approval', 'id': final String request}
            when _answered != request)
          _DesktopApproval(
            request: interaction,
            enabled: enabled && _answering == null,
            onAnswer: (decision) => unawaited(_answer(request, decision)),
          )
        else if (interaction case {'t': 'question'})
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Text(l10n.desktopLinkOtherInteraction(widget.host.name)),
          ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
            child: Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: AppColors.bubbleFill,
                  border: Border.all(color: AppColors.bubbleBorder()),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _draft,
                          enabled: enabled,
                          minLines: 1,
                          maxLines: 4,
                          decoration: InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            hintText: l10n.desktopLinkContinue,
                          ),
                        ),
                      ),
                      ValueListenableBuilder(
                        valueListenable: _draft,
                        builder: (context, draft, _) => IconButton.filled(
                          onPressed:
                              !enabled || _sending || draft.text.trim().isEmpty
                              ? null
                              : () => unawaited(_send()),
                          tooltip: l10n.desktopLinkSend,
                          icon: const Icon(Codicons.arrowRight, size: 16),
                          style: IconButton.styleFrom(
                            backgroundColor: IdeButtonColors.background,
                            foregroundColor: IdeButtonColors.foreground,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DesktopApproval extends StatelessWidget {
  const _DesktopApproval({
    required this.request,
    required this.enabled,
    required this.onAnswer,
  });

  final Map<String, Object?> request;
  final bool enabled;
  final ValueChanged<ApprovalDecision> onAnswer;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final preview = request['preview'];
    final details = switch (preview) {
      {'t': 'command', 'command': final String command} => command,
      {'t': 'text', 'text': final String text} => text,
      {'t': 'diff', 'path': final String path, 'lines': final List lines} => [
        path,
        for (final line in lines)
          if (line case [final int type, _, final String text])
            '${switch (type) {
              0 => '+',
              1 => '-',
              _ => ' ',
            }} $text',
      ].join('\n'),
      _ => null,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
      child: Center(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 760),
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.surface,
            border: Border.all(color: AppColors.bubbleBorder()),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Codicons.shield, size: 16, color: AppColors.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.desktopLinkApproval,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              for (final line in <String>{
                if (request['title'] case final String title
                    when title.isNotEmpty)
                  title,
                if (request['tool'] case final String tool when tool.isNotEmpty)
                  tool,
                if (request['reason'] case final String reason
                    when reason.isNotEmpty)
                  reason,
                if (preview case {'description': final String description}
                    when description.isNotEmpty)
                  description,
              })
                Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Text(
                    line,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (details != null && details.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.all(8),
                  constraints: const BoxConstraints(maxHeight: 105),
                  decoration: BoxDecoration(
                    color: AppColors.code,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      details,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                children: [
                  IdeButton(
                    label: l10n.interactionDeny,
                    secondary: true,
                    onPressed: enabled
                        ? () => onAnswer(ApprovalDecision.deny)
                        : null,
                  ),
                  IdeButton(
                    label: l10n.interactionAllowOnce,
                    onPressed: enabled
                        ? () => onAnswer(ApprovalDecision.allowOnce)
                        : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
