import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../chat/chat_history_view.dart';
import '../chat/chat_keys.dart';
import '../chat/chat_models.dart' show AssistantTextItem, ImageAttachment;
import '../chat/chat_screen.dart' show ChatScreen, ConversationColumn;
import '../chat/chat_width.dart';
import '../chat/composer/composer.dart' show ComposerSendButton;
import '../chat/composer/composer_images.dart';
import '../chat/composer/composer_picker.dart';
import '../chat/composer/composer_surface.dart';
import '../chat/composer/kernel_option_text.dart';
import '../chat/composer/qoder_factor_label.dart';
import '../chat/side_panel/file_open.dart' show FileOpenRequest;
import '../chat/floating/floating_registry.dart';
import '../chat/panels/context_usage_panel.dart';
import '../chat/panels/interaction_panel.dart';
import '../chat/panels/queue_panel.dart';
import '../chat/panels/reply_suggestion_bar.dart';
import '../chat/widgets/chat_minimap.dart';
import '../chat/widgets/context_meter.dart';
import '../chat/widgets/hover_scroll_text.dart';
import '../ide/ide_button.dart';
import '../ide/ide_hover.dart';
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/kernel_types.dart';
import '../kernel/prompt_suggestions.dart';
import '../keybindings/chat_keybindings.dart';
import '../l10n/l10n.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/workbench_theme.dart' show themeColors;
import '../workspace/chat_branch_bar.dart' show ChatBranchLabel;
import '../workspace/islands.dart';
import '../workspace/title_bar_double_click.dart';
import '../workspace/window_controls.dart';
import 'desktop_file_links.dart';
import 'desktop_link.dart';
import 'desktop_pairing_dialog.dart';
import 'desktop_quota_bar.dart';
import 'interaction_codec.dart';

class DesktopConversationView extends StatelessWidget {
  const DesktopConversationView({
    super.key,
    required this.link,
    required this.host,
    this.sidebarToggle,
    this.sidebarAtRight = false,
    this.titleBarInset = Islands.inset,
    this.titleBarEnd = 8,
    this.sidePanelToggle,
    this.onOpenInPanel,
  });

  final DesktopLink link;
  final LinkedDesktop host;
  final Widget? sidebarToggle;
  final bool sidebarAtRight;
  final double titleBarInset;
  final double titleBarEnd;

  /// At the end of the conversation's card's top row: the side panel's
  /// button, where its project's files can be browsed.
  final Widget? sidePanelToggle;

  /// Shows a file the conversation names in the side panel, in place of a
  /// dialog (see [DesktopFileLinks.onOpenInPanel]).
  final ValueChanged<FileOpenRequest>? onOpenInPanel;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final session = link.session;
    final title = link.state?.sessions
        .where((summary) => summary.id == session?.id)
        .firstOrNull
        ?.title;
    final draftProject = switch (session?.draftProject) {
      final id? =>
        link.state?.projects.where((project) => project.id == id).firstOrNull,
      null => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!WindowControls.drawsHeader)
          TitleBarDoubleClick(
            windowStart: titleBarInset >= AppMetrics.trafficLightsWidth
                ? titleBarInset
                : 0,
            child: SizedBox(
              height: AppMetrics.titleBarHeight,
              child: Padding(
                padding: EdgeInsets.only(
                  left: titleBarInset,
                  right: titleBarEnd,
                ),
                child: Row(
                  children: [
                    if (sidebarToggle case final toggle? when !sidebarAtRight)
                      TitleBarControls(child: toggle),
                    const Spacer(),
                    if (sidebarToggle case final toggle? when sidebarAtRight)
                      TitleBarControls(child: toggle),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: Island(
            color: AppColors.conversationSurface,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TitleBarDoubleClick(
                  child: SizedBox(
                    height: ChatScreen.cardHeaderHeight,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Islands.inset,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: TitleBarDragHandle(
                                child: HoverScrollText(
                                  title ??
                                      (draftProject == null
                                          ? host.name
                                          : l10n.sidebarNewAgentIn(
                                              draftProject.name,
                                            )),
                                  style: TextStyle(
                                    color: AppColors.textMuted,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (sidePanelToggle case final toggle?)
                            Padding(
                              padding: const EdgeInsets.only(left: 8),
                              child: toggle,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (link.connectionError case final error?)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Islands.inset,
                    ),
                    child: Text(
                      desktopLinkError(l10n, error),
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                      ),
                    ),
                  ),
                Expanded(
                  child: session == null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(
                              link.state?.sessions.isEmpty == true
                                  ? l10n.desktopLinkNoSessions
                                  : l10n.desktopLinkSelectSession,
                              style: TextStyle(color: AppColors.textMuted),
                            ),
                          ),
                        )
                      : _DesktopSessionView(
                          key: ObjectKey(session),
                          link: link,
                          session: session,
                          host: host,
                          onOpenInPanel: onOpenInPanel,
                        ),
                ),
              ],
            ),
          ),
        ),
        _connectionStatus(context, session),
      ],
    );
  }

  Widget _connectionStatus(BuildContext context, DesktopSession? session) {
    final l10n = context.l10n;
    final branch = link.connected && session?.ready == true
        ? session?.branch
        : null;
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
    return SizedBox(
      height: Islands.belowHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Islands.inset),
        child: DefaultTextStyle.merge(
          style: TextStyle(color: AppColors.textMuted, fontSize: 11.5),
          child: Row(
            children: [
              if (branch != null) ...[
                Expanded(
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: IdeHover(
                      message: branch,
                      child: ChatBranchLabel(label: branch),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Row(
                  mainAxisAlignment: branch == null
                      ? MainAxisAlignment.start
                      : MainAxisAlignment.end,
                  children: [
                    Icon(
                      Codicons.circleFilled,
                      size: 7,
                      color: link.connected
                          ? const Color(0xff61bf6b)
                          : AppColors.textFaint,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      fit: branch == null ? FlexFit.tight : FlexFit.loose,
                      child: Text(
                        status,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (path != null) ...[const SizedBox(width: 8), Text(path)],
                    if (!link.connected && !link.connecting)
                      IdeButton(
                        label: l10n.remoteRetry,
                        onPressed: link.reconnect,
                        secondary: true,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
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
    this.onOpenInPanel,
  });

  final DesktopLink link;
  final DesktopSession session;
  final LinkedDesktop host;
  final ValueChanged<FileOpenRequest>? onOpenInPanel;

  @override
  State<_DesktopSessionView> createState() => _DesktopSessionViewState();
}

class _DesktopSessionViewState extends State<_DesktopSessionView>
    with ChatKeyTarget<_DesktopSessionView> {
  final _draft = TextEditingController();
  final _inputFocus = FocusNode();
  late final AppLifecycleListener _lifecycle;
  late final _pasteAction = _DesktopPasteAction(_paste);
  List<ImageAttachment> _images = const [];
  bool _pasting = false;
  bool _sending = false;
  bool _choosing = false;
  bool _changingQueue = false;
  bool _contextPanelOpen = false;
  String? _sendId;
  (String, List<ImageAttachment>)? _pendingDraft;
  List<String> _pickedReplies = const [];
  AssistantTextItem? _sentSuggestionReply;
  String? _answering;
  String? _answered;
  String? _error;

  bool get _ready => widget.link.connected && widget.session.ready;
  bool get _canSend => _ready && !_sending && !_choosing && !_pasting;
  bool get _canPasteImages =>
      _ready && widget.session.acceptsImages && WindowControls.isDesktop;
  bool get _hasDraft => _draft.text.trim().isNotEmpty || _images.isNotEmpty;

  /// Pictures pasted before the host's agent was switched to one that
  /// takes none: the draft cannot go until they are removed.
  bool get _imagesRefused =>
      _images.isNotEmpty && _ready && !widget.session.acceptsImages;

  int get _imageBytes =>
      _images.fold(0, (sum, image) => sum + image.bytes.length);

  static const _sendImagesLimit =
      '${LinkLimits.sendImages ~/ (1024 * 1024)} MB';

  @override
  Object? chatContextKey(String key) => switch (key) {
    ChatContextKeys.inChat ||
    ChatContextKeys.inChatInput => _inputFocus.hasFocus,
    ChatContextKeys.inputHasText => _hasDraft,
    _ => null,
  };

  @override
  Map<String, VoidCallback> get chatCommands => {
    if (_inputFocus.hasFocus) ChatCommandIds.submit: () => unawaited(_send()),
    if (widget.session.context != null)
      ChatCommandIds.toggleContextPanel: _toggleContextPanel,
  };

  void _toggleContextPanel() {
    setState(() => _contextPanelOpen = !_contextPanelOpen);
  }

  Future<void> _paste(VoidCallback pasteText) async {
    if (_pasting) return;
    if (!_canPasteImages || _sending || _images.length >= maxComposerImages) {
      pasteText();
      return;
    }
    setState(() => _pasting = true);
    try {
      final clipboard = await WindowControls.readPasteboardImages();
      if (!mounted || !_ready) return;
      final images = await Future.wait(
        clipboard.take(maxComposerImages - _images.length).map(prepareImage),
      );
      if (!mounted || !_ready) return;
      final prepared = images.nonNulls.toList();
      if (prepared.isEmpty || !_canPasteImages) {
        pasteText();
      } else {
        // A message's pictures all go base64 in its one request.
        var room = LinkLimits.sendImages - _imageBytes;
        final fitting = <ImageAttachment>[];
        for (final image in prepared) {
          if (image.bytes.length > room) continue;
          room -= image.bytes.length;
          fitting.add(image);
        }
        _images = [..._images, ...fitting];
        _error = fitting.length < prepared.length
            ? context.l10n.desktopLinkImagesTooLarge(_sendImagesLimit)
            : null;
        _inputFocus.requestFocus();
      }
    } on PlatformException {
      if (mounted && _ready) pasteText();
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  Widget _pasteMenu(BuildContext context, EditableTextState editor) {
    if (!_canPasteImages) {
      return AdaptiveTextSelectionToolbar.editableText(
        editableTextState: editor,
      );
    }
    final items = editor.contextMenuButtonItems;
    final index = items.indexWhere(
      (item) => item.type == ContextMenuButtonType.paste,
    );
    final paste = ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      onPressed: () {
        editor.hideToolbar();
        unawaited(
          _paste(
            () => unawaited(editor.pasteText(SelectionChangedCause.toolbar)),
          ),
        );
      },
    );
    if (index < 0) {
      items.add(paste);
    } else {
      items[index] = paste;
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editor.contextMenuAnchors,
      buttonItems: items,
    );
  }

  Widget _imageAttachments() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.symmetric(horizontal: 10),
    child: Row(
      spacing: 6,
      children: [
        for (final image in _images)
          InputChip(
            key: ObjectKey(image),
            avatar: Image.memory(
              image.bytes,
              width: 20,
              height: 20,
              fit: BoxFit.cover,
            ),
            label: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 140),
              child: Text(
                image.name ?? context.l10n.agentImageUntitled,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            onDeleted: _sending
                ? null
                : () => setState(() {
                    _images = [
                      for (final other in _images)
                        if (!identical(other, image)) other,
                    ];
                    _error = null;
                  }),
          ),
      ],
    ),
  );

  Future<void> _send() async {
    if (!_hasDraft || !_canSend || _imagesRefused) return;
    final draft = (_draft.text.trim(), _images);
    final (text, images) = draft;
    final reply = widget.session.suggestedReply?.item;
    if (_pendingDraft != draft) {
      _sendId = encodeKey(randomBytes(16));
      _pendingDraft = draft;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.link.send(
        widget.session,
        text,
        _sendId!,
        suggestReplies: PromptSuggestions.current(),
        images: images,
      );
      if (!mounted) return;
      // The send can be confirmed before the next history update arrives.
      if (reply != null) _sentSuggestionReply = reply;
      if (_draft.text.trim() == text) {
        _pickedReplies = const [];
        _draft.clear();
      }
      _images = const [];
      _pendingDraft = null;
      _sendId = null;
    } on Object catch (error) {
      if (mounted) {
        setState(
          () => _error =
              error is LinkRemoteException &&
                  error.code == LinkErrors.unsupported &&
                  images.isNotEmpty
              // The host switched agents before this desktop heard of it.
              ? context.l10n.desktopLinkImagesUnsupported
              : context.l10n.desktopLinkSendError,
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _changeQueue(Future<void> Function() change) async {
    if (!_ready || _changingQueue || !widget.link.supportsQueueActions) return;
    setState(() {
      _changingQueue = true;
      _error = null;
    });
    try {
      await change();
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkQueueError);
    } finally {
      if (mounted) setState(() => _changingQueue = false);
    }
  }

  Widget _replySuggestions(TextEditingValue draft) {
    if (!_ready ||
        _sending ||
        _images.isNotEmpty ||
        !PromptSuggestions.current()) {
      return const SizedBox.shrink();
    }
    final picked = draft.text == _pickedReplies.join('\n')
        ? _pickedReplies
        : const <String>[];
    if (picked.isEmpty && draft.text.trim().isNotEmpty) {
      return const SizedBox.shrink();
    }
    final reply = widget.session.suggestedReply;
    if (reply == null || identical(reply.item, _sentSuggestionReply)) {
      return const SizedBox.shrink();
    }

    bool putIn(List<String> replies) {
      if (!_canSend ||
          _images.isNotEmpty ||
          !identical(widget.session.suggestedReply?.item, reply.item) ||
          (_draft.text.trim().isNotEmpty &&
              _draft.text != _pickedReplies.join('\n'))) {
        return false;
      }
      final text = replies.join('\n');
      _pickedReplies = replies;
      _draft.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      _inputFocus.requestFocus();
      return true;
    }

    final suggestions = reply.suggestions;
    final playKey =
        '${identityHashCode(widget.session)}\u0000${suggestions.join('\u0000')}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ReplySuggestionBar(
        key: ValueKey(playKey),
        suggestions: suggestions,
        picked: picked,
        playKey: playKey,
        onPick: (said) => putIn([said]),
        onToggle: (said) => putIn(
          picked.contains(said)
              ? [
                  for (final other in picked)
                    if (other != said) other,
                ]
              : [...picked, said],
        ),
        onSend: (said) {
          if (putIn([said])) unawaited(_send());
        },
      ),
    );
  }

  Future<void> _choose(String kind, String option, {String? model}) async {
    if (!_canSend || !widget.link.supportsChoice(kind)) return;
    setState(() {
      _choosing = true;
      _error = null;
    });
    try {
      await widget.link.choose(widget.session, kind, option, model: model);
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkChooseError);
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  Widget _picker(LinkChoice choice, {String? model}) {
    final l10n = context.l10n;
    final kind = KernelChoiceKind.values.byName(choice.kind);
    final (title, icon) = switch (kind) {
      KernelChoiceKind.mode => (
        l10n.composerSetMode,
        Icons.all_inclusive_rounded,
      ),
      KernelChoiceKind.permission => (
        l10n.desktopLinkPermissions,
        Codicons.shield,
      ),
      KernelChoiceKind.model => (l10n.composerPickModel, Codicons.sparkle),
      _ => (l10n.composerSettingEffort, Icons.speed_rounded),
    };
    KernelOption convert(LinkOption option) {
      final value = KernelOption(
        option.id,
        option.label,
        switch ((kind, option.id)) {
          (KernelChoiceKind.mode, 'ask') => Icons.chat_bubble_outline_rounded,
          (KernelChoiceKind.mode, 'plan') => Icons.checklist_rounded,
          _ => icon,
        },
        option.description,
        caution: option.caution,
        group: switch (option.group) {
          final id? => KernelOptionGroup(id, option.groupLabel ?? id),
          null => null,
        },
      );
      return localizedKernelOption(l10n, choice.kernel ?? '', kind, value);
    }

    final options = choice.options.map(convert).toList();
    final selected = options.where((o) => o.id == choice.selected).firstOrNull;
    final isModel = kind == KernelChoiceKind.model;
    final factors = {
      if (isModel)
        for (final option in choice.options) option.id: ?option.qoderFactor,
    };
    // Keep the menu's overlay under its own node in the accessibility tree.
    return Semantics(
      key: ValueKey(kind),
      container: true,
      child: ComposerPicker(
        options: options,
        selected: selected ?? KernelOption('', title, icon, ''),
        label: kind == KernelChoiceKind.effort && selected != null
            ? '$title · ${selected.label}'
            : null,
        describes: !isModel,
        rowAccessory: factors.isEmpty
            ? null
            : (option) => switch (factors[option.id]) {
                final factor? => QoderFactorLabel(factor),
                _ => null,
              },
        onOpened: !isModel
            ? null
            : () => unawaited(
                widget.link
                    .refreshQoderModels(widget.session)
                    .catchError((_) {}),
              ),
        emphasized: kind == KernelChoiceKind.mode,
        title: kind == KernelChoiceKind.permission ? title : null,
        menuWidth: kind == KernelChoiceKind.permission ? 290 : 248,
        focusNode: _inputFocus,
        searchPlaceholder: kind == KernelChoiceKind.model
            ? l10n.modelsSearch
            : null,
        onSelected: (option) =>
            unawaited(_choose(choice.kind, option.id, model: model)),
      ),
    );
  }

  Future<void> _answer(String request, InteractionAnswer answer) async {
    bool stillAsked() => widget.session.interaction?['id'] == request;
    if (!mounted ||
        !_ready ||
        _answering != null ||
        _answered == request ||
        !stillAsked()) {
      return;
    }
    setState(() {
      _answering = request;
      _error = null;
    });
    try {
      await widget.link.answer(widget.session, request, answer);
      if (mounted && stillAsked()) _answered = request;
    } on Object {
      if (mounted && stillAsked()) _error = context.l10n.desktopLinkAnswerError;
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
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: () => setState(() {}));
  }

  @override
  void didUpdateWidget(covariant _DesktopSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_answered != widget.session.interaction?['id']) _answered = null;
  }

  void _markVisibleSeen(DesktopSession current) {
    final token = current.pendingReadToken;
    if (!_ready || token == null) return;
    final binding = WidgetsBinding.instance;
    bool foreground() => switch (binding.lifecycleState) {
      null || AppLifecycleState.resumed => true,
      _ => false,
    };
    if (!foreground()) return;
    binding.addPostFrameCallback((_) {
      if (mounted && foreground()) widget.link.markSeen(current, token);
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _draft.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ChatWidth.current, ChatMinimap.enabled]),
    builder: (context, _) => _buildSession(context),
  );

  Widget _buildSession(BuildContext context) {
    final l10n = context.l10n;
    final current = widget.session;
    _markVisibleSeen(current);
    final width = ChatWidth.current.value;
    final link = widget.link;
    final enabled = _ready;
    final queueActions = enabled && link.supportsQueueActions;
    final interaction = current.interaction;
    final question = link.supportsQuestionAnswers
        ? InteractionCodec.decodeQuestion(interaction)
        : null;
    final canAnswer = enabled && _answering == null;
    final usage = current.context;
    LinkChoice? choice(String kind) => switch (current.choice(kind)) {
      final choice?
          when link.supportsChoice(kind) && choice.options.isNotEmpty =>
        choice,
      _ => null,
    };
    final mode = choice('mode');
    final permission = choice('permission');
    final model = choice('model');
    final effort = choice('effort');
    final project = link.projectOf(current);
    final history = ChatHistoryView(
      feed: current,
      underTitle: true,
      maxContentWidth: width,
      minimap: ChatMinimap.enabled.value,
    );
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
              : enabled && project != null && link.supportsFilePreview
              ? DesktopFileLinks(
                  link: link,
                  session: current,
                  project: project,
                  onOpenInPanel: widget.onOpenInPanel,
                  child: history,
                )
              : history,
        ),
        ConversationColumn(
          maxWidth: width,
          minimap: false,
          inset: Islands.inset,
          bottom: Islands.inset,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ValueListenableBuilder(
                valueListenable: _draft,
                builder: (context, draft, _) => _replySuggestions(draft),
              ),
              if (interaction case {'t': 'approval', 'id': final String request}
                  when _answered != request)
                _DesktopApproval(
                  request: interaction,
                  enabled: canAnswer,
                  onAnswer: (decision) =>
                      unawaited(_answer(request, ApprovalAnswer(decision))),
                )
              else if (question != null && _answered != question.id)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: ExcludeFocus(
                    excluding: !canAnswer,
                    child: IgnorePointer(
                      ignoring: !canAnswer,
                      child: InteractionPanel(
                        key: ValueKey(question.id),
                        request: question,
                        onAnswer: (answer) =>
                            unawaited(_answer(question.id, answer)),
                      ),
                    ),
                  ),
                )
              else if (question == null && interaction?['t'] == 'question')
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  child: Text(
                    l10n.desktopLinkOtherInteraction(widget.host.name),
                  ),
                ),
              if ((_imagesRefused ? l10n.desktopLinkImagesUnsupported : _error)
                  case final error?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
                  child: Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (_contextPanelOpen && usage != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: ContextUsagePanel(
                    usage: usage,
                    onClose: _toggleContextPanel,
                  ),
                ),
              if (current.queued.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: QueuePanel(
                    messages: current.queued,
                    enabled: !_changingQueue,
                    onMove: queueActions
                        ? (id, index) => unawaited(
                            _changeQueue(
                              () => link.moveQueued(current, id, index),
                            ),
                          )
                        : null,
                    onSendNow: queueActions
                        ? (id) => unawaited(
                            _changeQueue(() => link.sendQueuedNow(current, id)),
                          )
                        : null,
                    onRemove: queueActions
                        ? (id) => unawaited(
                            _changeQueue(() async {
                              final cancelled = await link.cancelQueued(
                                current,
                                id,
                              );
                              if (!cancelled &&
                                  mounted &&
                                  current.queued.any((row) => row.$1 == id)) {
                                setState(
                                  () => _error =
                                      context.l10n.desktopLinkQueueError,
                                );
                              }
                            }),
                          )
                        : null,
                  ),
                ),
              ListenableBuilder(
                listenable: _inputFocus,
                builder: (context, child) => Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onKeyEvent: (_, event) {
                    if (ChatKeys.isComposing) return KeyEventResult.ignored;
                    if (ChatKeys.isHandled(event)) {
                      return KeyEventResult.handled;
                    }
                    return FloatingRegistry.handleKey(event) ??
                        ChatKeys.dispatch(event) ??
                        KeyEventResult.ignored;
                  },
                  child: ComposerSurface(
                    focused: _inputFocus.hasFocus,
                    child: child!,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Actions(
                      actions: {
                        if (_canPasteImages) PasteTextIntent: _pasteAction,
                      },
                      child: TextField(
                        controller: _draft,
                        focusNode: _inputFocus,
                        enabled: enabled,
                        contextMenuBuilder: _pasteMenu,
                        minLines: 2,
                        maxLines: 4,
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 13.5,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          contentPadding: const EdgeInsets.fromLTRB(
                            12,
                            10,
                            12,
                            6,
                          ),
                          border: InputBorder.none,
                          hintText: current.draftProject == null
                              ? l10n.desktopLinkContinue
                              : l10n.desktopLinkFirstMessage,
                          hintStyle: TextStyle(
                            color:
                                themeColors['agentsChatInput.placeholderForeground'],
                          ),
                        ),
                      ),
                    ),
                    if (_images.isNotEmpty) _imageAttachments(),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: IgnorePointer(
                              ignoring: !_canSend,
                              child: ExcludeFocus(
                                excluding: !_canSend,
                                child: Wrap(
                                  spacing: 2,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    if (mode != null) _picker(mode),
                                    if (permission != null) _picker(permission),
                                    if (model != null) _picker(model),
                                    if (model?.selected case final id?
                                        when effort != null)
                                      _picker(effort, model: id),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (usage != null) ...[
                            ContextMeter(
                              usage: usage,
                              active: _contextPanelOpen,
                              labeled: true,
                              tooltip: ChatKeys.titleWithKey(
                                l10n.composerContextUsage,
                                ChatCommandIds.toggleContextPanel,
                                const {ChatContextKeys.inChat: true},
                              ),
                              onTap: _toggleContextPanel,
                            ),
                            const SizedBox(width: 2),
                          ],
                          ValueListenableBuilder(
                            valueListenable: _draft,
                            builder: (context, _, _) => ComposerSendButton(
                              enabled: _canSend && _hasDraft && !_imagesRefused,
                              onSend: () => unawaited(_send()),
                              tooltip: ChatKeys.titleWithKey(
                                l10n.desktopLinkSend,
                                ChatCommandIds.submit,
                                const {
                                  ChatContextKeys.inChatInput: true,
                                  ChatContextKeys.inputHasText: true,
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (current.quota case final snapshot? when enabled)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: DesktopQuotaBar(
                      key: ValueKey(current.choice('model')?.selected),
                      snapshot: snapshot,
                      onRefresh: () => link.refreshQuota(current),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Lets the text field handle normal text pastes (selection, undo, IME),
/// including when the clipboard has no image we can attach.
class _DesktopPasteAction extends ContextAction<PasteTextIntent> {
  _DesktopPasteAction(this.paste);

  final Future<void> Function(VoidCallback pasteText) paste;

  @override
  void invoke(PasteTextIntent intent, [BuildContext? context]) {
    // EditableText's fallback is only exposed while this action is invoked.
    final fallback = callingAction;
    unawaited(
      paste(() {
        if (fallback != null) {
          const ActionDispatcher().invokeAction(fallback, intent, context);
        }
      }),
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
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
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
                child: Text(line, maxLines: 3, overflow: TextOverflow.ellipsis),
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
    );
  }
}
