import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../kernel/agent_kernel.dart';
import '../kernel/kernel_event.dart';
import '../kernel/kernel_registry.dart';
import '../kernel/kernel_types.dart';
import '../kernel/prompt_suggestions.dart';
import '../kernel/qoder/qoder_edition.dart';
import '../kernel/qoder/qoder_rounds.dart';
import '../kernel/queued_messages.dart';
import '../kernel/transcript.dart';
import '../platform/native_path.dart';
import '../remote/remote_location.dart';
import '../swarm/swarm_model.dart';
import 'chat_feed.dart';
import 'chat_models.dart';
import 'composer/composer_draft.dart';
import 'composer/paste_store.dart';
import 'kernel_handoff.dart';
import 'mock_conversation.dart';
import 'open_editor.dart';
import 'reply_suggestions.dart';
import 'review/change_review.dart';
import 'review/review_store.dart';

/// Opens the review of a project's changes (see [ChangeReview.open]).
typedef ChangeReviewOpener = Future<ChangeReview?> Function(
  String root, {
  String? session,
});

/// A message submitted from the composer.
class ComposerMessage {
  const ComposerMessage({
    required this.text,
    this.mentions = const [],
    this.images = const [],
  });

  final String text;
  final List<String> mentions;
  final List<ImageAttachment> images;

  bool get isEmpty => text.trim().isEmpty && mentions.isEmpty && images.isEmpty;
}

/// Where the user writes to an agent from: told it, unseen, as that
/// changes (see [ChatSession.send]), for its replies to suit the screen
/// they are read on. Not its system prompt, which would break its cache.
enum UserPlace {
  /// The BaoCode app on their phone: replies read as chat bubbles.
  phone,

  /// The desktop app's composer.
  computer;

  /// What the agent is told when the user comes to write from here.
  String get note => switch (this) {
    phone =>
      '<system-reminder>The user is now writing to you from the BaoCode '
          'app on their phone, and reads your replies there as chat bubbles '
          'on a small screen. Reply as in a chat: plain, conversational text '
          'in short paragraphs, the outcome first. A little formatting is '
          'fine (bold, links, inline code, a short list); no headings, '
          'tables, long code blocks or wide layouts unless they ask for '
          'them. This holds until you are told they are back at their '
          'computer.</system-reminder>',
    computer =>
      '<system-reminder>The user is back at their computer, in the BaoCode '
          'desktop app: reply as you normally would there, Markdown and '
          'all.</system-reminder>',
  };

  /// What the agent is told with each message after the first from the
  /// phone: a word, that the way it replies there holds however long
  /// the conversation, whatever the model.
  static const stillOnPhone =
      '<system-reminder>Still on their phone: reply as in a chat, short, '
      'little formatting.</system-reminder>';
}

/// A choice a kernel offers (its model, its mode, the kernel itself): the
/// options, the one in effect, and how to pick another.
class KernelChoice {
  const KernelChoice({
    required this.options,
    required this.selected,
    required this.onSelected,
  });

  final List<KernelOption> options;
  final KernelOption selected;
  final ValueChanged<KernelOption> onSelected;
}

/// A setting picked beside a model, e.g. its effort (see [ModelSetting]).
class ModelSettingChoice {
  const ModelSettingChoice({
    required this.kind,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.toggle = false,
  });

  /// The kernel's setting it is; null for the app's own, shown beside them
  /// (`chat.resumeAfterLimitReset`, in the model picker).
  final KernelChoiceKind? kind;
  final List<KernelOption> options;

  /// What is in effect, or would stay so with the model picked; null
  /// while not known.
  final KernelOption? selected;

  /// Whether this setting is on or off, shown and picked as a switch: what
  /// it shows under an option is not a check but a switch, and picking it
  /// leaves the menu open (see [ComposerPicker]).
  final bool toggle;

  /// Picks the option, and the model with it.
  final ValueChanged<KernelOption> onSelected;
}

/// One agent conversation, as the UI sees it, over an [AgentKernel].
///
/// It keeps only these things:
/// - the [Transcript], the kernel's conversation as reported;
/// - which kernel runs it, and where ([KernelContext]);
/// - the review of what it changed in the project ([ChangeReview]), where
///   there is one;
/// - UI state the kernel never hears of (changes kept, what is typed and
///   not sent).
///
/// Everything else (the status row, tasks, pending changes, the question
/// waiting, the model in effect) is projected from those or read from the
/// kernel. The UI reaches what the kernel can do through the facets here,
/// null when the kernel does not declare it.
class ChatSession extends ChangeNotifier
    implements ChatFeed, RewindsFiles, StartsPlan {
  ChatSession({
    KernelDescriptor? kernel,
    List<KernelDescriptor>? kernels,
    this.kernelContext = const KernelContext(),
    int historyCount = MockConversation.itemCount,
    List<FileChange> changes = const [],
    ContextUsage? usage,
    this.quietAfterText = const Duration(seconds: 5),
    ChangeReviewOpener? openReview,
    KernelHandoff? handoff,
    this.settingsForKernel,
    this.allowHandoff = true,
    this._codexAgentEnabled,
  }) : _handoff = handoff,
       kernels = kernels ?? KernelRegistry.all,
       _openReview =
           openReview ?? (reviewSupported ? ChangeReview.open : null) {
    final transcript = Transcript(
      historyCount: historyCount,
      history: historyCount > 0 ? MockConversation.itemAt : null,
      changes: changes,
      usage: usage ?? (historyCount > 0 ? MockConversation.usage : null),
      queuedInPlace: _queuedInPlace,
    );
    draft.addListener(_draftChanged);
    final initial = kernel != null && _available(kernel)
        ? kernel
        : _availableKernels.first;
    _active = _connect(initial, transcript, kernelContext);
    if (handoff != null) {
      for (final descriptor in _availableKernels) {
        if (descriptor.id != initial.id &&
            (handoff.ids.containsKey(descriptor.id) ||
                descriptor.id == handoff.selected)) {
          _connect(
            descriptor,
            Transcript(queuedInPlace: _queuedInPlace),
            _contextFor(descriptor),
          );
        }
      }
      _active = _bindings[handoff.selected] ?? _active;
      // Codex opens its read-only history through App Server. Claude reads
      // its file in its constructor; preparing it would start an unused CLI.
      for (final binding in _bindings.values) {
        if (binding.kernel case LoadsHistory(loadingHistory: true)
            when binding.kernel.descriptor.id == 'codex') {
          scheduleMicrotask(() {
            if (!_disposed) binding.kernel.prepare();
          });
        }
      }
    }
    _codexAgentEnabled?.addListener(_codexAgentChanged);
  }

  /// Whether its messages sent while the agent works show where they
  /// were sent ([KernelWorkspace.queuedInPlace]).
  bool get _queuedInPlace =>
      kernelContext.workspace?.call()?.queuedInPlace ?? false;

  /// Kernels available for this conversation.
  final List<KernelDescriptor> kernels;

  /// Where its kernel works, and the session it continues.
  final KernelContext kernelContext;

  /// How long the status row keeps hidden after the agent's text, with
  /// nothing new: the text is most often followed at once, by a tool or the
  /// turn's end, and the row would only flash.
  final Duration quietAfterText;

  /// What is typed in its composer and not sent, while another
  /// conversation shows.
  final ComposerDraft draft = ComposerDraft();

  @override
  ({int index, ComposerDraft draft})? editing;

  /// The subagents opened in its view, one in the other (their ids,
  /// outermost first): shown again when the view comes back to it.
  List<String> openAgents = const [];

  /// Dedicated agents (e.g. bots) stay on their configured runtime.
  final bool allowHandoff;
  final ValueListenable<bool>? _codexAgentEnabled;

  bool _enabled(KernelDescriptor descriptor) =>
      descriptor.id != 'codex' || (_codexAgentEnabled?.value ?? true);

  /// Kept Codex chats remain readable while sending new turns is disabled.
  bool get codexAgentDisabled => !_enabled(kernel);

  void _codexAgentChanged() {
    if (codexAgentDisabled) {
      if (_selectableKernels.firstOrNull case final fallback?
          when !started && !isStreaming) {
        setKernel(fallback);
        return;
      }
      _kernel.release();
    } else if (_views > 0 && kernel.id == 'codex') {
      _kernel.prepare();
    }
    notifyListeners();
  }

  final Map<String, String> Function(String kernel, String? nativeId)?
  settingsForKernel;
  KernelHandoff? _handoff;
  KernelHandoff? get handoff => _handoff;
  final _bindings = <String, _KernelBinding>{};
  late _KernelBinding _active;
  AgentKernel get _kernel => _active.kernel;
  Transcript get _transcript => _active.transcript;
  int get _keptSeq => _active.keptSeq;
  set _keptSeq(int value) => _active.keptSeq = value;
  Map<String, int> get _keptPaths => _active.keptPaths;

  /// The sidebar and draft keep this id while the active native session changes.
  String? get conversationId =>
      _handoff?.id ?? sessionId ?? kernelContext.resume?.id;
  HandoffHistory? _layout;
  HandoffHistory? get _history => _handoff == null
      ? null
      : _layout ??= HandoffHistory(_handoff!, {
          for (final e in _bindings.entries) e.key: e.value.transcript,
        });
  int get _historyCount => _history?.length ?? _transcript.length;

  KernelContext _contextFor(KernelDescriptor descriptor) {
    final kept = _handoff;
    final id = kept?.ids[descriptor.id];
    return KernelContext(
      cwd: kernelContext.cwd,
      workspace: kernelContext.workspace,
      permissionPreferences: kernelContext.permissionPreferences,
      resume: kept?.recordFor(descriptor.id),
      settings:
          settingsForKernel?.call(descriptor.id, id) ?? kernelContext.settings,
    );
  }

  _KernelBinding _connect(
    KernelDescriptor descriptor,
    Transcript transcript,
    KernelContext context,
  ) {
    final kernel = descriptor.create(context);
    final binding = _bindings[descriptor.id] = _KernelBinding(
      kernel,
      transcript,
    );
    if (kernel case final WatchesEdits watcher
        when _openReview != null && context.cwd != null) {
      watcher.editWatch = _ReviewWatch(this);
    }
    binding.subscription = kernel.events.listen(
      (event) => _apply(binding, event),
    );
    return binding;
  }

  /// The other agent's work sent with each turn not ended yet, by its id:
  /// the agent it went to, and the last span it told of.
  final _pendingContext = <String, ({String kernel, int through})>{};

  /// The last span [kernel]'s agent was told of: in a turn that ended, or
  /// in one still to (a message queued behind it is not told it again).
  int _toldThrough(String kernel) {
    var through = _handoff?.seen[kernel] ?? -1;
    for (final MapEntry(key: id, value: pending) in _pendingContext.entries) {
      if (_held.containsKey(id)) continue;
      if (pending.kernel == kernel && pending.through > through) {
        through = pending.through;
      }
    }
    return through;
  }

  int _lastEnd = 0;
  bool _lastInterrupted = false;
  bool _lastUnprompted = false;
  void _apply(_KernelBinding binding, KernelEvent event) {
    if (_disposed) return;
    final active = identical(binding, _active);
    final kept = _handoff;
    final source = binding.kernel.descriptor.id;
    final length = binding.transcript.length;
    if (kept != null) {
      if (binding.kernel.sessionId case final id?
          when !kept.ids.containsKey(source) &&
              kept.spans.any((s) => s.kernel == source)) {
        kept.ids[source] = id;
        kept.revision++;
      }
      if (event case TurnIdentified(:final prompt, :final stored)) {
        kept.identified(source, prompt, stored);
      }
    }
    if (event case TurnEnded(:final turnId, :final interrupted)) {
      final pending = _pendingContext.remove(turnId);
      if (kept != null &&
          pending != null &&
          !interrupted &&
          pending.through > (kept.seen[pending.kernel] ?? -1)) {
        kept.seen[pending.kernel] = pending.through;
        kept.revision++;
      }
    }
    // The transcript forgets a withdrawn id. Capture its original display
    // item before applying the event so an error hold preserves its details.
    if (event case ItemRemoved(:final id, hold: final turn?) when active) {
      final item = binding.transcript.queued
          .where((e) => e.$1 == id)
          .firstOrNull
          ?.$2;
      if (item != null && item.fromAgent == null && item.fromSession == null) {
        _held[id] = (item: item.copyWith(held: true), turn: turn);
      }
    }
    // Where the newest items were, before the history read puts more.
    final laidOut = event is HistoryPrepended ? _historyCount : null;
    if (event case SessionRenamed(:final title)) {
      if (active) _renamed = title;
    } else if (event is! KernelInfoChanged &&
        event is! TurnIdentified &&
        !binding.transcript.apply(event) &&
        event is! QueueReordered) {
      return;
    }
    if (length != binding.transcript.length || event is TurnIdentified) {
      _layout = null;
    }
    if (laidOut != null) {
      _prepended += math.max(0, _historyCount - laidOut);
    }
    _cache.clear();
    if (active) {
      // Text deltas and tool events must not rebuild the queue.
      switch (event) {
        case ItemUpserted(:final id, item: UserMessageItem(:final queued)):
          if (queued && !binding.transcript.queuedInPlace) {
            if (!_queueOrder.contains(id)) _queueOrder.add(id);
          } else {
            _forgetSlot(id);
          }
        case TurnStarted(:final turnId):
          _forgetSlot(turnId);
        case ItemRemoved(:final id):
          if (!_holding.contains(id) && !_held.containsKey(id)) {
            _forgetSlot(id);
          }
        case QueueReordered(:final ids, :final replacements):
          for (final MapEntry(:key, :value) in replacements.entries) {
            _replaceSlot(key, value);
          }
          // Only the kernel's slots move. Leave held messages in place.
          final live = ids.toSet();
          final present = _queueOrder.toSet();
          final ordered = ids.where(present.contains).iterator;
          for (var i = 0; i < _queueOrder.length; i++) {
            if (live.contains(_queueOrder[i]) && ordered.moveNext()) {
              _queueOrder[i] = ordered.current;
            }
          }
        default:
      }
      if (event is TurnEnded) {
        _lastEnd = math.max(_lastEnd + 1, event.seq);
        _lastInterrupted = event.interrupted;
        _lastUnprompted = binding.transcript.lastTurnUnprompted;
      }
      _timeQuiet();
      _reviewEvent(event);
    }
    if (binding.kernel case final LoadsHistory pager
        when kept != null &&
            !binding.checkedBoundaries &&
            !pager.loadingHistory) {
      if (binding.kernel.health.status == KernelHealthStatus.failed) {
        // Checked once it is tried again. The other agent's CLI, started
        // only to read its history, is not kept running meanwhile.
        if (!active) binding.kernel.release();
        notifyListeners();
        return;
      }
      binding.checkedBoundaries = true;
      // Leave only the root's older pages to load on scroll. A second
      // session started here; its first handoff is its first native turn.
      final spans = kept.spans.where((s) => s.kernel == source);
      final anchor =
          (source == kept.root ? spans.skip(1) : spans).firstOrNull?.stored;
      binding.readingBoundary =
          anchor != null &&
          pager.hasEarlierHistory &&
          binding.transcript.indexOf(anchor) == null;
      scheduleMicrotask(() async {
        if (_disposed) return;
        try {
          if (binding.readingBoundary) await pager.loadUntil(anchor!);
        } finally {
          final read = binding.readingBoundary;
          binding.readingBoundary = false;
          if (!_disposed) {
            if (binding != _active) binding.kernel.release();
            if (read) notifyListeners();
          }
        }
      });
    }
    notifyListeners();
  }

  // --- The review of its changes ----------------------------------------------

  final ChangeReviewOpener? _openReview;

  /// The review of the changes, while it opens; null when there is none.
  Future<ChangeReview?>? _reviewOpening;
  ChangeReview? _review;

  /// The review, while it holds: null before it opened, or once it failed
  /// (the changes are then those the kernel reported).
  ChangeReview? get _activeReview => switch (_review) {
    final review? when review.failure == null => review,
    _ => null,
  };

  /// Opens the review of the agent's changes, the first time.
  Future<ChangeReview?>? _startReview() {
    if (_reviewOpening case final opening?) return opening;
    final open = _openReview;
    final root = kernelContext.cwd;
    if (open == null || root == null) return null;
    return _reviewOpening = open(root, session: kernelContext.resume?.id).then((
      review,
    ) {
      if (review == null) return null;
      if (_disposed) {
        review.dispose();
        return null;
      }
      _review = review
        ..session = conversationId
        ..addListener(_reviewChanged);
      notifyListeners();
      return review;
    }, onError: (Object _) => null);
  }

  void _reviewChanged() {
    if (!_disposed) notifyListeners();
  }

  void _reviewEvent(KernelEvent event) {
    final review = _review;
    if (review == null) return;
    review.session = conversationId;
    switch (event) {
      case TurnEnded():
        unawaited(review.look());
      case FileEdited(:final change, :final original):
        review.report(change, original: original);
      default:
    }
  }

  Timer? _quietTimer;
  bool _quiet = false;

  /// Times the quiet after the agent's text, anew on every change.
  void _timeQuiet() {
    _quietTimer?.cancel();
    _quiet = false;
    if (!isStreaming || _last is! AssistantTextItem) return;
    _quietTimer = Timer(quietAfterText, () {
      _quiet = true;
      notifyListeners();
    });
  }

  ChatItem? get _last => _transcript.length == 0
      ? null
      : _transcript.itemAt(_transcript.length - 1);

  // --- The kernel -------------------------------------------------------------

  KernelDescriptor get kernel => _kernel.descriptor;

  KernelHealth get health => switch (healthAs) {
    final healthAs? => healthAs(_kernel.health),
    null => _kernel.health,
  };

  /// What its kernel's health shows as, where more is known than the
  /// kernel does: the welcome demo plays on no model, and tells the user
  /// they have none all the same.
  KernelHealth Function(KernelHealth health)? healthAs;

  /// Whether the conversation it continues is still being read.
  Iterable<LoadsHistory> get _pagers =>
      _bindings.values.map((b) => b.kernel).whereType<LoadsHistory>();
  bool get loadingHistory => _pagers.any((p) => p.loadingHistory);
  bool get hasEarlierHistory => _pagers.any((p) => p.hasEarlierHistory);

  /// How many items were put before those there were, in all: what their
  /// indexes moved by (see [Transcript.prepended]). In a mixed chat, what
  /// the newest of them moved by: a boundary read lays the slices out
  /// anew, not all its items going first.
  int get prependedCount => _prepended;
  int _prepended = 0;

  bool get loadingEarlier =>
      _pagers.any((p) => p.loadingEarlier) ||
      _bindings.values.any((b) => b.readingBoundary);
  Future<void> loadEarlier() async {
    await Future.wait([
      for (final pager in _pagers)
        if (pager.hasEarlierHistory) pager.loadEarlier(),
    ]);
  }

  /// Whether [binding]'s agent still reads the history it continues.
  static bool _reading(_KernelBinding binding) => switch (binding.kernel) {
    LoadsHistory(:final loadingHistory) => loadingHistory,
    _ => false,
  };

  /// Whether a mixed chat's history is still being put in order, which
  /// sending and switching wait for: the read of the agent in use, a
  /// boundary read, or the other agent's read while it holds work the
  /// agent in use was not told of. Not older pages read on scrolling up.
  bool get _settling {
    final kept = _handoff;
    if (kept == null) return false;
    final told = _toldThrough(kernel.id);
    for (final binding in _bindings.values) {
      if (binding.readingBoundary) return true;
      if (!_reading(binding)) continue;
      if (identical(binding, _active)) return true;
      final source = binding.kernel.descriptor.id;
      for (var i = kept.spans.length - 1; i > told; i--) {
        if (kept.spans[i].kernel == source) return true;
      }
    }
    return false;
  }

  /// Which agent's older history each prompt [searchEarlier] found is in.
  final _earlierHits = <String, LoadsHistory>{};

  /// The prompts in the history not read yet that [pattern] is found in.
  /// In a mixed chat, the first agent's first: its older pages go first.
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async {
    int order(_KernelBinding binding) =>
        _handoff?.spans.indexWhere(
          (s) => s.kernel == binding.kernel.descriptor.id,
        ) ??
        0;
    final pagers = [
      for (final binding in [
        ..._bindings.values,
      ]..sort((a, b) => order(a).compareTo(order(b))))
        if (binding.kernel case final LoadsHistory pager
            when pager.hasEarlierHistory)
          pager,
    ];
    final pages = await Future.wait([
      for (final pager in pagers) pager.searchEarlier(pattern),
    ]);
    final hits = <({String promptUuid, int occurrences})>[];
    for (final (i, page) in pages.indexed) {
      for (final hit in page) {
        _earlierHits[hit.promptUuid] = pagers[i];
        hits.add(hit);
      }
    }
    return hits;
  }

  /// Reads the history back to [promptUuid]: only that of the agent it
  /// was found in ([searchEarlier]), the other would read all of its own
  /// looking for it.
  Future<void> loadUntil(String promptUuid) async {
    final pager =
        _earlierHits[promptUuid] ??
        switch (_bindings[_handoff?.root]?.kernel ?? _kernel) {
          final LoadsHistory pager => pager,
          _ => null,
        };
    if (pager != null && pager.hasEarlierHistory) {
      await pager.loadUntil(promptUuid);
    }
  }

  /// The id the kernel keeps this conversation under, once known.
  String? get sessionId => _kernel.sessionId;

  /// Completes once the kernel has stopped, after [dispose].
  Future<void> get stopped async {
    await Future.wait([for (final b in _bindings.values) b.kernel.stopped]);
  }

  /// Tries the kernel again after it failed: the turns it had under way
  /// are gone, and what they told of the other agent with them.
  void restart() {
    if (codexAgentDisabled && !_reading(_active)) return;
    _pendingContext.removeWhere((_, pending) => pending.kernel == kernel.id);
    _kernel.restart();
  }

  int _views = 0;

  /// A view shows the conversation: the kernel gets ready.
  void attach() {
    _views++;
    // A view can attach during build. Preparing may synchronously notify
    // widgets above it through the workspace.
    scheduleMicrotask(() {
      if (_views > 0 &&
          !_disposed &&
          (!codexAgentDisabled || _reading(_active))) {
        _kernel.prepare();
      }
    });
    _startReview();
  }

  /// A view no longer shows it. With none left, an idle kernel frees what
  /// it holds (a view may come right back, e.g. as the layout changes).
  void detach() {
    _views--;
    scheduleMicrotask(() {
      if (_views == 0 && !_disposed) _kernel.release();
    });
  }

  bool get started =>
      _handoff != null ||
      _transcript.length > 0 ||
      kernelContext.resume != null;
  static const _handoffKernels = {'claude-code', 'codex'};
  bool get offersHandoff =>
      allowHandoff &&
      _handoffKernels.contains(kernel.id) &&
      _selectableKernels.where((d) => _handoffKernels.contains(d.id)).length ==
          2;
  bool get kernelLocked =>
      started &&
      (!offersHandoff ||
          conversationId == null ||
          isStreaming ||
          pendingInteraction != null ||
          queued.isNotEmpty ||
          (tasks?.isNotEmpty ?? false) ||
          _reading(_active) ||
          _settling ||
          editing != null);

  bool _available(KernelDescriptor descriptor) =>
      descriptor.availableIn?.call(kernelContext.cwd) ?? true;

  late final List<KernelDescriptor> _availableKernels = kernels
      .where(_available)
      .toList();

  Iterable<KernelDescriptor> get _selectableKernels =>
      _availableKernels.where(_enabled);

  late final List<KernelOption> _kernelOptions = [
    for (final descriptor in _availableKernels) descriptor.option,
  ];
  late final _optionsWithoutCodex = _kernelOptions
      .where((o) => o.id != 'codex')
      .toList();
  late final _handoffOptions = _kernelOptions
      .where((o) => _handoffKernels.contains(o.id))
      .toList();

  /// Offered when the current conversation can change kernel.
  KernelChoice? get kernelChoice {
    if (kernelLocked || codexAgentDisabled) return null;
    final options = started
        ? _handoffOptions
        : _codexAgentEnabled?.value == false
        ? _optionsWithoutCodex
        : _kernelOptions;
    if (options.length < 2) return null;
    return KernelChoice(
      options: options,
      selected: kernel.option,
      onSelected: (option) => setKernel(
        _availableKernels.firstWhere(
          (descriptor) => descriptor.id == option.id,
        ),
      ),
    );
  }

  void setKernel(KernelDescriptor descriptor) {
    if (_disposed ||
        kernelLocked ||
        descriptor.id == kernel.id ||
        !_enabled(descriptor) ||
        !_availableKernels.contains(descriptor) ||
        (started && !_handoffKernels.contains(descriptor.id))) {
      return;
    }
    final previous = _active;
    if (started) {
      final kept = _handoff ??= KernelHandoff(
        root: kernel.id,
        cwd: kernelContext.cwd ?? '.',
        id: conversationId!,
      );
      if (kernelContext.resume case final record?) {
        kept.records[kept.root] = record;
      }
      kept.selected = descriptor.id;
      kept.revision++;
    } else {
      _bindings.remove(kernel.id);
      unawaited(previous.subscription.cancel());
      previous.kernel.dispose();
    }
    _active =
        _bindings[descriptor.id] ??
        _connect(
          descriptor,
          Transcript(
            queuedInPlace: _queuedInPlace,
            changes: _handoff == null
                ? [for (final edit in previous.transcript.edits) edit.change]
                : const [],
          ),
          _contextFor(descriptor),
        );
    _layout = null;
    _cache.clear();
    _quietTimer?.cancel();
    openAgents = const [];
    if (_handoff != null) previous.kernel.release();
    if (_views > 0) _kernel.prepare();
    notifyListeners();
  }

  // --- Facets: what the kernel declares ------------------------------------------

  KernelChoice? get models => switch (_kernel) {
    final SelectsModel kernel => _choice(kernel.model),
    _ => null,
  };

  /// Whether picking [model] (one of [models]' options) restarts the
  /// conversation's agent on another upstream.
  bool switchRestarts(String model) => switch (_kernel) {
    final ConfirmsModelSwitch kernel => kernel.switchRestarts(model),
    _ => false,
  };

  /// The model answering in place of the one picked ([models]' selected),
  /// by name, since its safeguards flagged a message; null while the
  /// picked one answers.
  String? get fallbackModel => switch (_kernel) {
    final ReportsModelFallback kernel => kernel.fallbackModel,
    _ => null,
  };

  /// Back to the model picked, from [fallbackModel].
  void endModelFallback() {
    if (_kernel case final ReportsModelFallback kernel) kernel.endFallback();
  }

  KernelChoice? get modes => switch (_kernel) {
    final SelectsMode kernel => _choice(kernel.mode),
    _ => null,
  };

  KernelChoice? get permissions => switch (_kernel) {
    final SelectsPermission kernel => _choice(kernel.permission),
    _ => null,
  };

  ({String id, String label})? get permissionScope => switch (_kernel) {
    final ScopesPermission kernel => kernel.permissionScope,
    _ => null,
  };

  /// The settings that go with [model] (one of [models]' options), in
  /// the order they are picked in: only those with a choice to make.
  List<ModelSettingChoice> modelSettings(String model) => [
    for (final (kind, setting) in _modelSettings)
      if (setting.optionsFor(model) case final options when options.isNotEmpty)
        ModelSettingChoice(
          kind: kind,
          options: options,
          // Another model's own, not the one in use's.
          selected: options
              .where((o) => o.id == setting.selectedFor(model))
              .firstOrNull,
          toggle: setting.toggle,
          onSelected: (option) {
            setting.select(model, option.id);
            if (kind == KernelChoiceKind.context &&
                models?.selected.id == model &&
                setting.selectedFor(model) == option.id) {
              _pickedContext = (model, option.id);
              notifyListeners();
            }
          },
        ),
  ];

  (String, String)? _pickedContext;

  /// A user's explicit model/context choice, not a size reported by the CLI
  /// or restored with the conversation.
  (String model, String option)? takeContextPick() {
    final picked = _pickedContext;
    _pickedContext = null;
    return picked;
  }

  List<(KernelChoiceKind, ModelSetting)> get _modelSettings => [
    if (_kernel case final SelectsContextSize kernel)
      (KernelChoiceKind.context, kernel.contextSize),
    if (_kernel case final SelectsEffort kernel)
      (KernelChoiceKind.effort, kernel.effort),
    if (_kernel case final SelectsFast kernel)
      (KernelChoiceKind.fast, kernel.fast),
  ];

  /// The choice [kind] as it stands, e.g. for a new agent to start with.
  String? selected(KernelChoiceKind kind) => switch (kind) {
    KernelChoiceKind.model => models?.selected.id,
    KernelChoiceKind.mode => modes?.selected.id,
    KernelChoiceKind.permission => permissions?.selected.id,
    KernelChoiceKind.effort ||
    KernelChoiceKind.context ||
    KernelChoiceKind.fast =>
      _modelSettings
          .where((setting) => setting.$1 == kind)
          .firstOrNull
          ?.$2
          .selected,
  };

  KernelChoice? _choice(KernelChoiceSource source) {
    final options = source.options;
    if (options.isEmpty) return null;
    return KernelChoice(
      options: options,
      selected: options.firstWhere(
        (option) => option.id == source.selected,
        orElse: () => options.first,
      ),
      onSelected: (option) => source.select(option.id),
    );
  }

  List<KernelCommand> get commands => switch (_kernel) {
    final ProvidesCommands kernel => kernel.commands,
    _ => const [],
  };

  /// Files matching an `@` query; null when the kernel does not look.
  Future<List<FileSuggestion>> Function(String query)? get suggestFiles =>
      switch (_kernel) {
        final SuggestsFiles kernel => kernel.suggestFiles,
        _ => null,
      };

  ContextUsage? get context => switch (_kernel) {
    final ReportsContext kernel =>
      _transcript.usage ?? ContextUsage(window: kernel.contextWindow, used: 0),
    _ => null,
  };

  /// Cost and account limits; null when the kernel does not report them.
  UsageStats? get stats => switch (_kernel) {
    final ReportsUsage kernel =>
      _transcript.stats ?? UsageStats(limits: kernel.accountLimits),
    _ => null,
  };

  int? qoderRoundCount(QoderEdition edition) => switch (_kernel) {
    final ReportsQoderRounds kernel => kernel.qoderRoundCount(edition),
    _ => null,
  };

  /// Asks for the account's limits now (see [ReportsUsage.refreshUsage]);
  /// done once they came.
  Future<void> refreshUsage() async {
    if (_kernel case final ReportsUsage kernel) {
      await kernel.refreshUsage();
    }
  }

  /// When the usage limit the agent stopped at resets (see
  /// [ReportsUsageLimit]); null with none hit, and while a turn runs.
  DateTime? get usageLimitResetsAt => switch (_kernel) {
    ReportsUsageLimit(:final usageLimitResetsAt) when !isStreaming =>
      usageLimitResetsAt,
    _ => null,
  };

  /// Whether the next message is held to the account's usage limit: not
  /// once on another provider's model.
  bool get usageLimitApplies => switch (_kernel) {
    ReportsUsageLimit(:final usageLimitApplies) => usageLimitApplies,
    _ => true,
  };

  /// Whether an agent on [model] can go on by itself once the usage limit
  /// it stopped at resets: on the account's own plan, or ChatGPT accounts,
  /// which say when.
  bool continuesAfterLimit(String model) => switch (_kernel) {
    final ReportsUsageLimit kernel => kernel.usageLimitAppliesTo(model),
    _ => false,
  };

  bool get acceptsImages => _kernel is AcceptsImages;

  /// What the agent suggests the user send next, at the end of its last
  /// turn (see [ReplySuggestions]): offered while it waits for them, if
  /// they have them on.
  List<String> get replySuggestions {
    if (isStreaming ||
        pendingInteraction != null ||
        !PromptSuggestions.current()) {
      return const [];
    }
    return _lastSuggestions;
  }

  /// The suggestions of the agent's last reply in the current turn: none
  /// once the user has written since. Falls back across earlier text items in
  /// the same turn if the agent appended a trailing note after writing them.
  List<String> get _lastSuggestions =>
      latestReplySuggestions(
        _transcript.length,
        _transcript.itemAt,
      )?.suggestions ??
      const [];

  /// The kernel's MCP servers; null when it has none to manage, empty
  /// until first reported.
  List<McpServer>? get mcpServers => switch (_kernel) {
    final ManagesMcpServers kernel => kernel.mcpServers ?? const [],
    _ => null,
  };

  void refreshMcpServers() {
    if (_kernel case final ManagesMcpServers kernel) kernel.refreshMcpServers();
  }

  void setMcpServerEnabled(McpServer server, bool enabled) {
    if (_kernel case final ManagesMcpServers kernel) {
      kernel.setMcpServerEnabled(server.name, enabled);
    }
  }

  void reconnectMcpServer(McpServer server) {
    if (_kernel case final ManagesMcpServers kernel) {
      kernel.reconnectMcpServer(server.name);
    }
  }

  /// Starts signing in to [server]: the page to open for the user, if any.
  Future<Uri?> authenticateMcpServer(McpServer server) async =>
      switch (_kernel) {
        final ManagesMcpServers kernel => kernel.authenticateMcpServer(
          server.name,
        ),
        _ => null,
      };

  @override
  bool get canEditMessages =>
      _singleNativeHistory && _kernel is RewindsConversation;

  // Native rewind and fork take positions in one session file.
  bool get _singleNativeHistory =>
      _handoff == null ||
      (_handoff!.spans.length == 1 && _handoff!.root == kernel.id);

  /// Messages can be sent while the agent works.
  bool get canQueue => _kernel is QueuesMessages;

  /// When the messages [queued] now are taken up; null with none queued.
  QueuedMessages? get queuedMessages => switch (_kernel) {
    final QueuesMessages kernel => kernel.queuedMessages,
    _ => null,
  };

  bool get canRename => _kernel is RenamesSession;

  /// Whether the conversation can be copied into a new one (see [fork]).
  bool get canFork =>
      _singleNativeHistory &&
      switch (_kernel) {
        final ForksConversation kernel => kernel.canFork,
        _ => false,
      };

  /// Copies the conversation into a new session titled [title] (see
  /// [ForksConversation.fork]): all of it so far, a turn under way with it,
  /// or up to the user's message [before] (by its id) when given; null when
  /// it could not.
  Future<SessionRecord?> fork({required String title, String? before}) async {
    if (_kernel case final ForksConversation kernel when canFork) {
      return kernel.fork(before: before, title: title);
    }
    return null;
  }

  /// Where a fork from the end of the turn item [index] ends (see [fork]):
  /// before the user's next message, by its id, or at the end (null) when
  /// none follows. Null where it cannot be forked there: one that cannot
  /// be forked at all, or a next message of an earlier history read whole,
  /// which has no id.
  ({String? before})? forkCutAfter(int index) {
    if (!canFork) return null;
    for (var i = index + 1; i < _transcript.length; i++) {
      if (_transcript.itemAt(i) is! UserMessageItem) continue;
      return switch (_transcript.idAt(i)) {
        final id? => (before: id),
        null => null,
      };
    }
    return (before: null);
  }

  /// The id of the last item a fork made now would hold (see [fork]): the
  /// last there is but messages still queued. Null with none, or where that
  /// item has no id of its own.
  String? get forkEndsAt {
    for (var i = _transcript.length - 1; i >= 0; i--) {
      if (_transcript.itemAt(i) case UserMessageItem(queued: true)) continue;
      return _transcript.idAt(i);
    }
    return null;
  }

  /// The id of the item at [index], as its kernel gave it; null for one
  /// of an earlier history read whole (see [Transcript.history]).
  String? itemIdAt(int index) => index >= _historyCount
      ? null
      : _history == null
      ? _transcript.idAt(index)
      : _history!.at(index).id;

  // --- Projections ------------------------------------------------------------

  @override
  bool get isStreaming => _transcript.activeTurn != null;

  /// Whether the agent is at work, shown as a turn or not: to stop it now
  /// would cut that short.
  bool get atWork =>
      isStreaming ||
      switch (_kernel) {
        final ReportsWork kernel => kernel.atWork,
        _ => false,
      };

  @override
  bool get isUnprompted => _transcript.activeTurnUnprompted;

  /// Whether the composer may send now.
  bool get canSend =>
      !codexAgentDisabled &&
      health.canSend &&
      !_settling &&
      (!isStreaming || canQueue);

  InteractionRequest? get pendingInteraction => _transcript.pendingInteraction;

  /// The plan the agent last wrote this run, and the sequence it was
  /// reported at: higher each time it writes it again.
  ({String path, int seq})? get plan => _transcript.plan;

  /// The session's Antigravity native swarm snapshot, if any.
  SwarmSnapshot? get swarm => _swarmOverride ?? _transcript.swarm;

  /// Sequence when the swarm first appeared, for opening the Swarm panel once.
  int get swarmSeq => _swarmOverrideSeq ?? _transcript.swarmSeq;

  SwarmSnapshot? _swarmOverride;
  int? _swarmOverrideSeq;

  /// Sets a mock or synthetic swarm snapshot (for widget & screenshot tests).
  @visibleForTesting
  void setSwarmForTest(SwarmSnapshot? snapshot) {
    _swarmOverride = snapshot;
    _swarmOverrideSeq = snapshot == null ? null : (_swarmOverrideSeq ?? 0) + 1;
    notifyListeners();
  }

  /// The plan put to the user for them to start (see [startPlan]): the
  /// last round's, until a message is sent after it.
  @override
  PlanItem? get awaitingPlan {
    if (_kernel is! StartsPlans) return null;
    // Looked up once a change: asked on each, as the turn streams.
    final key = (_transcript, _transcript.version, _transcript.length);
    if (_awaitingPlan case (final at, final plan) when at == key) return plan;
    PlanItem? found;
    for (var i = _transcript.length - 1; i >= 0; i--) {
      final item = _transcript.itemAt(i);
      if (item is UserMessageItem) break;
      if (item is PlanItem) {
        if (item.status == PlanStatus.awaiting) found = item;
        break;
      }
    }
    _awaitingPlan = (key, found);
    return found;
  }

  ((Transcript, int, int), PlanItem?)? _awaitingPlan;

  /// Whether the plan awaiting can be started now: not while the turn
  /// that put it is still under way.
  @override
  bool get canStartPlan => awaitingPlan != null && !isStreaming;

  /// Starts the plan awaiting: out of planning, into building with the
  /// approvals and the model picked, [text] sent to say so.
  @override
  void startPlan(String text) {
    if (!canStartPlan) return;
    (_kernel as StartsPlans).startBuilding();
    send(ComposerMessage(text: text), fromUser: true);
  }

  /// Sequence of the last turn to end, to tell whether it was seen.
  int get lastTurnEndSeq => _lastEnd;

  /// What the agent said last, if it said anything after the last message
  /// sent (this run, or in the history read).
  String? get lastReply {
    for (var i = _historyCount - 1; i >= 0; i--) {
      switch (itemAt(i)) {
        case UserMessageItem():
          return null;
        case AssistantTextItem(:final text) when text.trim().isNotEmpty:
          return text;
        default:
      }
    }
    return null;
  }

  /// All the agent said in its last turn, its texts in order, as the next
  /// message answers it; null for nothing said since the last message sent.
  String? get lastTurnReply {
    final texts = <String>[];
    for (var i = _historyCount - 1; i >= 0; i--) {
      final item = itemAt(i);
      if (item is UserMessageItem) break;
      if (item is AssistantTextItem && item.text.trim().isNotEmpty) {
        texts.add(item.text.trim());
      }
    }
    return texts.isEmpty ? null : texts.reversed.join('\n\n');
  }

  /// Whether the last turn to end was stopped rather than done.
  bool get lastTurnInterrupted => _lastInterrupted;

  /// Whether the last turn to end was one the agent took up on its own,
  /// e.g. about a background subagent's report.
  bool get lastTurnUnprompted => _lastUnprompted;

  /// The history, and a status row at its end while a turn runs: the agent
  /// is live. Hidden (but there, to come and go smoothly) where something
  /// else says so, or it would only flash.
  @override
  int get itemCount => _historyCount + (isStreaming ? 1 : 0);

  @override
  ChatItem itemAt(int index) {
    if (index < _historyCount) {
      return _history?.at(index).item ?? _transcript.itemAt(index);
    }
    // Waiting on its model unless its kernel says otherwise.
    final output = _transcript.output;
    return switch (_transcript.activity?.kind) {
      KernelActivityKind.compacting => LiveStatusItem(
        'Compacting conversation',
        visible: _statusVisible,
        output: output,
        startedAt: _transcript.turnStartedAt,
      ),
      _ => LiveStatusItem(
        'Planning next move',
        whimsical: true,
        visible: _statusVisible,
        output: output,
        startedAt: _transcript.turnStartedAt,
        cue: MusingCue.after(_last),
      ),
    };
  }

  /// Not while the agent waits on the user; nor after a thought under way,
  /// which says so itself; nor after its text, unless all has been quiet
  /// for [quietAfterText].
  bool get _statusVisible {
    if (pendingInteraction != null) return false;
    return switch (_last) {
      ThinkingItem() => !_transcript.isStreamingAt(_transcript.length - 1),
      AssistantTextItem() => _quiet,
      _ => true,
    };
  }

  /// Tasks running beside the conversation, gone once they end (their
  /// outcome stays on their step); null when the kernel runs none.
  List<KernelTask>? get tasks {
    if (_kernel is! RunsBackgroundTasks) return null;
    return _cached(
      #tasks,
      () => [
        for (final task in _transcript.tasks)
          if (task.background && task.status == CommandStatus.running) task,
      ],
    );
  }

  /// Background commands, including completed ones for their output tabs
  /// (until cleared, [clearTasks]).
  List<KernelTask> get terminalTasks => _cached(
    #terminalTasks,
    () => [
      for (final task in _transcript.tasks)
        if (task.background &&
            task.kind == KernelTaskKind.command &&
            !_clearedTasks.contains(task.id))
          task,
    ],
  );

  /// The background commands ended and cleared from [terminalTasks], by id.
  final Set<String> _clearedTasks = {};

  void stopTask(KernelTask task) {
    if (!canStopTask(task)) return;
    if (_kernel case final RunsBackgroundTasks kernel) kernel.stopTask(task.id);
  }

  /// Whether stopping the running turn also stops running background tasks.
  bool get stopEndsBackgroundTasks => switch (_kernel) {
    final RunsBackgroundTasks kernel => kernel.interruptStopsBackgroundTasks,
    _ => false,
  };

  /// Takes [tasks] that have ended (done, failed, stopped) off
  /// [terminalTasks]: those running stay.
  void clearTasks(Iterable<KernelTask> tasks) {
    var cleared = false;
    for (final task in tasks) {
      if (task.status == CommandStatus.running) continue;
      cleared |= _clearedTasks.add(task.id);
    }
    if (!cleared) return;
    _cache.remove(#terminalTasks);
    notifyListeners();
  }

  /// Moves what the item at [index] runs (a command, a subagent) to the
  /// background, so the turn goes on; null unless the kernel reports it
  /// running in the foreground.
  @override
  VoidCallback? moveToBackgroundAt(int index) =>
      moveToBackgroundOf(_activeItemId(index));

  /// As [moveToBackgroundAt], for what the tool call [id] runs, wherever it
  /// shows (e.g. in a subagent).
  VoidCallback? moveToBackgroundOf(String? id) {
    if ((_kernel, _runningTask(id)) case (
      final RunsBackgroundTasks kernel,
      KernelTask(background: false),
    )) {
      return () => kernel.moveToBackground(id!);
    }
    return null;
  }

  ({AgentItem agent, List<String> path})? agentOf(KernelTask task) =>
      SubagentFeed.agentOf(this, task);

  /// The command the tool call [id] ran, in the conversation itself: what a
  /// background command's task does.
  String? commandOf(String? id) {
    final index = id == null ? null : _transcript.indexOf(id);
    if (index == null) return null;
    return switch (_transcript.itemAt(index)) {
      TerminalItem(:final command) when command.isNotEmpty => command,
      _ => null,
    };
  }

  /// Stops the subagent at [index]; null unless it runs as a task.
  @override
  VoidCallback? stopAt(int index) => stopOf(_activeItemId(index));

  String? _activeItemId(int index) =>
      index < _historyCount &&
          (_history == null || _history!.at(index).kernel == kernel.id)
      ? itemIdAt(index)
      : null;

  /// Stops what the tool call [id] runs, e.g. a subagent; null unless it
  /// runs as a task the kernel can stop.
  VoidCallback? stopOf(String? id) => switch (_runningTask(id)) {
    final task? when _kernel is RunsBackgroundTasks && canStopTask(task) =>
      () => stopTask(task),
    _ => null,
  };

  /// Whether [task] can be stopped directly by the user from the UI.
  bool canStopTask(KernelTask task) => task.stoppable;

  KernelTask? _runningTask(String? toolUseId) => toolUseId == null
      ? null
      : _transcript.tasks
            .where(
              (task) =>
                  task.toolUseId == toolUseId &&
                  task.status == CommandStatus.running,
            )
            .firstOrNull;

  /// The goal the agent works toward (`/goal`), if any: just met, it is
  /// still here, met, until [dismissGoal].
  KernelGoal? get goal => switch (_transcript.goal) {
    final goal? when !identical(goal, _dismissedGoal) => goal,
    _ => null,
  };
  KernelGoal? _dismissedGoal;

  /// Hides the [goal] there is; a new one shows again.
  void dismissGoal() {
    if (goal == null) return;
    _dismissedGoal = _transcript.goal;
    notifyListeners();
  }

  /// Sets [condition] as the goal, in place of any there is, and sets the
  /// agent to work toward it. At once: Claude Code takes up `/goal` only
  /// between turns.
  void setGoal(String condition) => send(
    ComposerMessage(text: '/goal ${condition.trim()}'),
    now: true,
    fromUser: true,
  );

  /// Clears the goal there is, at once.
  void clearGoal() => send(
    const ComposerMessage(text: '/goal clear'),
    now: true,
    fromUser: true,
  );

  /// The project's directory, which [fileChanges]' paths are in (on its
  /// host, for a remote one).
  String? get root =>
      _activeReview?.root ??
      switch (kernelContext.cwd) {
        final cwd? => RemoteLocation.pathOf(cwd),
        null => null,
      };

  /// Files changed and neither kept nor undone, one entry per file, with
  /// absolute paths where the project is known: as the review of the
  /// project has them, else as the kernel reported them.
  List<FileChange> get fileChanges {
    if (_activeReview case final review?) return review.changes;
    return _cached(#fileChanges, () {
      final byPath = <String, FileChange>{};
      for (final (seq: _, :change, turnId: _) in _pendingEdits) {
        final path = _absolute(change.path);
        final before = byPath[path];
        byPath[path] = FileChange(
          path: path,
          added: (before?.added ?? 0) + change.added,
          removed: (before?.removed ?? 0) + change.removed,
        );
      }
      return byPath.values.toList();
    });
  }

  /// The files changed and neither kept nor undone, each with the turn
  /// that changed it (its id) and what that turn was asked, in the order
  /// they were changed: what the IDE's changelists of turns are made of.
  List<({String turn, String request, String path})> get turnEdits =>
      _cached(#turnEdits, () {
        return [
          for (final (seq: _, :change, :turnId) in _pendingEdits)
            if (turnId != null)
              (
                turn: turnId,
                request: _transcript.turnMessage(turnId)?.text ?? '',
                path: _absolute(change.path),
              ),
        ];
      });

  /// The files the agent read or changed (or was given: a picture a tool
  /// returned, saved), absolute: what its text may link to outside the
  /// project, and where a file it names by a path gone wrong (relative to
  /// some other folder) may be.
  ///
  /// The same list while they stay the same, as the reply streams: what
  /// looks a path up in it indexes each list once (FileOpenScope).
  List<String> get filesSeen => _cached(#filesSeen, () {
    final files = {
      for (var i = 0; i < _transcript.length; i++)
        if (_transcript.itemAt(i) case ToolCallItem(
          :final path,
          :final imageFiles,
        )) ...[
          if (path != null && path.isNotEmpty) _absolute(path),
          // The pictures the CLI saved for it: the agent may link them.
          for (final file in imageFiles) _absolute(file),
        ],
      for (final edit in _transcript.edits) _absolute(edit.change.path),
    }.toList();
    if (listEquals(files, _filesSeen)) return _filesSeen;
    return _filesSeen = files;
  });
  List<String> _filesSeen = const [];

  /// [path] absolute, on the project's host (a remote project's paths are
  /// its host's).
  /// How the project's paths are spelled: its host's way (POSIX) for a
  /// remote one, this machine's otherwise.
  p.Context get paths => switch (kernelContext.cwd) {
    final cwd? => RemoteLocation.pathsOf(cwd),
    null => p.context,
  };

  String _absolute(String path) {
    final cwd = kernelContext.cwd;
    if (cwd == null) return path;
    final paths = RemoteLocation.pathsOf(cwd);
    path = nativePath(path, paths);
    return paths.normalize(
      paths.isAbsolute(path)
          ? path
          : paths.join(RemoteLocation.pathOf(cwd), path),
    );
  }

  Iterable<({int seq, FileChange change, String? turnId})> get _pendingEdits {
    final settled = math.max(_keptSeq, _transcript.revertedSeq);
    return _transcript.edits.where(
      (edit) =>
          edit.seq > settled &&
          edit.seq > (_keptPaths[_absolute(edit.change.path)] ?? -1),
    );
  }

  void keepAllChanges() {
    _keptSeq = _transcript.lastSeq;
    _keptPaths.clear();
    if (_activeReview case final review?) unawaited(review.keepAll());
    _cache.clear();
    notifyListeners();
  }

  /// Keeps the changes to [changes]' files: they are no longer listed.
  void keepChanges(List<FileChange> changes) {
    if (_activeReview case final review?) {
      unawaited(review.keep([for (final change in changes) change.path]));
      return;
    }
    for (final change in changes) {
      _keptPaths[change.path] = _transcript.lastSeq;
    }
    _cache.clear();
    notifyListeners();
  }

  /// Puts the pending changes back; null when there is no way to.
  VoidCallback? get undoAllChanges {
    if (_activeReview case final review?) {
      if (!review.changes.any((change) => change.tracked)) return null;
      return () => unawaited(review.undoAll());
    }
    if ((_kernel, _pendingEdits.firstOrNull?.turnId) case (
      final RevertsChanges kernel,
      final since?,
    )) {
      return () => kernel.revertChanges(sinceTurn: since);
    }
    return null;
  }

  /// Puts [changes]' files back; null when files cannot be undone one by
  /// one (no review of the project).
  ValueChanged<List<FileChange>>? get undoChanges => switch (_activeReview) {
    final review? => (changes) => unawaited(
      review.undo([for (final change in changes) change.path]),
    ),
    null => null,
  };

  /// Reads the text of [change]'s file before the agent changed it, for a
  /// diff; null when it is not known.
  Future<String> Function()? originalOf(FileChange change) =>
      _activeReview?.original(change.path);

  /// The review of the agent's changes while it holds (the editor keeps
  /// and undoes them part by part with it); null without one.
  ChangeReview? get changeReview => _activeReview;

  final Map<Symbol, Object> _cache = {};
  int _cacheVersion = -1;

  /// The number of the last image in the conversation (0 before any): a
  /// new one is numbered on from it, as Claude Code numbers what is pasted.
  /// Counts what its messages say (`[Image #3]`) too, as Claude Code does.
  int get lastImageNumber => _cached(#lastImageNumber, () {
    var last = 0;
    for (var i = 0; i < _historyCount; i++) {
      if (itemAt(i) case UserMessageItem(:final text, :final images)) {
        for (final image in images) {
          last = math.max(last, image.number ?? 0);
        }
        for (final match in imageReferencePattern.allMatches(text)) {
          last = math.max(last, int.parse(match[1]!));
        }
      }
    }
    return last;
  });

  T _cached<T extends Object>(Symbol key, T Function() compute) {
    if (_cacheVersion != _transcript.version) {
      _cache.clear();
      _cacheVersion = _transcript.version;
    }
    return _cache.putIfAbsent(key, compute) as T;
  }

  // --- Commands ---------------------------------------------------------------

  /// What the agent is told of where the user writes [from]: on the phone
  /// still, a word ([UserPlace.stillOnPhone]); at the computer still,
  /// nothing, nor of the computer before any other (as its system prompt
  /// has it); nothing for a message the app sent.
  List<String> _placeNotes(UserPlace? from) {
    if (from == UserPlace.phone && _active.toldPlace == UserPlace.phone) {
      return const [UserPlace.stillOnPhone];
    }
    if (from == null || from == _active.toldPlace) return const [];
    final before = _active.toldPlace;
    _active.toldPlace = from;
    if (before == null && from == UserPlace.computer) return const [];
    return [from.note];
  }

  List<String> _suggestionNotes(bool wanted) {
    final notes = ReplySuggestions.notes(
      wanted: wanted,
      told: _active.toldToSuggest,
      suggested: _active.toldToSuggest == null && _lastSuggestions.isNotEmpty,
    );
    if (notes.isNotEmpty) _active.toldToSuggest = wanted;
    return notes;
  }

  /// What the agent is told of [editor], the file open beside the chat now:
  /// nothing where it was told so already, nor of no file before any.
  List<String> _editorNotes(OpenEditor? editor) {
    if (_active.toldOfEditor ? editor == _active.toldEditor : editor == null) {
      return const [];
    }
    _active.toldOfEditor = true;
    _active.toldEditor = editor;
    return [editor?.note ?? OpenEditor.closedNote];
  }

  /// Only direct user submissions invalidate unsent history edits. Background
  /// wakeups, scheduled tasks, queue promotion and edit resends do not.
  int get userSendSeq => _userSendSeq;
  int _userSendSeq = 0;

  /// Sends [message]; [now], taken up at once, the turn running stopped
  /// for it (rather than queued behind it). With a plan awaiting (see
  /// [awaitingPlan]), it says what should change in it.
  ///
  /// [editor] gives the file open in the editor beside the chat, where
  /// there is one; the agent is told of it as it changes. [from], where
  /// the user wrote it (null for what the app sends): the agent is told as
  /// that changes ([UserPlace]). [notes] go to the agent with it, not
  /// shown (each a `<system-reminder>`). [suggestReplies] is the sending
  /// desktop's preference, when the user is connected from another computer.
  String? send(
    ComposerMessage message, {
    bool now = false,
    OpenEditor? Function()? editor,
    UserPlace? from,
    List<String> notes = const [],
    bool? suggestReplies,
    bool fromUser = false,
    List<String>? beforeQueued,
  }) {
    if (message.isEmpty || !canSend) return null;
    int? targetIndex;
    final isAgentMessage = message.text.trimLeft().startsWith('<agent-message');
    final before = beforeQueued ?? _editBeforeIds;
    if (!isAgentMessage && before != null) {
      if (beforeQueued == null) _editBeforeIds = null;
      if (!now) {
        final current = queued;
        for (final afterId in before) {
          final at = current.indexWhere((item) => item.$1 == _liveId(afterId));
          if (at >= 0) {
            targetIndex = at;
            break;
          }
        }
      }
    }
    // Not with a command the agent's CLI takes up itself (`/compact` folds
    // it into a summary): told with the next message. One that takes none
    // (Codex) has its model read what is typed.
    final context = _kernel is ProvidesCommands && _isCommand(message.text)
        ? null
        : _history?.contextFor(kernel.id, _toldThrough(kernel.id));
    final turn = KernelTurn(
      id: newTurnId(),
      // Pastes too long to send, kept in files the agent reads; a remote
      // project's agent cannot, and is sent them inline.
      text: switch (kernelContext.cwd) {
        final cwd? when RemoteLocation.isRemote(cwd) => PasteStore.inline(
          message.text.trim(),
        ),
        _ => PasteStore.offload(message.text.trim()),
      },
      mentions: message.mentions,
      images: acceptsImages ? message.images : const [],
      now: now,
      notes: [
        ?context?.note,
        ...notes,
        ?_imageFilesNote(message.images),
        ..._placeNotes(from),
        if (editor != null) ..._editorNotes(editor()),
        if (from != null)
          ..._suggestionNotes(suggestReplies ?? PromptSuggestions.current()),
      ],
    );
    if (context != null) {
      _pendingContext[turn.id] = (kernel: kernel.id, through: context.through);
    }
    final direct = fromUser && !isAgentMessage;
    if (direct) _userSendSeq++;
    _dispatch(turn, targetIndex);
    if (direct && !_disposed) notifyListeners();
    return turn.id;
  }

  void _dispatch(KernelTurn turn, int? targetIndex) {
    _handoff?.sent(kernel.id, turn.id);
    _layout = null;
    if (targetIndex != null && canQueue && !_transcript.queuedInPlace) {
      _queueOrder.insert(targetIndex.clamp(0, _queueOrder.length), turn.id);
    }
    _kernel.send(turn);
    if (_kernel case final QueuesMessages kernel when targetIndex != null) {
      kernel.moveQueued(turn.id, _liveIndex(targetIndex));
    }
  }

  /// Where the agent finds [images] as files: they reach it as pictures
  /// alone, and a tool that wants a file (an upload, an attachment) had it
  /// look for one on the disk (#1129). None for a remote project's, which
  /// cannot read this machine's files.
  String? _imageFilesNote(List<ImageAttachment> images) {
    if (images.isEmpty || RemoteLocation.isRemote(kernelContext.cwd ?? '')) {
      return null;
    }
    final lines = [
      for (final (i, image) in images.indexed)
        if (PasteStore.saveImage(image.bytes, image.mediaType) case final path?)
          '${switch (image.number) {
            final number? => imageReference(number),
            null => 'Image ${i + 1}',
          }}: $path',
    ];
    if (lines.isEmpty) return null;
    return '<system-reminder>The images attached to this message are also '
        'saved as files, for when a file is needed rather than what you see '
        '(to upload or attach it, say):\n${lines.join('\n')}\n'
        '</system-reminder>';
  }

  /// What runs one of the agent's commands (`/compact`, `/goal …`), for an
  /// agent that takes commands ([ProvidesCommands]). Not a path
  /// (`/usr/bin/…`).
  static final _command = RegExp(r'^/[\w:.-]+(?:\s|$)');
  static bool _isCommand(String text) => _command.hasMatch(text.trimLeft());

  static final _random = math.Random.secure();

  /// A random UUID (v4): kernels may use it as the message's id.
  static String newTurnId() {
    String hex(int length) =>
        [for (var i = 0; i < length; i++) _random.nextInt(16).toRadixString(16)]
            .join();
    final variant = (8 + _random.nextInt(4)).toRadixString(16);
    return '${hex(8)}-${hex(4)}-4${hex(3)}-$variant${hex(3)}-${hex(12)}';
  }

  final _queueOrder = <String>[];
  // Only drafts successfully withdrawn from the kernel live here.
  final _held = <String, ({UserMessageItem item, KernelTurn turn})>{};
  final _holding = <String>{};
  // A linked desktop or an open edit can still refer to a pre-reorder id.
  final _queuedAliases = <String, String>{};

  String _liveId(String id) => _queuedAliases[id] ?? id;

  void _forgetSlot(String id) {
    _queueOrder.remove(id);
    _queuedAliases.removeWhere((_, current) => current == id);
  }

  void _replaceSlot(String oldId, String newId) {
    final index = _queueOrder.indexOf(oldId);
    if (index < 0) return;
    _queueOrder[index] = newId;
    _queuedAliases.updateAll((_, id) => id == oldId ? newId : id);
    _queuedAliases[oldId] = newId;
    if (_pendingContext.remove(oldId) case final context?) {
      _pendingContext[newId] = context;
    }
    _handoff?.identified(kernel.id, oldId, newId);
  }

  int _liveIndex(int index) => _held.isEmpty
      ? index
      : _queueOrder.take(index).where((id) => !_held.containsKey(id)).length;

  /// Unlike a held draft, these keep a scheduled run or a session tool busy.
  bool get hasQueuedWork => _transcript.hasQueued;

  /// The visual queue includes drafts no longer owned by the kernel.
  List<(String, UserMessageItem)> get queued {
    final live = _transcript.queued;
    if (_held.isEmpty) return live;
    final items = {for (final (id, item) in live) id: item};
    return [
      for (final id in _queueOrder)
        if (_held[id]?.item ?? items[id] case final item?) (id, item),
    ];
  }

  Future<bool> setQueuedHeld(String id, {required bool held}) async {
    id = _liveId(id);
    if (_holding.contains(id)) return false;
    if (!held) {
      return _held.containsKey(id) ? _resumeHeld(id) : _queueOrder.contains(id);
    }
    if (_held.containsKey(id)) return true;
    final item = _transcript.queued
        .where((row) => row.$1 == id)
        .firstOrNull
        ?.$2;
    if (item == null || item.fromAgent != null || item.fromSession != null) {
      return false;
    }
    final agent = switch (_kernel) {
      final QueuesMessages queue => queue,
      _ => null,
    };
    if (agent == null) return false;
    final turn = agent.queuedTurn(id);
    if (turn == null) return false;
    // ItemRemoved can arrive before the cancellation reply. Don't claim the
    // draft until the kernel confirms it wasn't already taken up.
    _holding.add(id);
    try {
      if (!await agent.cancelQueued(id) ||
          _disposed ||
          !identical(agent, _kernel) ||
          !_queueOrder.contains(id)) {
        return false;
      }
      _held[id] = (item: item.copyWith(held: true), turn: turn);
      notifyListeners();
      return true;
    } finally {
      _holding.remove(id);
      if (!_held.containsKey(id) &&
          !_transcript.queued.any((row) => row.$1 == id)) {
        _queueOrder.remove(id);
      }
    }
  }

  bool _resumeHeld(String id, {bool now = false}) {
    final turn = _held[id]?.turn;
    if (turn == null ||
        !canSend ||
        (turn.images.isNotEmpty && !acceptsImages)) {
      return false;
    }
    final index = _queueOrder.indexOf(id);
    if (index < 0) return false;
    final next = KernelTurn(
      id: newTurnId(),
      text: turn.text,
      images: turn.images,
      mentions: turn.mentions,
      notes: turn.notes,
    );
    _held.remove(id);
    _replaceSlot(id, next.id);
    _queueOrder.remove(next.id);
    _dispatch(next, isStreaming && !now ? index : null);
    if (_kernel case final QueuesMessages kernel when now) {
      kernel.sendQueuedNow(next.id);
    }
    notifyListeners();
    return true;
  }

  /// Takes back the queued message [id]; returns whether it was cancelled
  /// before starting.
  Future<bool> cancelQueued(String id) async {
    id = _liveId(id);
    if (_holding.contains(id)) return false;
    if (_held.remove(id) != null) {
      _forgetSlot(id);
      _pendingContext.remove(id);
      notifyListeners();
      return true;
    }
    if (_kernel case final QueuesMessages kernel) {
      return _cancelled(id, await kernel.cancelQueued(id));
    }
    return false;
  }

  /// Whether the queued message [id] was taken back: what it was to tell
  /// the agent of the other's work is then still to be told.
  bool _cancelled(String id, bool cancelled) {
    if (cancelled) {
      _pendingContext.remove(id);
      // The backend may have confirmed an automatic error hold while an
      // explicit cancel or edit was waiting for the same acknowledgement.
      if (_held.remove(id) != null) {
        _forgetSlot(id);
        notifyListeners();
      }
    }
    return cancelled;
  }

  /// Queued ids that followed a message taken back via [editQueued]: resending
  /// from the composer places the edited message ahead of the first of these
  /// still waiting in the queue instead of appending it to the end.
  List<String>? _editBeforeIds;

  void _draftChanged() {
    if (_editBeforeIds == null) return;
    if (draft.pendingMessage == null &&
        (draft.content?.trim().isEmpty ?? true) &&
        draft.images.isEmpty) {
      _editBeforeIds = null;
    }
  }

  /// Takes back the queued message [id] to be edited: into the composer's
  /// [draft], once taken back (not if it started meanwhile). Remembers its
  /// slot in the queue so resending restores its original order.
  Future<void> editQueued(String id) async {
    id = _liveId(id);
    final queued = this.queued;
    final index = queued.indexWhere((item) => item.$1 == id);
    if (index < 0) return;
    final message = queued[index].$2;
    final afterIds = [
      for (var i = index + 1; i < queued.length; i++) queued[i].$1,
    ];
    if (await cancelQueued(id) && !_disposed) {
      _editBeforeIds = afterIds;
      draft.restore(message.text, message.images);
    }
  }

  /// A linked editor keeps the original waiting until Submit. Preserve its
  /// host-side pictures and position without consuming the host's own edit.
  Future<bool> replaceQueuedText(
    String id,
    String text, {
    UserPlace? from,
  }) async {
    id = _liveId(id);
    final waiting = queued;
    final index = waiting.indexWhere((row) => row.$1 == id);
    if (index < 0 || text.trim().isEmpty || !canSend) return false;
    final original = waiting[index].$2;
    if (original.fromAgent != null ||
        (original.images.isNotEmpty && !acceptsImages)) {
      return false;
    }
    if (original.held) {
      final turn = _held[id]?.turn;
      if (turn == null) return false;
      final edited = RemoteLocation.isRemote(kernelContext.cwd ?? '')
          ? PasteStore.inline(text.trim())
          : PasteStore.offload(text.trim());
      _held[id] = (
        turn: KernelTurn(
          id: id,
          text: edited,
          images: turn.images,
          mentions: turn.mentions,
          notes: turn.notes,
        ),
        item: original.copyWith(text: edited),
      );
      notifyListeners();
      return true;
    }
    final following = waiting.skip(index + 1).map((row) => row.$1).toList();
    if (!await cancelQueued(id) || _disposed) return false;
    final replacement = send(
      ComposerMessage(text: text, images: original.images),
      from: from,
      beforeQueued: following,
    );
    return replacement != null;
  }

  /// Takes up the queued message [id] now: the turn running stops for it.
  void sendQueuedNow(String id) {
    id = _liveId(id);
    if (_holding.contains(id)) return;
    if (_held.containsKey(id)) {
      _resumeHeld(id, now: isStreaming);
      return;
    }
    if (_kernel case final QueuesMessages kernel) kernel.sendQueuedNow(id);
  }

  /// Puts the queued message [id] at [index] among those queued: the next
  /// first.
  void moveQueued(String id, int index) {
    id = _liveId(id);
    if (_holding.isNotEmpty) return;
    if (_held.isNotEmpty) {
      if (!_queueOrder.remove(id)) return;
      final target = index.clamp(0, _queueOrder.length);
      _queueOrder.insert(target, id);
      if (!_held.containsKey(id)) {
        (_kernel as QueuesMessages).moveQueued(id, _liveIndex(target));
      }
      notifyListeners();
      return;
    }
    if (_kernel case final QueuesMessages kernel) kernel.moveQueued(id, index);
  }

  /// Resends the user message at [index] as [message]: everything after it
  /// is discarded and the turn runs again from there. With [revertFiles],
  /// what those turns did to the files is undone first (see
  /// [ChangeReview.rewind]); else it is left, as the user's.
  @override
  void editMessage(
    int index,
    ComposerMessage message, {
    UserPlace? from,
    bool revertFiles = false,
  }) {
    if (_kernel case final RewindsConversation kernel
        when canEditMessages &&
            !message.isEmpty &&
            itemAt(index) is UserMessageItem) {
      stop();
      var turns = 0;
      String? lastSeen;
      for (var i = index; i < _transcript.length; i++) {
        if (_transcript.itemAt(i) case UserMessageItem(:final queued)) {
          turns++;
          if (!queued) lastSeen = _transcript.idAt(i) ?? lastSeen;
        }
      }
      final dropped = _turnsFrom(index);
      // Sent once the agent has gone back: turned down, it would follow
      // all of the conversation.
      unawaited(
        kernel
            .rewind(
              itemId: _transcript.idAt(index) ?? '$index',
              index: index,
              turns: turns,
              lastSeen: lastSeen,
            )
            .then((rewound) async {
              if (!rewound || _disposed) return;
              if (_activeReview case final review?) {
                if (revertFiles) {
                  // What a turn stopped just now may still be writing.
                  await review.look();
                  await review.rewind(dropped);
                } else {
                  await review.forgetTurns(dropped);
                }
              }
              if (!_disposed) send(message, from: from);
            }),
      );
    }
  }

  /// The user messages from [index] on (by their ids): the turns they
  /// began.
  Set<String> _turnsFrom(int index) => {
    for (var i = index; i < _transcript.length; i++)
      if (_transcript.itemAt(i) is UserMessageItem) ?_transcript.idAt(i),
  };

  /// What sending the message at [index] again could put back of the
  /// files the turns from it on changed: empty when nothing.
  @override
  Future<List<RewindFile>> rewindPlanAt(int index) async {
    final review = _activeReview;
    if (review == null ||
        !canEditMessages ||
        index >= _transcript.length ||
        _transcript.itemAt(index) is! UserMessageItem) {
      return const [];
    }
    final turns = _turnsFrom(index);
    if (!review.changedIn(turns)) return const [];
    return review.planRewind(turns);
  }

  /// The user message whose turn the agent's edits are of now: the last
  /// taken up (one the agent takes up on its own goes with it).
  String? get _editTurn {
    for (var i = _transcript.length - 1; i >= 0; i--) {
      if (_transcript.itemAt(i) case UserMessageItem(queued: false)) {
        return _transcript.idAt(i);
      }
    }
    return null;
  }

  void stop() => _kernel.cancel();

  void answer(InteractionAnswer answer) {
    if (pendingInteraction case final request?) {
      _kernel.answer(request.id, answer);
    }
  }

  void rename(String title) {
    if (_kernel case final RenamesSession kernel) kernel.rename(title);
  }

  String? _renamed;

  /// The name it was last given in the agent itself (Claude Code's
  /// `/rename`), once: null after.
  String? takeRenamed() {
    final renamed = _renamed;
    _renamed = null;
    return renamed;
  }

  /// The conversation is deleted: what its review kept goes too.
  void discardChanges() => unawaited(_review?.discard());

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _held.clear();
    _queuedAliases.clear();
    _queueOrder.clear();
    _codexAgentEnabled?.removeListener(_codexAgentChanged);
    draft.removeListener(_draftChanged);
    _quietTimer?.cancel();
    _review
      ?..removeListener(_reviewChanged)
      ..dispose();
    for (final binding in _bindings.values) {
      unawaited(binding.subscription.cancel());
      binding.kernel.dispose();
    }
    super.dispose();
  }
}

class _KernelBinding {
  _KernelBinding(this.kernel, this.transcript);
  final AgentKernel kernel;
  final Transcript transcript;
  late final StreamSubscription<KernelEvent> subscription;
  OpenEditor? toldEditor;
  bool toldOfEditor = false;
  UserPlace? toldPlace;
  bool? toldToSuggest;
  bool checkedBoundaries = false;
  bool readingBoundary = false;
  int keptSeq = -1;
  final keptPaths = <String, int>{};
}

/// What [session]'s agent tells of its edits as it makes them, for the
/// review of its changes (opened for them, where it was not yet).
class _ReviewWatch implements EditWatch {
  _ReviewWatch(this.session);

  final ChatSession session;

  Future<ChangeReview?> _review() async {
    final review = await session._startReview();
    review?.session = session.conversationId;
    return review;
  }

  @override
  Future<void> beforeEdit(String path) async {
    final turn = session._editTurn;
    return (await _review())?.before(path, turn: turn);
  }

  @override
  Future<void> afterEdit(String path) async {
    final turn = session._editTurn;
    return (await _review())?.after(path, turn: turn);
  }
}
