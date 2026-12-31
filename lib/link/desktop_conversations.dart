import 'dart:async';
import 'dart:math' as math;

import 'package:bao_link/bao_link.dart';
import 'package:bao_markdown/bao_markdown.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show KeyUpEvent, PlatformException;
import 'package:path/path.dart' as p;

import '../base/mouse_navigation.dart';
import '../chat/agent_view.dart' show SubagentHeader;
import '../chat/chat_feed.dart' show SubagentFeed;
import '../chat/chat_history_view.dart';
import '../chat/chat_keys.dart';
import '../chat/chat_models.dart'
    show
        AgentItem,
        AssistantTextItem,
        FileChange,
        ImageAttachment,
        UserMessageItem,
        imageReference,
        imageReferencePattern;
import '../chat/chat_screen.dart' show ChatScreen, ConversationColumn;
import '../chat/chat_session.dart' show ComposerMessage, ModelSettingChoice;
import '../chat/chat_width.dart';
import '../chat/composer/composer.dart' show ComposerSendButton;
import '../chat/composer/composer_context_menu.dart';
import '../chat/composer/composer_controller.dart';
import '../chat/composer/composer_draft.dart' show ComposerDraft;
import '../chat/composer/composer_embeds.dart';
import '../chat/composer/composer_files.dart'
    show ComposerFile, PastedText, codeAppendix, fileReferenceText;
import '../chat/composer/composer_images.dart';
import '../chat/composer/composer_mock_data.dart'
    show Suggestion, SuggestionKind;
import '../chat/composer/composer_picker.dart';
import '../chat/composer/composer_surface.dart';
import '../chat/composer/file_drop.dart';
import '../chat/composer/kernel_option_text.dart';
import '../chat/composer/suggestion_menu.dart';
import '../chat/side_panel/file_open.dart' show FileOpenRequest;
import '../chat/floating/floating_registry.dart';
import '../chat/panels/activity_strip.dart';
import '../chat/panels/context_usage_panel.dart';
import '../chat/panels/goal_panel.dart';
import '../chat/panels/interaction_panel.dart';
import '../chat/panels/mcp_servers_panel.dart';
import '../chat/panels/queue_panel.dart';
import '../chat/panels/reply_suggestion_bar.dart';
import '../chat/panels/todo_panel.dart';
import '../chat/todo_board.dart';
import '../chat/widgets/chat_minimap.dart';
import '../chat/widgets/context_meter.dart';
import '../chat/widgets/hover_scroll_text.dart';
import '../chat/widgets/plan_start.dart';
import '../ide/ide_button.dart';
import '../ide/ide_dialog.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_quick_open.dart' show scoreFilePath;
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/kernel_types.dart';
import '../kernel/prompt_suggestions.dart';
import '../keybindings/chat_keybindings.dart';
import '../l10n/l10n.dart';
import '../orchestrator/orchestrator_board.dart' show orchestratorModeId;
import '../orchestrator/ui/orchestrator_running_bar.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/workbench_theme.dart' show themeColors;
import '../workspace/islands.dart';
import '../workspace/title_bar_double_click.dart';
import '../workspace/window_controls.dart';
import 'desktop_file_links.dart';
import 'desktop_link.dart';
import 'desktop_pairing_dialog.dart';
import 'desktop_quota_bar.dart';
import 'desktop_uploads.dart';
import 'interaction_codec.dart';

class DesktopConversationView extends StatelessWidget {
  const DesktopConversationView({
    super.key,
    required this.link,
    required this.host,
    this.sidePanelToggle,
    this.onOpenInPanel,
    this.onOpenTask,
    this.onOpenOrchestrator,
  });

  final DesktopLink link;
  final LinkedDesktop host;

  /// At the end of the conversation's card's top row: the side panel's
  /// button, where its project's files can be browsed.
  final Widget? sidePanelToggle;

  /// Shows a file the conversation names in the side panel, in place of a
  /// dialog (see [DesktopFileLinks.onOpenInPanel]).
  final ValueChanged<FileOpenRequest>? onOpenInPanel;

  /// Shows a background command's output (by its task's id) in the side
  /// panel.
  final ValueChanged<String>? onOpenTask;

  /// Shows the conversation's orchestrator board in the side panel.
  final VoidCallback? onOpenOrchestrator;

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
                                      session?.memberName ??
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
                          onOpenTask: onOpenTask,
                          onOpenOrchestrator: onOpenOrchestrator,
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
                      child: _BranchLabel(branch),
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
    this.onOpenTask,
    this.onOpenOrchestrator,
  });

  final DesktopLink link;
  final DesktopSession session;
  final LinkedDesktop host;
  final ValueChanged<FileOpenRequest>? onOpenInPanel;
  final ValueChanged<String>? onOpenTask;
  final VoidCallback? onOpenOrchestrator;

  @override
  State<_DesktopSessionView> createState() => _DesktopSessionViewState();
}

class _DesktopSessionViewState extends State<_DesktopSessionView>
    with ChatKeyTarget<_DesktopSessionView> {
  final _draft = _LinkedDraft();
  final _inputFocus = FocusNode();
  final _historyKey = GlobalKey();
  final _agents = <({SubagentFeed feed, GlobalKey key, FocusNode back})>[];
  Future<List<Suggestion>>? _references;
  (String, UserMessageItem)? _queueEdit;
  final _keyScope = FocusNode(
    debugLabel: 'Linked chat',
    canRequestFocus: false,
    skipTraversal: true,
  );
  late final AppLifecycleListener _lifecycle;
  late final LinkedDraft _saved;
  List<ImageAttachment> get _images => _draft.images;
  int _imageCount = 0;
  bool _pasting = false;
  bool get _sending => _saved.sending;
  bool _choosing = false;
  bool _changingQueue = false;
  bool _contextPanelOpen = false;
  bool _mcpPanelOpen = false;
  final _modePickerKey = GlobalKey<ComposerPickerState>();
  final _modelPickerKey = GlobalKey<ComposerPickerState>();
  List<String> _pickedReplies = const [];
  AssistantTextItem? _sentSuggestionReply;
  String? _answering;
  String? _answered;
  String? _error;
  bool _stopping = false;
  bool _changingFiles = false;
  int _uploading = 0;
  bool _dropOver = false;
  late final _drop = _UploadDrop(this);

  /// The files the draft names (`@path`), by the paths the host takes.
  Set<String> get _mentions => _saved.mentions;

  /// The `@` or `/` being typed: where it is in the draft, what follows it,
  /// and which it is.
  ({int start, String query, SuggestionKind kind})? _trigger;
  List<SuggestionMatch> _matches = const [];
  int _highlighted = 0;
  int _ranking = 0;
  Timer? _rankLater;

  /// A command trigger dismissed with Escape: its anchor, until the trigger
  /// moves to another one or goes.
  ({int start, SuggestionKind kind})? _dismissed;

  /// The session's commands as suggestions, kept while its list is the same
  /// and the app's own among them.
  List<LinkCommand>? _commandSource;
  (bool, bool) _ownCommands = (false, false);
  List<Suggestion> _commandSuggestions = const [];

  bool get _ready => widget.link.connected && widget.session.ready;
  bool get _controls => _ready && widget.link.supportsControls;
  bool get _canSend =>
      _ready && !_sending && !_choosing && !_pasting && _uploading == 0;
  bool get _canStop =>
      _controls &&
      (widget.session.isStreaming || widget.session.orchestratorMembers > 0);
  bool get _canUpload =>
      _controls &&
      canUpload &&
      WindowControls.isDesktop &&
      widget.link.projectOf(widget.session) != null;
  bool get _menuShown => _trigger != null && _matches.isNotEmpty;
  bool get _canPasteImages =>
      _ready && widget.session.acceptsImages && WindowControls.isDesktop;
  bool get _hasDraft => _draft.text.trim().isNotEmpty || _images.isNotEmpty;

  /// Pictures pasted before the host's agent was switched to one that
  /// takes none: the draft cannot go until they are removed.
  bool get _imagesRefused =>
      _images.isNotEmpty && _ready && !widget.session.acceptsImages;

  int get _lastImageNumber {
    final session = widget.session;
    final messages = [
      for (var i = 0; i < session.itemCount; i++)
        if (session.itemAt(i) case final UserMessageItem message) message,
      for (final (_, message) in session.queued) message,
    ];
    var last = 0;
    for (final message in messages) {
      for (final image in message.images) {
        last = math.max(last, image.number ?? 0);
      }
      for (final match in imageReferencePattern.allMatches(message.text)) {
        last = math.max(last, int.tryParse(match[1]!) ?? 0);
      }
    }
    return last;
  }

  @override
  bool get chatComposing => _draft.isComposing;

  String? get _approvalId => switch (widget.session.interaction) {
    {'t': 'approval', 'id': final String request} => request,
    _ => null,
  };

  @override
  Object? chatContextKey(String key) => switch (key) {
    ChatContextKeys.inChat => _keyScope.hasFocus,
    ChatContextKeys.subagentVisible => _agents.isNotEmpty,
    ChatContextKeys.asideVisible =>
      widget.session.memberOf != null && _agents.isEmpty,
    ChatContextKeys.inChatInput => _inputFocus.hasFocus,
    // Don't let Ctrl+Enter submit while an approval is being acknowledged.
    ChatContextKeys.hasToolConfirmation => _approvalId != null,
    ChatContextKeys.inputHasText => _hasDraft,
    ChatContextKeys.requestInProgress => _canStop,
    ChatContextKeys.suggestWidgetVisible => _menuShown,
    _ => null,
  };

  @override
  Map<String, VoidCallback> get chatCommands {
    if (_agents.isNotEmpty) {
      return {
        ChatCommandIds.find: () => ChatHistoryView.find(_agents.last.key),
        ChatCommandIds.closeSubagent: () => _backTo(_agents.length - 1),
      };
    }
    final approval = _queueEdit == null ? _approvalId : null;
    return {
      ChatCommandIds.find: () => ChatHistoryView.find(_historyKey),
      if (widget.session.memberOf != null)
        ChatCommandIds.closeSubagent: _toCoordinator,
      if (approval != null &&
          _ready &&
          _answering == null &&
          _answered != approval) ...{
        ChatCommandIds.acceptTool: () => unawaited(
          _answer(approval, const ApprovalAnswer(ApprovalDecision.allowOnce)),
        ),
        ChatCommandIds.skipTool: () => unawaited(
          _answer(approval, const ApprovalAnswer(ApprovalDecision.deny)),
        ),
      },
      if (_inputFocus.hasFocus) ChatCommandIds.submit: () => unawaited(_send()),
      if (widget.session.context != null)
        ChatCommandIds.toggleContextPanel: _toggleContextPanel,
      if (_canStop) ChatCommandIds.cancel: () => unawaited(_stop()),
      if (_canUpload && WindowControls.canPickFiles)
        ChatCommandIds.attachContext: () => unawaited(_attach()),
      // The pickers as they are shown, and deaf as their buttons are.
      if (_canSend) ...{
        if (_modePickerKey.currentState case final picker?) ...{
          ChatCommandIds.openModePicker: picker.toggle,
          ChatCommandIds.nextMode: _nextMode,
        },
        if (_modelPickerKey.currentState case final picker?)
          ChatCommandIds.openModelPicker: picker.toggle,
      },
      if (_menuShown) ...{
        ChatCommandIds.selectNextSuggestion: () => _moveHighlight(1),
        ChatCommandIds.selectPrevSuggestion: () => _moveHighlight(-1),
        ChatCommandIds.acceptSelectedSuggestion: () =>
            _acceptMatch(_highlighted),
        ChatCommandIds.hideSuggestWidget: _closeMenu,
      },
    };
  }

  void _openAgent(AgentItem agent, {List<String>? path}) {
    final id = agent.id;
    if (id == null) return;
    final target = path ?? [...?_agents.lastOrNull?.feed.path, id];
    setState(() {
      for (var i = _agents.length; i < target.length; i++) {
        _agents.add((
          feed: SubagentFeed(widget.session, target.take(i + 1).toList()),
          key: GlobalKey(),
          back: FocusNode(),
        ));
      }
    });
    _focusVisibleLayer();
  }

  /// Back to the conversation whose member this one is.
  void _toCoordinator() {
    if (widget.session.memberOf case final id?) widget.link.openSession(id);
  }

  /// [conversation] under the way back to its coordinator, as here.
  Widget _withBack(Widget conversation, double width) {
    final coordinator = widget.session.memberOf;
    if (coordinator == null) return conversation;
    final title = widget.link.state?.sessions
        .where((summary) => summary.id == coordinator)
        .firstOrNull
        ?.title;
    return MouseNavigation(
      onBack: () {
        if (_agents.isNotEmpty) return false;
        _toCoordinator();
        return true;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SubagentHeader(
            trail: const [],
            backText: title ?? widget.host.name,
            onBack: (_) => _toCoordinator(),
            maxContentWidth: width,
          ),
          Expanded(child: conversation),
        ],
      ),
    );
  }

  void _focusVisibleLayer() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) (_agents.lastOrNull?.back ?? _inputFocus).requestFocus();
    });
  }

  void _backTo(int depth) {
    if (depth < 0 || depth >= _agents.length) return;
    setState(() {
      while (_agents.length > depth) {
        final layer = _agents.removeLast();
        layer.feed.dispose();
        layer.back.dispose();
      }
    });
    _focusVisibleLayer();
  }

  void _quote(String text) {
    if (text.trim().isEmpty) return;
    _draft.insertTags([
      ComposerPastedTextEmbed.of(
        PastedText(number: _draft.nextQuoteNumber, text: text, quoted: true),
      ),
    ], at: _draft.length);
    _inputFocus.requestFocus();
    setState(() {});
  }

  /// The mode after the one picked, Orchestrator Mode (listed last by the
  /// host) among them, as the composer goes round them.
  void _nextMode() {
    final modes = widget.session.choice('mode');
    if (modes == null || modes.options.isEmpty) return;
    final at = modes.options.indexWhere((o) => o.id == modes.selected);
    unawaited(
      _choose('mode', modes.options[(at + 1) % modes.options.length].id),
    );
  }

  void _toggleContextPanel() {
    setState(() {
      _contextPanelOpen = !_contextPanelOpen;
      if (_contextPanelOpen) _mcpPanelOpen = false;
    });
  }

  void _openMcpPanel() {
    setState(() {
      _mcpPanelOpen = true;
      _contextPanelOpen = false;
    });
    unawaited(_mcp('refresh'));
  }

  Future<void> _mcp(String action, [String? server]) async {
    setState(() => _error = null);
    try {
      await widget.link.mcp(widget.session, action, server);
    } on Object catch (error) {
      if (mounted) setState(() => _error = _failureText(error));
    }
  }

  /// Signing in opens a browser on the computer the server runs on.
  Future<void> _signInMcpServer(McpServer server) => showIdeDialog(
    context,
    message: context.l10n.desktopLinkMcpSignIn(server.name, widget.host.name),
    buttons: [context.l10n.commonOk],
    cancel: null,
    type: IdeDialogType.info,
  );

  Future<bool> _paste() async {
    if (_pasting) return true;
    if (!_canPasteImages || _sending) return false;
    setState(() => _pasting = true);
    try {
      final images = await _draft.clipboardImages();
      if (!mounted || !_ready) return true;
      if (images.isEmpty || !_canPasteImages) return false;
      final omitted = _draft.insertImages(
        images,
        afterNumber: _lastImageNumber,
      );
      _error = omitted ? _imageLimitMessage(context) : null;
      _inputFocus.requestFocus();
      return true;
    } on PlatformException {
      return !mounted || !_ready;
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  Future<void> _send() async {
    if (!_hasDraft || !_canSend || _imagesRefused) return;
    final text = _draft.plainText.trim();
    final images = _images;
    if (widget.link.supportsConversationActions && _intercept(text)) return;
    final reply = widget.session.suggestedReply?.item;
    setState(() {
      _error = null;
      widget.session.failure = null;
    });
    try {
      await _saved.send(
        (id) => widget.link.send(
          widget.session,
          text + codeAppendix(_draft.quotes),
          id,
          suggestReplies: PromptSuggestions.current(),
          images: images,
          stashes: _draft.stashIds,
          mentions: _mentionsIn(text),
        ),
      );
      if (mounted && reply != null) _sentSuggestionReply = reply;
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
    }
  }

  /// The files [text] still names.
  List<String> _mentionsIn(String text) => [
    for (final path in _mentions)
      if (text.contains(fileReferenceText(path))) path,
  ];

  /// What follows the app's own [command] at the start of [text]; null when
  /// it does not start with it.
  static String? _argumentOf(String text, String command) =>
      text.startsWith(RegExp('^/$command(\\s|\$)'))
      ? text.substring(command.length + 1).trim()
      : null;

  /// Takes `/btw`, `/fork` and `/mcp`, the app's own and not the agent's, as
  /// the composer here does (see [ChatScreen]): true when [text] was one.
  bool _intercept(String text) {
    // A member's conversation takes none of them: said, not sent to its
    // agent as a message.
    if (widget.link.isHiddenMember(widget.session)) {
      final own = [
        ComposerDraft.asideCommand,
        ComposerDraft.forkCommand,
        _mcpCommand,
      ].any((command) => _argumentOf(text, command) != null);
      if (own) {
        setState(() => _error = context.l10n.desktopLinkActionUnsupported);
      }
      return own;
    }
    if (widget.session.mcpServers?.isNotEmpty == true &&
        _argumentOf(text, _mcpCommand) != null) {
      _draft.clear();
      _openMcpPanel();
      return true;
    }
    for (final command in const [
      ComposerDraft.asideCommand,
      ComposerDraft.forkCommand,
    ]) {
      if (_argumentOf(text, command) case final argument?) {
        unawaited(_branch(command, argument, mentions: _mentionsIn(text)));
        return true;
      }
    }
    return false;
  }

  /// `/btw` or `/fork`. The draft stays as typed until the host has made the
  /// copy, so that it is still there when it could not.
  Future<void> _branch(
    String command,
    String argument, {
    required List<String> mentions,
  }) async {
    final current = widget.session;
    final forks = command == ComposerDraft.forkCommand;
    final text = argument + codeAppendix(_draft.quotes);
    final images = _images;
    // `/btw` alone asks nothing.
    if (!forks && text.isEmpty && images.isEmpty && mentions.isEmpty) {
      _draft.clear();
      return;
    }
    if (forks && !current.canFork) {
      setState(() => _error = context.l10n.forkUnavailable);
      return;
    }
    final stashes = _draft.stashIds;
    setState(() {
      _error = null;
      current.failure = null;
    });
    try {
      await _saved.send(
        (_) => forks
            ? widget.link.fork(
                current,
                text: text,
                images: images,
                mentions: mentions,
                stashes: stashes,
              )
            : widget.link.aside(
                current,
                text: text,
                images: images,
                mentions: mentions,
                stashes: stashes,
              ),
      );
    } on Object catch (error) {
      if (!mounted) return;
      final l10n = context.l10n;
      setState(
        () => _error = switch (error) {
          LinkRemoteException(code: 'failed') => l10n.forkFailed,
          LinkRemoteException(code: LinkErrors.unsupported)
              when images.isNotEmpty && !current.acceptsImages =>
            l10n.desktopLinkImagesUnsupported,
          LinkRemoteException(code: LinkErrors.unsupported) when forks =>
            l10n.forkUnavailable,
          _ => _failureText(error),
        },
      );
    }
  }

  void _sendFinished() {
    if (_saved.text.isEmpty) {
      _pickedReplies = const [];
      _draft.clear();
    }
    _takePutBack();
    setState(() {});
  }

  /// Puts a message the conversation was taken back to before after what is
  /// typed.
  void _takePutBack() {
    for (final message in _saved.takePutBack()) {
      _draft.insertMessage(message.text, message.images);
      _inputFocus.requestFocus();
    }
  }

  /// Stops the host's turn, once asked when tasks run in the background or
  /// orchestrator members are at work: they stop with it, as here.
  Future<void> _stop() async {
    final current = widget.session;
    if (!_canStop || _stopping) return;
    // With its turn over, its members stop alone.
    final background = current.isStreaming ? current.runningTasks.length : 0;
    final members = current.orchestratorMembers;
    if (background > 0 || members > 0) {
      final l10n = context.l10n;
      final choice = await showIdeDialog(
        context,
        message: members > 0
            ? l10n.stopConfirmOrchestratorMessage
            : l10n.stopConfirmMessage,
        detail: switch ((members, background)) {
          (0, _) => l10n.stopConfirmDetail(background),
          (_, 0) => l10n.stopConfirmOrchestratorDetail(members),
          _ => l10n.stopConfirmOrchestratorAndBackgroundDetail(
            members,
            background,
          ),
        },
        buttons: [
          members > 0 ? l10n.stopConfirmOrchestratorStop : l10n.stopConfirmStop,
        ],
        type: IdeDialogType.question,
      );
      if (choice != 0 || !mounted || !_canStop) return;
    }
    setState(() {
      _stopping = true;
      _error = null;
    });
    try {
      await widget.link.stop(current);
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkStopError);
    } finally {
      if (mounted) setState(() => _stopping = false);
    }
  }

  Future<void> _stopTask(KernelTask task) async {
    setState(() => _error = null);
    try {
      await widget.link.stopTask(widget.session, task.id);
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkStopError);
    }
  }

  /// Keeps or undoes what the agent changed in the files, by [change].
  Future<void> _changeFiles(Future<void> Function() change) async {
    if (!_controls || _changingFiles) return;
    setState(() {
      _changingFiles = true;
      _error = null;
    });
    try {
      await change();
    } on Object {
      if (mounted) {
        setState(() => _error = context.l10n.desktopLinkChangesError);
      }
    } finally {
      if (mounted) setState(() => _changingFiles = false);
    }
  }

  /// Files from other apps are over the composer, or no longer.
  void _dragOver(bool over) {
    if (_dropOver != over) setState(() => _dropOver = over);
  }

  static List<String> _wirePaths(List<FileChange> files) => [
    for (final file in files)
      if (file is LinkedFileChange) file.wire,
  ];

  /// Asks for files (the system's open panel) and sends them.
  Future<void> _attach() async {
    if (!_canUpload) return;
    final files = await WindowControls.pickFiles();
    if (!mounted || files.isEmpty) return;
    await _upload(files);
  }

  /// Sends [files] to the host, where the agent reads them, and names them
  /// in the draft.
  Future<void> _upload(List<ComposerFile> files) async {
    final current = widget.session;
    if (!_canUpload) return;
    setState(() {
      _uploading++;
      _error = null;
    });
    try {
      for (final file in files) {
        if (file.directory) continue;
        final read = await readUpload(file.path);
        if (read == null) continue;
        final path = await widget.link.upload(
          current,
          file.name,
          read.size,
          read.bytes,
        );
        if (!mounted) return;
        _insertMention(path);
      }
    } on Object {
      if (mounted) setState(() => _error = context.l10n.desktopLinkUploadError);
    } finally {
      if (mounted) setState(() => _uploading--);
    }
  }

  /// Puts [inserted] in place of [range], closing the menu and keeping the
  /// focus in the draft.
  void _replaceDraft(TextRange range, String inserted) {
    _rankLater?.cancel();
    _ranking++;
    _trigger = null;
    _dismissed = null;
    _matches = const [];
    _draft
      ..breakUndo()
      ..replace(range.start, range.end, inserted)
      ..breakUndo();
    _inputFocus.requestFocus();
    setState(() {});
  }

  /// Names [path] in the draft (`@path`), in place of [replace] or of what
  /// is selected.
  void _insertMention(String path, {TextRange? replace}) {
    final text = _draft.text;
    final selection = _draft.selection;
    final range =
        replace ?? TextRange(start: selection.start, end: selection.end);
    final before = text.substring(0, range.start);
    final gap = before.isEmpty || before.endsWith(' ') || before.endsWith('\n')
        ? ''
        : ' ';
    _mentions.add(path);
    _replaceDraft(range, '$gap${fileReferenceText(path)} ');
  }

  /// Host commands, conversations and stashes are tags, not file paths.
  void _insertToken(Suggestion suggestion, TextRange replace) {
    final token = ComposerTokenEmbed.fromSuggestion(suggestion);
    _replaceDraft(replace, '${token.atom} ');
  }

  static final _mentionTrigger = RegExp(r'(?:^|\s)@([^\s@"]*)$');
  static final _commandTrigger = RegExp(r'(?:^|\s)/([^\s/]*)$');

  /// A space, a line's end, or a tag's either end: where a query starts or
  /// ends.
  static bool _isBoundary(String char) =>
      char.trim().isEmpty || char == MdAtoms.open || char == MdAtoms.close;

  static const _mcpCommand = 'mcp';

  /// The session's slash commands as suggestions, after the app's own where
  /// its host takes them (see [_intercept]).
  List<Suggestion> _commandSuggestionsOf() {
    final commands = widget.session.commands;
    final actions =
        widget.link.supportsConversationActions &&
        !widget.link.isHiddenMember(widget.session);
    final own = (
      actions,
      actions && widget.session.mcpServers?.isNotEmpty == true,
    );
    if (!identical(commands, _commandSource) || own != _ownCommands) {
      _commandSource = commands;
      _ownCommands = own;
      final (branches, mcp) = own;
      _commandSuggestions = [
        if (branches) ...[
          Suggestion(
            kind: SuggestionKind.command,
            label: ComposerDraft.asideCommand,
            detail: context.l10n.btwCommandDetail,
            icon: Codicons.commentDiscussion,
          ),
          Suggestion(
            kind: SuggestionKind.command,
            label: ComposerDraft.forkCommand,
            detail: context.l10n.forkCommandDetail,
            icon: Codicons.repoForked,
          ),
        ],
        if (mcp)
          Suggestion(
            kind: SuggestionKind.command,
            label: _mcpCommand,
            detail: context.l10n.mcpServers,
            icon: Codicons.server,
          ),
        for (final command in commands)
          if (command.name.isNotEmpty &&
              (!branches ||
                  command.name != ComposerDraft.asideCommand &&
                      command.name != ComposerDraft.forkCommand) &&
              (!mcp || command.name != _mcpCommand))
            Suggestion(
              kind: SuggestionKind.command,
              label: command.name,
              detail: command.argumentHint.isEmpty
                  ? command.description
                  : '${command.argumentHint}  ${command.description}',
              icon: Icons.auto_awesome_outlined,
            ),
      ];
    }
    return _commandSuggestions;
  }

  /// An `@` or `/` typed just before the caret opens the files to name or
  /// the session's commands; what follows it picks among them.
  void _draftChanged() {
    _saved
      ..selection = _draft.selection
      ..lastImageNumber = _draft.lastImageNumber
      ..edit(_draft.text, _images);
    final count = _images.length;
    if (count < _imageCount) _error = null;
    _imageCount = count;
    final selection = _draft.selection;
    ({int start, String query, SuggestionKind kind})? trigger;
    if (_controls &&
        !_draft.isComposing &&
        selection.isValid &&
        selection.isCollapsed) {
      final before = _draft.substring(0, selection.baseOffset);
      if (_mentionTrigger.firstMatch(before) case final match?
          when widget.link.projectOf(widget.session) != null) {
        final query = match.group(1)!;
        trigger = (
          start: before.length - query.length - 1,
          query: query,
          kind: SuggestionKind.file,
        );
      } else if (_commandTrigger.firstMatch(before) case final match?) {
        final text = _draft.text;
        final caret = selection.baseOffset;
        if (caret >= text.length || _isBoundary(text[caret])) {
          final query = match.group(1)!;
          trigger = (
            start: before.length - query.length - 1,
            query: query,
            kind: SuggestionKind.command,
          );
        }
      }
    }
    if (trigger == null ||
        _dismissed == null ||
        _dismissed!.start != trigger.start ||
        _dismissed!.kind != trigger.kind) {
      _dismissed = null;
    }
    final dismissed = _dismissed != null;
    if (trigger == _trigger) return;
    final previous = _trigger;
    if (trigger?.kind != SuggestionKind.file ||
        trigger?.start != previous?.start) {
      _references = null;
    }
    _rankLater?.cancel();
    _ranking++;
    if (trigger == null) {
      setState(() {
        _trigger = null;
        _matches = const [];
      });
      return;
    }
    final typed = _trigger = trigger;
    if (dismissed) {
      _matches = const [];
      return;
    }
    if (typed.kind == SuggestionKind.command) {
      setState(() {
        _matches = rankSuggestions(_commandSuggestionsOf(), typed.query);
        _highlighted = 0;
      });
      return;
    }
    // Never accept a stale file or stash while the next lookup is pending.
    if (_matches.isNotEmpty) {
      setState(() => _matches = const []);
    }
    _rankLater = Timer(
      const Duration(milliseconds: 60),
      () => unawaited(_rank(typed)),
    );
  }

  /// Fetch once per @ query, never from the connecting computer's stores.
  Future<List<Suggestion>> _hostReferences() async {
    final heading = context.l10n.stashHeading;
    try {
      final catalog = await widget.link.chatMentions(widget.session);
      return [
        if (catalog['sessions'] case final List sessions)
          for (final row in sessions)
            if (row case {
              'title': final String title,
              'project': final String project,
              'id': final String id,
            })
              Suggestion.session(title: title, project: project, id: id),
        if (catalog['stashes'] case final List stashes)
          for (final row in stashes)
            if (row case {'title': final String title, 'id': final int id})
              Suggestion.stash(number: id, title: title, heading: heading),
      ];
    } on Object {
      return const [];
    }
  }

  /// The project's files matching [trigger]'s query, the best first; the
  /// conversation's changed files first for none.
  Future<void> _rank(
    ({int start, String query, SuggestionKind kind}) trigger,
  ) async {
    final project = widget.link.projectOf(widget.session);
    if (project == null) return;
    final seq = ++_ranking;
    bool stale() => !mounted || seq != _ranking || _trigger != trigger;
    final references = _references ??= _hostReferences();
    List<String> paths;
    try {
      paths = await widget.link.projectPaths(project);
    } on Object {
      paths = const [];
    }
    if (stale()) return;
    final query = trigger.query.replaceAll(r'\', '/');
    final List<_PathHit> hits;
    if (query.isEmpty) {
      final seen = <String>{};
      hits = [
        for (final path in [
          for (final change in widget.session.changes)
            if (!p.posix.isAbsolute(change.wire) && !change.wire.contains(':'))
              change.wire,
          ...paths,
        ])
          if (seen.add(path)) (path: path, score: 0, label: const <int>[]),
      ].take(_maxMentions).toList();
    } else if (paths.length > _rankApart) {
      // A large project's: off the UI isolate.
      hits = await compute(_rankPaths, (paths, query));
    } else {
      hits = _rankPaths((paths, query));
    }
    if (stale()) return;
    // Cached files should stay responsive on a slow connection. Append
    // conversations and notes when they arrive without moving the selection.
    setState(() {
      _highlighted = 0;
      _matches = [
        for (final hit in hits)
          SuggestionMatch(
            Suggestion(
              kind: SuggestionKind.file,
              label: p.posix.basename(hit.path),
              detail: switch (p.posix.dirname(hit.path)) {
                '.' => '',
                final folder => folder,
              },
              path: hit.path,
            ),
            hit.label,
          ),
      ];
    });
    final extra = await references;
    if (stale() || extra.isEmpty) return;
    setState(() {
      _matches = [
        ..._matches,
        ...rankGroupedSuggestions(
          extra.where((s) => s.kind == SuggestionKind.session).toList(),
          query,
        ).take(_maxMentions),
        ...rankSuggestions(
          extra.where((s) => s.kind == SuggestionKind.stash).toList(),
          query,
        ).take(_maxMentions),
      ];
    });
  }

  void _beginQueueEdit(String id) {
    final message = widget.session.queued
        .where((row) => row.$1 == id)
        .firstOrNull;
    if (message == null) return;
    _closeMenu();
    setState(() => _queueEdit = message);
  }

  void _endQueueEdit() {
    if (!mounted) return;
    setState(() {
      _queueEdit = null;
      _error = null;
    });
    _focusVisibleLayer();
  }

  void _moveHighlight(int by) {
    if (_matches.isEmpty) return;
    setState(() {
      _highlighted = (_highlighted + by) % _matches.length;
    });
  }

  void _acceptMatch(int index) {
    final trigger = _trigger;
    if (trigger == null || index < 0 || index >= _matches.length) return;
    final caret = _draft.selection.isValid
        ? _draft.selection.baseOffset
        : _draft.text.length;
    final suggestion = _matches[index].suggestion;
    final replace = TextRange(start: trigger.start, end: caret);
    if (suggestion.kind != SuggestionKind.file) {
      _insertToken(suggestion, replace);
    } else {
      _insertMention(suggestion.value, replace: replace);
    }
  }

  void _closeMenu() {
    _rankLater?.cancel();
    _ranking++;
    if (_trigger case final trigger?
        when trigger.kind == SuggestionKind.command) {
      _dismissed = (start: trigger.start, kind: trigger.kind);
    }
    setState(() => _matches = const []);
  }

  /// What went wrong with what was asked of the host from the history (a
  /// message edited, a plan started, a subagent stopped), as it is told.
  String? _failureText(Object? failure) => switch (failure) {
    null => null,
    LinkRemoteException(code: LinkErrors.unsupported) =>
      context.l10n.desktopLinkActionUnsupported,
    _ => context.l10n.desktopLinkActionError,
  };

  Widget _messageEditor(
    BuildContext context, {
    required String text,
    required List<ImageAttachment> images,
    required Object tapRegionGroupId,
    required ValueChanged<ComposerMessage> onSubmit,
    required VoidCallback onCancel,
  }) => _DesktopMessageEditor(
    text: text,
    images: images,
    acceptsImages: widget.session.acceptsImages,
    onSubmit: onSubmit,
    onCancel: onCancel,
  );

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

  Widget _replySuggestions() {
    if (!_ready ||
        _queueEdit != null ||
        _sending ||
        _images.isNotEmpty ||
        !PromptSuggestions.current()) {
      return const SizedBox.shrink();
    }
    final picked = _draft.text == _pickedReplies.join('\n')
        ? _pickedReplies
        : const <String>[];
    if (picked.isEmpty && _draft.text.trim().isNotEmpty) {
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
      _draft.replace(0, _draft.length, text);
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

  /// [fast] goes with the model picker, as a setting of the model picked.
  Widget _picker(
    LinkChoice choice, {
    String? model,
    LinkChoice? fast,
    Key? pickerKey,
  }) {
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
      KernelChoiceKind.context => (
        l10n.composerSettingContext,
        Icons.data_usage_rounded,
      ),
      _ => (l10n.composerSettingEffort, Icons.speed_rounded),
    };
    KernelOption convert(LinkOption option) {
      if (kind == KernelChoiceKind.mode && option.id == orchestratorModeId) {
        return orchestratorModeOption(context);
      }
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
    final speeds = [
      for (final option in fast?.options ?? const <LinkOption>[])
        KernelOption(
          option.id,
          option.label,
          Icons.bolt_rounded,
          option.description,
        ),
    ];
    final speed = speeds.where((o) => o.id == fast?.selected).firstOrNull;
    // Keep the menu's overlay under its own node in the accessibility tree.
    return Semantics(
      key: ValueKey(kind),
      container: true,
      child: ComposerPicker(
        key: pickerKey,
        options: options,
        selected: selected ?? KernelOption('', title, icon, ''),
        label:
            (kind == KernelChoiceKind.effort ||
                    kind == KernelChoiceKind.context) &&
                selected != null
            ? '$title · ${selected.label}'
            : selected != null && speed != null
            ? '${selected.label} · ${speed.label}'
            : null,
        // What is told of the settings is the picked model's only.
        settingsOf: speeds.isEmpty
            ? null
            : (option) => [
                if (option.id == choice.selected)
                  ModelSettingChoice(
                    kind: KernelChoiceKind.fast,
                    options: speeds,
                    selected: speed,
                    // One option of its own is on or off.
                    toggle: speeds.length == 1,
                    onSelected: (picked) => unawaited(
                      _choose('fast', picked.id, model: choice.selected),
                    ),
                  ),
              ],
        describes: !isModel,
        emphasized: kind == KernelChoiceKind.mode,
        pillAccent: selected?.id == orchestratorModeId
            ? AppColors.accent
            : null,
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
    _saved = widget.link.draftFor(widget.host.id, widget.session.id);
    _draft.restore(_saved);
    _imageCount = _draft.images.length;
    _saved.addListener(_sendFinished);
    _draft.addListener(_draftChanged);
    _takePutBack();
  }

  @override
  void didUpdateWidget(covariant _DesktopSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_answered != widget.session.interaction?['id']) _answered = null;
    // A rewind can remove an open agent and all its children.
    final missing = _agents.indexWhere((layer) => layer.feed.agent == null);
    if (missing >= 0) _backTo(missing);
    final trigger = _trigger;
    if (trigger?.kind == SuggestionKind.command) {
      final kept = _commandSuggestions;
      final commands = _commandSuggestionsOf();
      if (!identical(kept, commands)) {
        _matches = _dismissed == null
            ? rankSuggestions(commands, trigger!.query)
            : const [];
        _highlighted = _highlighted.clamp(0, math.max(0, _matches.length - 1));
      }
    }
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
    _rankLater?.cancel();
    _saved.removeListener(_sendFinished);
    _lifecycle.dispose();
    _keyScope.dispose();
    for (final layer in _agents) {
      layer.back.dispose();
      layer.feed.dispose();
    }
    _draft.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ChatWidth.current, ChatMinimap.enabled]),
    builder: (context, _) => Focus(
      focusNode: _keyScope,
      // Never focused itself: no semantics of its own.
      includeSemantics: false,
      onKeyEvent: (node, event) =>
          ChatKeys.dispatch(event) ?? KeyEventResult.ignored,
      child: _buildSession(context),
    ),
  );

  Widget _buildSession(BuildContext context) {
    final l10n = context.l10n;
    final current = widget.session;
    _markVisibleSeen(current);
    final width = ChatWidth.current.value;
    final link = widget.link;
    final enabled = _ready;
    // Its host takes a message, an answer and a stop for it, and no more.
    final member = link.isHiddenMember(current);
    final queueActions = enabled && !member && link.supportsQueueActions;
    final interaction = current.interaction;
    final question = link.supportsQuestionAnswers
        ? InteractionCodec.decodeQuestion(interaction)
        : null;
    final canAnswer = enabled && _answering == null;
    final usage = current.context;
    LinkChoice? choice(String kind) => switch (current.choice(kind)) {
      final choice?
          when !member &&
              link.supportsChoice(kind) &&
              choice.options.isNotEmpty =>
        choice,
      _ => null,
    };
    final mode = choice('mode');
    final permission = choice('permission');
    final model = choice('model');
    final effort = choice('effort');
    final project = link.projectOf(current);
    final controls = enabled && !member && link.supportsControls;
    final contextSize = choice('context');
    final fast = choice('fast');
    final failure = _failureText(current.failure);
    // Its plan's card starts it there, where the host takes it (see
    // [DesktopSession.awaitingPlan]).
    final setGoal = current.canRun('goal')
        ? (String condition) => current.runCommand('goal', condition: condition)
        : null;
    final history = PlanStartScope.linked(
      linked: current,
      child: ChatHistoryView(
        key: _historyKey,
        feed: current,
        underTitle: true,
        maxContentWidth: width,
        minimap: ChatMinimap.enabled.value,
        markable: false,
        messageEditor: controls ? _messageEditor : null,
        onSetGoal: setGoal,
        forkAfter: current.forkAfter,
        onOpenAgent: _openAgent,
        onFindClosed: () {
          if (mounted) _inputFocus.requestFocus();
        },
        onQuote: _queueEdit == null ? _quote : null,
      ),
    );
    final main = Column(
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
              ListenableBuilder(
                listenable: _draft,
                builder: (context, _) => _replySuggestions(),
              ),
              // Under the suggestions and above all else, as here.
              OrchestratorRunningBar(
                key: ValueKey(('orchestrator-running-bar', current)),
                runtime: current.orchestratorBoard,
                onTap: widget.onOpenOrchestrator,
              ),
              if (interaction case {'t': 'approval', 'id': final String request}
                  when _answered != request)
                _DesktopApproval(
                  request: interaction,
                  enabled: canAnswer,
                  alwaysAllows: controls,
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
              ListenableBuilder(
                listenable: _draft,
                builder: (context, _) {
                  final error = _imagesRefused
                      ? l10n.desktopLinkImagesUnsupported
                      : _error ?? failure;
                  return error == null
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
                          child: Text(
                            error,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        );
                },
              ),
              TodoDock(
                key: ObjectKey(current),
                stateKey: _saved,
                board: todoBoardOf(
                  current.itemCount,
                  current.itemAt,
                  running: current.isStreaming,
                ),
              ),
              if (current.goal case final goal?)
                GoalPanel(
                  key: ValueKey((goal.condition, goal.setAt)),
                  goal: goal,
                  activity: interaction != null
                      ? GoalActivity.needsYou
                      : current.isStreaming
                      ? GoalActivity.working
                      : GoalActivity.waiting,
                  onSet: setGoal,
                  onClear: setGoal == null
                      ? null
                      : () => current.runCommand('goal'),
                  onDismiss: current.dismissGoal,
                ),
              if (_contextPanelOpen && usage != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: ContextUsagePanel(
                    usage: usage,
                    onClose: _toggleContextPanel,
                    onCompact: current.canRun('compact')
                        ? () => current.runCommand('compact')
                        : null,
                  ),
                ),
              if (current.mcpServers case final servers?
                  when _mcpPanelOpen && link.supportsConversationActions)
                McpServersPanel(
                  servers: servers,
                  onClose: () => setState(() => _mcpPanelOpen = false),
                  onRefresh: () => _mcp('refresh'),
                  onSetEnabled: (server, enabled) => unawaited(
                    _mcp(enabled ? 'enable' : 'disable', server.name),
                  ),
                  onReconnect: (server) =>
                      unawaited(_mcp('reconnect', server.name)),
                  onSignIn: (server) => unawaited(_signInMcpServer(server)),
                ),
              if (controls &&
                  ActivityStrip.hasContent(
                    current.runningTasks,
                    current.changes,
                  ))
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: IgnorePointer(
                    ignoring: _changingFiles,
                    child: ActivityStrip(
                      tasks: current.runningTasks,
                      changes: current.changes,
                      // The host's paths, under a root of their own.
                      root: '/',
                      paths: p.posix,
                      onKeep: () => unawaited(
                        _changeFiles(() => link.keepChanges(current)),
                      ),
                      onUndo: () => unawaited(
                        _changeFiles(() => link.undoChanges(current)),
                      ),
                      onKeepFiles: (files) => unawaited(
                        _changeFiles(
                          () => link.keepChanges(current, _wirePaths(files)),
                        ),
                      ),
                      onUndoFiles: (files) => unawaited(
                        _changeFiles(
                          () => link.undoChanges(current, _wirePaths(files)),
                        ),
                      ),
                      onOpenFile: switch (widget.onOpenInPanel) {
                        final open? => (change) {
                          if (change is LinkedFileChange) {
                            open(FileOpenRequest(change.wire));
                          }
                        },
                        null => null,
                      },
                      onStopTask: (task) => unawaited(_stopTask(task)),
                      canStopTask: (task) => task.stoppable,
                      canOpenTask: (task) => task.kind == KernelTaskKind.command
                          ? widget.onOpenTask != null
                          : current.agentOf(task) != null,
                      onOpenTask: (task) {
                        if (task.kind == KernelTaskKind.command) {
                          widget.onOpenTask?.call(task.id);
                        } else if (current.agentOf(task) case final found?) {
                          _openAgent(found.agent, path: found.path);
                        }
                      },
                    ),
                  ),
                ),
              if (_menuShown)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: SuggestionMenu(
                      title: _trigger?.kind == SuggestionKind.command
                          ? l10n.composerCommands
                          : l10n.composerMentions,
                      matches: _matches,
                      highlighted: _highlighted,
                      onHighlight: (index) =>
                          setState(() => _highlighted = index),
                      onSelect: _acceptMatch,
                    ),
                  ),
                ),
              if (current.queued.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: QueuePanel(
                    messages: current.queued,
                    isStreaming: current.isStreaming,
                    onSetHeld: queueActions && link.supportsQueueHold
                        ? (id, held) => unawaited(
                            _changeQueue(
                              () => link.setQueuedHeld(current, id, held),
                            ),
                          )
                        : null,
                    enabled: !_changingQueue && _queueEdit == null,
                    onEdit: queueActions && link.supportsChatActions
                        ? _beginQueueEdit
                        : null,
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
              if (_queueEdit case (final id, final message))
                IgnorePointer(
                  ignoring: _changingQueue,
                  child: _DesktopMessageEditor(
                    key: ValueKey(id),
                    text: message.text,
                    // Pictures remain on the host with the queued message.
                    images: const [],
                    acceptsImages: false,
                    onCancel: _endQueueEdit,
                    onSubmit: (edited) => unawaited(
                      _changeQueue(() async {
                        await link.editQueued(current, id, edited.text);
                        _endQueueEdit();
                      }),
                    ),
                  ),
                )
              else
                ListenableBuilder(
                  listenable: _inputFocus,
                  builder: (context, child) => FileDropRegion(
                    delegate: _drop,
                    child: ComposerSurface(
                      focused: _inputFocus.hasFocus || _dropOver,
                      child: child!,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _LinkedComposerEditor(
                        draft: _draft,
                        focusNode: _inputFocus,
                        enabled: enabled,
                        minHeight: 50,
                        maxHeight: 86,
                        placeholder: mode?.selected == orchestratorModeId
                            ? orchestratorPlaceholder(context)
                            : current.draftProject == null
                            ? l10n.desktopLinkContinue
                            : l10n.desktopLinkFirstMessage,
                        onPaste: _paste,
                        onPasteCopy: (content) => _draft.pasteCopy(
                          content,
                          acceptsImages: _canPasteImages && !_sending,
                          afterNumber: _lastImageNumber,
                        ),
                      ),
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
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      if (_canUpload &&
                                          WindowControls.canPickFiles)
                                        _uploading > 0
                                            ? const Padding(
                                                padding: EdgeInsets.all(4),
                                                child: SizedBox.square(
                                                  dimension: 14,
                                                  child:
                                                      CircularProgressIndicator(
                                                        strokeWidth: 1.5,
                                                      ),
                                                ),
                                              )
                                            : IdeActionButton(
                                                icon: Codicons.attach,
                                                tooltip: l10n.desktopLinkAttach,
                                                onPressed: () =>
                                                    unawaited(_attach()),
                                              ),
                                      if (mode != null)
                                        _picker(
                                          mode,
                                          pickerKey: _modePickerKey,
                                        ),
                                      if (permission != null)
                                        _picker(permission),
                                      if (model != null)
                                        _picker(
                                          model,
                                          fast: fast,
                                          pickerKey: _modelPickerKey,
                                        ),
                                      if (model?.selected case final id?
                                          when effort != null)
                                        _picker(effort, model: id),
                                      if (model?.selected case final id?
                                          when contextSize != null)
                                        _picker(contextSize, model: id),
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
                            ListenableBuilder(
                              listenable: _draft,
                              builder: (context, _) {
                                // Stopped while there is nothing to send, or
                                // what there is cannot wait its turn there.
                                final stops =
                                    _canStop &&
                                    !(_hasDraft &&
                                        (current.canQueue ||
                                            !current.isStreaming));
                                final members = current.orchestratorMembers > 0;
                                final onStop = _stopping
                                    ? null
                                    : () => unawaited(_stop());
                                final button = ComposerSendButton(
                                  streaming: stops,
                                  stopTooltip: members
                                      ? l10n.composerStopOrchestrator
                                      : null,
                                  enabled:
                                      _canSend && _hasDraft && !_imagesRefused,
                                  onSend: () => unawaited(_send()),
                                  onStop: onStop,
                                  tooltip: stops
                                      ? null
                                      : ChatKeys.titleWithKey(
                                          l10n.desktopLinkSend,
                                          ChatCommandIds.submit,
                                          const {
                                            ChatContextKeys.inChatInput: true,
                                            ChatContextKeys.inputHasText: true,
                                          },
                                        ),
                                );
                                if (stops || !members || !_canStop) {
                                  return button;
                                }
                                // Its members can be stopped while a message
                                // is written, too.
                                return Row(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: 4,
                                  children: [
                                    ComposerSendButton(
                                      streaming: true,
                                      enabled: false,
                                      stopTooltip:
                                          l10n.composerStopOrchestrator,
                                      onSend: () {},
                                      onStop: onStop,
                                    ),
                                    button,
                                  ],
                                );
                              },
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
    return IndexedStack(
      index: _agents.length,
      children: [
        _withBack(main, width),
        for (final (i, layer) in _agents.indexed)
          Column(
            children: [
              SubagentHeader(
                trail: [
                  for (final entry in _agents.take(i + 1))
                    entry.feed.agent?.description ?? l10n.chatSubagent,
                ],
                maxContentWidth: width,
                backFocusNode: layer.back,
                onBack: _backTo,
              ),
              Expanded(
                child: ChatHistoryView(
                  key: layer.key,
                  feed: layer.feed,
                  underTitle: true,
                  maxContentWidth: width,
                  minimap: ChatMinimap.enabled.value,
                  markable: false,
                  onOpenAgent: _openAgent,
                  onFindClosed: layer.back.requestFocus,
                ),
              ),
            ],
          ),
      ],
    );
  }
}

/// The host's branch, at the foot of the conversation: only shown, as the
/// branch bar shows one that cannot be switched.
class _BranchLabel extends StatelessWidget {
  const _BranchLabel(this.branch);

  final String branch;

  @override
  Widget build(BuildContext context) {
    final color = AppColors.textFaint;
    return Container(
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Codicons.gitBranch, size: 13, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              branch,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: color, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

String _imageLimitMessage(BuildContext context) => context.l10n
    .desktopLinkImagesTooLarge('${LinkLimits.sendImages ~/ (1024 * 1024)} MB');

/// The linked draft uses the same image atoms as a local draft. Only the
/// pictures still referenced in the text go to the host.
class _LinkedDraft extends ComposerController {
  _LinkedDraft();

  _LinkedDraft.fromMessage(String message, List<ImageAttachment> images) {
    for (final image in images) {
      _lastNumber = math.max(_lastNumber, image.number ?? 0);
    }
    _pool = {
      for (final image in images)
        if (image.number case final number?)
          number: image
        else
          ++_lastNumber: image.withNumber(_lastNumber),
    };
    final used = <int>{};
    final plain = MdAtoms.strip(message);
    final content = plain.replaceAllMapped(imageReferencePattern, (match) {
      final number = int.tryParse(match[1]!);
      if (number == null || !_pool.containsKey(number)) return match[0]!;
      used.add(number);
      return '${ComposerImageEmbed.of(number).atom}'
          '${match.end == plain.length || plain[match.end] == '\n' ? ' ' : ''}';
    });
    final missing = _pool.keys.where((number) => !used.contains(number));
    text = [
      if (content.isNotEmpty) content,
      if (missing.isNotEmpty)
        missing
            .map((number) => '${ComposerImageEmbed.of(number).atom} ')
            .join(),
    ].join('\n');
    selection = TextSelection.collapsed(offset: length);
  }

  Map<int, ImageAttachment> _pool = const {};
  int _lastNumber = 0;
  int _imagesVersion = -1;
  List<ImageAttachment> _images = const [];

  int get lastImageNumber => _lastNumber;

  /// [tags] put in as one step of Undo's, at [at] or in place of the
  /// selection, as the composer does. The trailing space keeps an inline
  /// widget from ending the line.
  void insertTags(Iterable<ComposerEmbed> tags, {int? at}) {
    if (tags.isEmpty) return;
    final selection = this.selection;
    final start = (at ?? (selection.isValid ? selection.start : length)).clamp(
      0,
      length,
    );
    final end = at == null && selection.isValid ? selection.end : start;
    final content = StringBuffer();
    if (start > 0 && text[start - 1].trim().isNotEmpty) content.write(' ');
    for (final tag in tags) {
      content
        ..write(tag.atom)
        ..write(' ');
    }
    breakUndo();
    replace(start, end, content.toString());
    breakUndo();
  }

  void restore(LinkedDraft saved) {
    _pool = {for (final image in saved.images) image.number!: image};
    _lastNumber = saved.lastImageNumber;
    text = saved.text;
    selection = saved.selection.isValid && saved.selection.end <= length
        ? saved.selection
        : TextSelection.collapsed(offset: length);
  }

  /// [message] put after what is typed, its pictures' numbers kept but for
  /// those taken here.
  void insertMessage(String message, List<ImageAttachment> images) {
    var last = images.fold(_lastNumber, (n, i) => math.max(n, i.number ?? 0));
    final renumbered = <ImageAttachment>[];
    final numbers = <int, int>{};
    for (final image in images) {
      final number = image.number;
      if (number != null &&
          !_pool.containsKey(number) &&
          !renumbered.any((other) => other.number == number)) {
        renumbered.add(image);
        continue;
      }
      renumbered.add(image.withNumber(++last));
      if (number != null) numbers[number] = last;
    }
    final other = _LinkedDraft.fromMessage(
      message.replaceAllMapped(
        imageReferencePattern,
        (match) => switch (numbers[int.tryParse(match[1]!)]) {
          final number? => imageReference(number),
          null => match[0]!,
        },
      ),
      renumbered,
    );
    _addToPool(other._pool);
    breakUndo();
    replace(
      length,
      length,
      other.text,
      selection: TextSelection.collapsed(offset: length + other.text.length),
    );
    breakUndo();
    other.dispose();
  }

  List<int> get stashIds {
    final ids = <int>{};
    for (final entry in embeds) {
      if (entry.embed.type != ComposerTokenEmbed.type) continue;
      final token = ComposerTokenEmbed.decode(entry.embed.data);
      if (token.kind == SuggestionKind.stash) {
        if (int.tryParse(token.value) case final id?) ids.add(id);
      }
    }
    return ids.toList();
  }

  Iterable<PastedText> get quotes sync* {
    for (final entry in embeds) {
      if (entry.embed.type == ComposerPastedTextEmbed.type) {
        final pasted = ComposerPastedTextEmbed.decode(entry.embed.data);
        if (pasted.quoted) yield pasted;
      }
    }
  }

  int get nextQuoteNumber =>
      quotes.fold<int>(0, (n, quote) => math.max(n, quote.number)) + 1;

  List<ImageAttachment> get images {
    if (_imagesVersion == textVersion) return _images;
    _imagesVersion = textVersion;
    final numbers = {
      for (final (:embed, start: _, end: _) in embeds)
        if (embed.type == ComposerImageEmbed.type)
          ComposerImageEmbed.decode(embed.data),
    };
    return _images = [for (final number in numbers) ?_pool[number]];
  }

  int get _imageRoom =>
      LinkLimits.sendImages -
      images.fold(0, (sum, image) => sum + image.bytes.length);

  Future<List<ImageAttachment>> clipboardImages() async {
    final clipboard = await WindowControls.readPasteboardImages();
    final count = maxComposerImages - images.length;
    final prepared = await Future.wait(clipboard.take(count).map(prepareImage));
    return prepared.nonNulls.toList();
  }

  /// Returns whether something was left out by the link's size limit.
  bool insertImages(List<ImageAttachment> images, {int afterNumber = 0}) {
    var bytes = _imageRoom;
    var count = maxComposerImages - this.images.length;
    var next = math.max(afterNumber, _lastNumber) + 1;
    final added = <int, ImageAttachment>{};
    var omitted = false;
    for (final image in images) {
      if (count <= 0) break;
      if (image.bytes.length > bytes) {
        omitted = true;
        continue;
      }
      bytes -= image.bytes.length;
      count--;
      added[next] = image.withNumber(next);
      next++;
    }
    _addToPool(added);
    insertTags(added.keys.map(ComposerImageEmbed.of));
    return omitted;
  }

  void _addToPool(Map<int, ImageAttachment> added) {
    if (added.isEmpty) return;
    _lastNumber = math.max(_lastNumber, added.keys.reduce(math.max));
    _pool = {..._pool, ...added};
  }

  String encodeCopy(String content) =>
      encodeComposerCopy(content, images: _pool);

  String pasteCopy(
    String content, {
    required bool acceptsImages,
    int afterNumber = 0,
  }) {
    final prepared = prepareComposerPaste(
      content,
      acceptsImages: acceptsImages,
      pool: _pool,
      nextImageNumber: math.max(afterNumber, _lastNumber) + 1,
      currentImageCount: images.length,
      maxImages: maxComposerImages,
      nextPastedNumber: 1,
      nextQuoteNumber: nextQuoteNumber,
    );
    final used = {for (final image in images) image.number!};
    final added = <int, ImageAttachment>{};
    var room = _imageRoom;
    final out = StringBuffer();
    for (final piece in composerPieces(prepared.content)) {
      switch (piece) {
        case final String text:
          out.write(text);
        case ComposerEmbed(type: ComposerImageEmbed.type, :final data):
          final number = ComposerImageEmbed.decode(data);
          if (!used.contains(number)) {
            final image = prepared.addedImages[number] ?? _pool[number];
            if (image == null ||
                image.bytes.length > room ||
                used.length >= maxComposerImages) {
              out.write(imageReference(number));
              continue;
            }
            room -= image.bytes.length;
            used.add(number);
            if (!_pool.containsKey(number)) added[number] = image;
          }
          out.write(ComposerImageEmbed.of(number).atom);
        case final ComposerEmbed embed:
          out.write(embed.copiedText);
      }
    }
    _addToPool(added);
    return out.toString();
  }

  @override
  void clear() {
    _pool = const {};
    super.clear();
  }
}

class _LinkedComposerEditor extends StatefulWidget {
  const _LinkedComposerEditor({
    required this.draft,
    required this.focusNode,
    required this.minHeight,
    required this.maxHeight,
    this.enabled = true,
    this.placeholder,
    this.onPaste,
    this.onPasteCopy,
  });

  final _LinkedDraft draft;
  final FocusNode focusNode;
  final double minHeight;
  final double maxHeight;
  final bool enabled;
  final String? placeholder;
  final Future<bool> Function()? onPaste;
  final String Function(String)? onPasteCopy;

  @override
  State<_LinkedComposerEditor> createState() => _LinkedComposerEditorState();
}

class _LinkedComposerEditorState extends State<_LinkedComposerEditor> {
  final _editorKey = GlobalKey<MarkdownEditorState>();

  @override
  Widget build(BuildContext context) {
    final _LinkedComposerEditor(
      :draft,
      :focusNode,
      :enabled,
      :minHeight,
      :maxHeight,
    ) = widget;
    return ListenableBuilder(
      listenable: draft,
      builder: (context, child) =>
          ComposerImages(images: draft._pool, child: child!),
      child: ComposerContextMenu(
        editorKey: _editorKey,
        controller: draft,
        focusNode: focusNode,
        enabled: enabled,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: minHeight,
            maxHeight: maxHeight,
          ),
          child: MarkdownEditor(
            key: _editorKey,
            controller: draft,
            focusNode: focusNode,
            shrinkWrap: true,
            readOnly: !enabled,
            embeds: const ComposerChips(),
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            placeholder: widget.placeholder,
            onKey: (event) {
              if (event is KeyUpEvent ||
                  draft.isComposing ||
                  ChatKeys.isComposing) {
                return KeyEventResult.ignored;
              }
              if (ChatKeys.isHandled(event)) return KeyEventResult.handled;
              return FloatingRegistry.handleKey(event) ??
                  ChatKeys.dispatch(event) ??
                  KeyEventResult.ignored;
            },
            onPaste: widget.onPaste,
            onCopy: draft.encodeCopy,
            onPasteCopy: widget.onPasteCopy,
            style: MarkdownEditorStyle(
              text: DefaultTextStyle.of(context).style.merge(
                TextStyle(color: AppColors.textPrimary, fontSize: 13.5),
              ),
              selection: AppColors.textSelection,
              caret: themeColors['editorCursor.foreground'],
              placeholder: TextStyle(
                color: themeColors['agentsChatInput.placeholderForeground'],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopApproval extends StatelessWidget {
  const _DesktopApproval({
    required this.request,
    required this.enabled,
    required this.onAnswer,
    this.alwaysAllows = false,
  });

  final Map<String, Object?> request;
  final bool enabled;
  final ValueChanged<ApprovalDecision> onAnswer;

  /// Whether the host takes Always Allow, where the agent offers it.
  final bool alwaysAllows;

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
                if (request['always'] case final String always
                    when alwaysAllows && always.isNotEmpty)
                  IdeHover(
                    message: always,
                    child: IdeButton(
                      label: l10n.desktopLinkAllowAlways,
                      secondary: true,
                      onPressed: enabled
                          ? () => onAnswer(ApprovalDecision.allowAlways)
                          : null,
                    ),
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

/// At most this many files to name, as the composer's `@` lists.
const _maxMentions = 50;

/// Past this many files, they are ranked off the UI isolate.
const _rankApart = 3000;

typedef _PathHit = ({String path, int score, List<int> label});

/// [input]'s paths matching its query ([scoreFilePath]), the best first.
List<_PathHit> _rankPaths((List<String>, String) input) {
  final (paths, query) = input;
  final hits = <_PathHit>[];
  for (final path in paths) {
    if (scoreFilePath(query, path) case final match?) {
      hits.add((path: path, score: match.score, label: match.label));
    }
  }
  hits.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    return byScore != 0 ? byScore : a.path.length.compareTo(b.path.length);
  });
  return hits.take(_maxMentions).toList();
}

/// Files dragged in from other apps onto a linked conversation's composer:
/// sent to the host, as its attach button sends them.
class _UploadDrop implements FileDropDelegate {
  _UploadDrop(this._view);

  final _DesktopSessionViewState _view;

  void _over(bool over) {
    if (_view.mounted) _view._dragOver(over);
  }

  @override
  void fileDragOver(Offset position, List<ComposerFile> files) =>
      _over(_view._canUpload);

  @override
  void fileDragLeave() => _over(false);

  @override
  void fileDrop(Offset position, List<ComposerFile> files) {
    _over(false);
    if (_view._canUpload) unawaited(_view._upload(files));
  }
}

/// Edits a message from history or the queue. Only a history edit rewinds.
class _DesktopMessageEditor extends StatefulWidget {
  const _DesktopMessageEditor({
    super.key,
    required this.text,
    required this.images,
    required this.acceptsImages,
    required this.onSubmit,
    required this.onCancel,
  });

  final String text;
  final List<ImageAttachment> images;
  final bool acceptsImages;
  final ValueChanged<ComposerMessage> onSubmit;
  final VoidCallback onCancel;

  @override
  State<_DesktopMessageEditor> createState() => _DesktopMessageEditorState();
}

class _DesktopMessageEditorState extends State<_DesktopMessageEditor>
    with ChatKeyTarget<_DesktopMessageEditor> {
  late final _text = _LinkedDraft.fromMessage(widget.text, widget.images);
  final _focus = FocusNode();
  bool _pasting = false;
  bool _omitted = false;

  bool get _hasContent => _text.text.trim().isNotEmpty;
  bool get _imagesRefused => _text.images.isNotEmpty && !widget.acceptsImages;
  bool get _canSubmit => _hasContent && !_pasting && !_imagesRefused;

  @override
  bool get chatComposing => _text.isComposing;

  Future<bool> _paste() async {
    if (_pasting) return true;
    if (!widget.acceptsImages || !WindowControls.isDesktop) return false;
    setState(() => _pasting = true);
    try {
      final images = await _text.clipboardImages();
      if (!mounted) return true;
      if (images.isEmpty || !widget.acceptsImages) return false;
      _omitted = _text.insertImages(images);
      _focus.requestFocus();
      return true;
    } on PlatformException {
      return !mounted;
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  @override
  Object? chatContextKey(String key) => switch (key) {
    ChatContextKeys.inChatInput ||
    'inputFocus' ||
    'textInputFocus' => _focus.hasFocus,
    ChatContextKeys.inputHasText => _hasContent,
    ChatContextKeys.currentlyEditing => true,
    _ => null,
  };

  @override
  Map<String, VoidCallback> get chatCommands => {
    ChatCommandIds.submit: _submit,
    ChatCommandIds.cancelEdit: widget.onCancel,
  };

  void _submit() {
    if (!_canSubmit) return;
    widget.onSubmit(
      ComposerMessage(text: _text.plainText.trim(), images: _text.images),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focus.requestFocus();
      _text.selection = TextSelection.collapsed(offset: _text.text.length);
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: Listenable.merge([_focus, _text]),
      builder: (context, _) => ComposerSurface(
        focused: _focus.hasFocus,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _LinkedComposerEditor(
              draft: _text,
              focusNode: _focus,
              minHeight: 33,
              maxHeight: 200,
              onPaste: _paste,
              onPasteCopy: (content) => _text.pasteCopy(
                content,
                acceptsImages: widget.acceptsImages && !_pasting,
              ),
            ),
            if (_imagesRefused || _omitted)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                child: Text(
                  _imagesRefused
                      ? l10n.desktopLinkImagesUnsupported
                      : _imageLimitMessage(context),
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  IdeButton(
                    label: l10n.commonCancel,
                    secondary: true,
                    onPressed: widget.onCancel,
                  ),
                  const SizedBox(width: 6),
                  IdeButton(
                    label: l10n.desktopLinkSend,
                    onPressed: _canSubmit ? _submit : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
