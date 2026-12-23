import 'dart:async';
import 'dart:math' as math;

import 'package:bao_remote/acp.dart' show AcpError;
import 'package:flutter/material.dart';

import '../../chat/chat_models.dart';
import '../../chat/composer/paste_store.dart';
import '../../models/model_provider.dart' show effortLabel;
import '../agent_kernel.dart';
import '../kernel_event.dart';
import '../kernel_types.dart';
import 'codex_client.dart';

/// Adapts a local `codex app-server` and its stored threads to [AgentKernel].
class CodexKernel
    with KernelEventSource
    implements
        AgentKernel,
        SelectsModel,
        SelectsEffort,
        SelectsMode,
        SelectsPermission,
        ReportsContext,
        LoadsHistory,
        AcceptsImages {
  CodexKernel(this.descriptor, this._context, {required StartCodex start})
    : _startTransport = start,
      _threadId = _context.resume?.id;

  @override
  final KernelDescriptor descriptor;
  final KernelContext _context;
  final StartCodex _startTransport;
  Future<CodexClient>? _opening;
  CodexClient? _client;
  Future<void> _stopped = Future.value();
  bool _disposed = false;
  bool _releaseWhenIdle = false;
  bool _threadLoaded = false;
  bool _cancelRequested = false;
  bool _startingTurn = false;
  bool _interrupting = false;
  bool _needsLogin = false;
  String? _provider;
  String? _selectedModel;
  final _modelEfforts =
      <String, ({List<KernelOption> options, String? defaultEffort})>{};
  final _pickedEfforts = <String, String>{};
  final _reportedEfforts = <String, String>{};
  String? _historyCursor;
  bool _historyLoaded = false;
  Future<void>? _earlier;
  final Set<String> _historyIds = {};

  @override
  late final LocalChoice model = LocalChoice(
    [],
    onChanged: (id) {
      _selectedModel = id;
      emitInfoChanged();
    },
  );

  @override
  late final ModelSetting effort = _CodexEffort(this);

  @override
  late final KernelChoiceSource mode = LocalChoice(
    _modes,
    selected: _context.settings[KernelChoiceKind.mode.name],
    onChanged: (_) => emitInfoChanged(),
  );

  late final _permission = LocalChoice(
    _permissions,
    selected: [
      _context.settings[KernelChoiceKind.permission.name],
      // A new agent's shared one is Claude Code's: else, as last picked here.
      _context.settings[kernelSettingKey(
        KernelChoiceKind.permission,
        descriptor.id,
      )],
    ].where((id) => _permissions.any((option) => option.id == id)).firstOrNull,
    onChanged: (_) => emitInfoChanged(),
  );

  final _readOnlyPermission = LocalChoice(const []);

  @override
  KernelChoiceSource get permission =>
      mode.selected == 'ask' ? _readOnlyPermission : _permission;

  @override
  KernelHealth get health => _health;
  KernelHealth _health = KernelHealth.idle;

  @override
  String? get sessionId => _threadId;

  @override
  Future<void> get stopped => _stopped;

  @override
  void prepare() {
    _releaseWhenIdle = false;
    unawaited(_ready().then<void>((_) {}, onError: (Object _) {}));
  }

  @override
  void release() {
    _releaseWhenIdle = true;
    _releaseIfIdle();
  }

  @override
  void restart() {
    if (_turn != null || _disposed) return;
    _disconnect();
    prepare();
  }

  void _releaseIfIdle() {
    if (_releaseWhenIdle &&
        _turn == null &&
        _earlier == null &&
        health.status != KernelHealthStatus.starting) {
      _disconnect();
      if (health.status != KernelHealthStatus.failed) {
        _setHealth(KernelHealth.idle);
      }
    }
  }

  void _setHealth(KernelHealth value) {
    if (_disposed) return;
    _health = value;
    emitInfoChanged();
  }

  void _fail(Object error) {
    _setHealth(switch (error) {
      AcpError(:final message) => KernelHealth(
        KernelHealthStatus.failed,
        message: message,
        canSend: false,
      ),
      _ => KernelHealth(
        KernelHealthStatus.failed,
        message: 'Could not run Codex CLI',
        detail: '$error',
        canSend: false,
      ),
    });
  }

  Future<CodexClient> _ready() => _opening ??= _open();

  Future<CodexClient> _open() async {
    _setHealth(const KernelHealth(KernelHealthStatus.starting, canSend: false));
    CodexClient? client;
    try {
      await _stopped;
      if (_disposed) throw const AcpError(AcpError.closedCode, 'Codex stopped');
      final transport = await _startTransport(_context.cwd);
      if (transport == null) {
        throw const AcpError(
          -32603,
          'Install Codex CLI and make it available on your PATH.',
        );
      }
      final opened = client = CodexClient(
        transport,
        onNotification: _receive,
        onRequest: _serverRequest,
      );
      if (_disposed) throw const AcpError(AcpError.closedCode, 'Codex stopped');
      _client = opened;
      unawaited(
        opened.exited.then((exit) {
          if (_disposed || !identical(_client, opened)) return;
          _client = null;
          _opening = null;
          _threadLoaded = false;
          _setHealth(
            KernelHealth(
              KernelHealthStatus.failed,
              message: 'Codex CLI exited (${exit.code})',
              detail: exit.stderr,
              canSend: false,
            ),
          );
          if (_turn case final turn?) _endTurn(turn, interrupted: true);
        }),
      );
      await opened.initialize();
      if (_threadId case final id? when !_historyLoaded) {
        final stored = await opened.request('thread/read', {'threadId': id});
        final thread = stored['thread'] as Map;
        _provider = thread['modelProvider'] as String?;
        await _prependHistory(opened, id);
        _historyLoaded = true;
        _reportEffort(thread);
        model.reported = _selectedModel ?? thread['model'] as String?;
      }
      final account = await opened.request('account/read');
      _needsLogin =
          account['requiresOpenaiAuth'] == true && account['account'] == null;
      // A configuration can supply a custom model even when the picker is empty.
      final models = await opened.request('model/list', {
        'limit': 100,
        if (_provider != null) 'modelProvider': _provider,
      });
      final choices = <KernelOption>[];
      String? defaultModel;
      _modelEfforts.clear();
      for (final entry in models['data'] as List<Object?>? ?? const []) {
        if (entry case {
          'model': final String id,
          'displayName': final String name,
        }) {
          choices.add(
            KernelOption(
              id,
              name,
              Icons.bolt_rounded,
              entry['description'] as String? ?? '',
            ),
          );
          if (entry['isDefault'] == true) defaultModel = id;
          _modelEfforts[id] = (
            options: [
              for (final raw
                  in entry['supportedReasoningEfforts'] as List? ?? const [])
                if (raw case {'reasoningEffort': final String level}
                    when level.isNotEmpty)
                  KernelOption(
                    level,
                    effortLabel(level),
                    Icons.speed_rounded,
                    raw['description'] as String? ?? '',
                  ),
            ],
            defaultEffort: entry['defaultReasoningEffort'] as String?,
          );
        }
      }
      final selected = _selectedModel ?? model.selected;
      model.options = choices;
      model.reported = choices.any((option) => option.id == selected)
          ? selected
          : defaultModel;
      if (_needsLogin) {
        _fail(
          const AcpError(
            -32603,
            'Run `codex login` in a terminal, then retry.',
          ),
        );
      } else {
        _setHealth(KernelHealth.ready);
      }
      scheduleMicrotask(_releaseIfIdle);
      return opened;
    } on Object catch (error) {
      if (identical(_client, client)) _client = null;
      await client?.close();
      _fail(error);
      rethrow;
    }
  }

  void _reportEffort(Map<Object?, Object?> settings) {
    if (settings case {
      'model': final String model,
      'reasoningEffort': final String level,
    }) {
      _reportedEfforts[model] = level;
    }
  }

  void _disconnect() {
    final opening = _opening;
    final client = _client;
    _opening = null;
    _client = null;
    _threadLoaded = false;
    if (client != null) {
      _stopped = client.close();
    } else if (opening != null) {
      _stopped = opening.then<void>(
        (client) => client.close(),
        onError: (Object _) {},
      );
    }
  }

  /// Ask stays read-only. Agent can use the chosen approval policy.
  static const _modes = [
    KernelOption(
      'agent',
      'Agent',
      Icons.all_inclusive_rounded,
      'Work in the project with the selected approval policy',
    ),
    KernelOption(
      'ask',
      'Ask',
      Icons.chat_bubble_outline_rounded,
      'Read-only: answer questions',
    ),
  ];

  static const _permissions = [
    KernelOption(
      'on-request',
      'Ask on request',
      Icons.edit_note_rounded,
      'Work in the sandbox and ask when more access is needed',
    ),
    KernelOption(
      'untrusted',
      'Ask for untrusted commands',
      Icons.pan_tool_outlined,
      'Only trusted commands run without asking',
    ),
    KernelOption(
      'auto-review',
      'Approve for me',
      Icons.shield_outlined,
      'Have Codex review supported approval requests',
    ),
    KernelOption(
      'sandbox-only',
      'Sandbox only',
      Icons.remove_circle_outline_rounded,
      'Run within the sandbox without requesting more access',
    ),
    KernelOption(
      'full-access',
      'Full access',
      Icons.gpp_maybe_outlined,
      'Run outside the sandbox without asking',
      caution: true,
    ),
  ];

  @override
  int get contextWindow => _contextWindow;
  int _contextWindow = 0;

  String? _threadId;

  /// Ours, and the server's for the same turn once it says.
  String? _turn;
  String? _serverTurn;

  /// When [_turn] began, to time it.
  DateTime? _turnStarted;
  final Set<String> _sentTurns = {};

  final Map<String, int> _textLength = {};
  final Map<String, StringBuffer> _reasoning = {};
  final Map<String, Stopwatch> _reasoningClock = {};

  /// The part of each summary streaming in.
  final Map<String, int> _reasoningPart = {};
  final Map<String, DateTime> _startedAt = {};

  /// Commands started and not completed yet, as they started.
  final Map<String, Map<String, Object?>> _commands = {};

  int _interactions = 0;
  final Map<String, Completer<InteractionAnswer?>> _pending = {};

  // --- Commands -------------------------------------------------------------

  @override
  void send(KernelTurn turn) {
    if (_turn != null || _disposed || !_sentTurns.add(turn.id)) return;
    _turn = turn.id;
    _cancelRequested = false;
    _turnStarted = DateTime.now();
    emit(TurnStarted(nextSeq, turn.id));
    emit(
      ItemUpserted(
        nextSeq,
        turn.id,
        UserMessageItem(
          text: turn.text,
          images: turn.images,
          sentAt: _turnStarted,
        ),
      ),
    );
    unawaited(_start(turn));
  }

  Future<void> _start(KernelTurn turn) async {
    try {
      final client = await _ready();
      if (_turn != turn.id || _disposed) return;
      if (_needsLogin) {
        throw const AcpError(
          -32603,
          'Run `codex login` in a terminal, then retry.',
        );
      }
      if (_cancelRequested) return _endTurn(turn.id, interrupted: true);
      final readOnly = mode.selected == 'ask';
      final chosenPermission = _permission.selected;
      final fullAccess = !readOnly && chosenPermission == 'full-access';
      final approval = switch ((readOnly, chosenPermission)) {
        (true, _) || (_, 'sandbox-only' || 'full-access') => 'never',
        (_, 'untrusted') => 'untrusted',
        _ => 'on-request',
      };
      final reviewer = !readOnly && chosenPermission == 'auto-review'
          ? 'auto_review'
          : 'user';
      final (sandbox, sandboxType) = switch ((readOnly, fullAccess)) {
        (true, _) => ('read-only', 'readOnly'),
        (_, true) => ('danger-full-access', 'dangerFullAccess'),
        _ => ('workspace-write', 'workspaceWrite'),
      };
      if (!_threadLoaded) {
        final id = _threadId;
        final response = await client.request(
          id == null ? 'thread/start' : 'thread/resume',
          {
            if (id != null) ...{'threadId': id, 'excludeTurns': true},
            if (_context.cwd != null) 'cwd': _context.cwd,
            if (_provider != null) 'modelProvider': _provider,
            if (_selectedModel != null) 'model': _selectedModel,
            'approvalPolicy': approval,
            'approvalsReviewer': reviewer,
            'sandbox': sandbox,
          },
        );
        if (_disposed || _turn != turn.id) return;
        _threadId = (response['thread'] as Map)['id'] as String;
        _provider = response['modelProvider'] as String? ?? _provider;
        _threadLoaded = true;
        _historyLoaded = true;
        if (_selectedModel == null) _reportEffort(response);
        if (response['model'] case final String id
            when _selectedModel == null &&
                model.options.any((option) => option.id == id)) {
          model.reported = id;
        }
        emitInfoChanged();
      }
      if (_cancelRequested) return _endTurn(turn.id, interrupted: true);
      final input = <Map<String, Object?>>[
        {'type': 'text', 'text': turn.text, 'text_elements': []},
        for (final note in turn.notes)
          {'type': 'text', 'text': note, 'text_elements': []},
      ];
      for (final image in turn.images) {
        final path = PasteStore.saveImage(image.bytes, image.mediaType);
        if (path == null) {
          throw const AcpError(-32603, 'Could not attach a Codex input image.');
        }
        input.add({'type': 'localImage', 'path': path});
      }
      _startingTurn = true;
      final started = await client.request('turn/start', {
        'threadId': _threadId,
        'input': input,
        if (_selectedModel != null) 'model': _selectedModel,
        if (_selectedModel case final id?) 'effort': ?effort.selectedFor(id),
        'approvalPolicy': approval,
        'approvalsReviewer': reviewer,
        'sandboxPolicy': {
          'type': sandboxType,
          // The folders it was given besides its own (a task's worktree).
          if (sandboxType == 'workspaceWrite')
            if (_context.workspace?.call()?.reaches case final reaches?
                when reaches.isNotEmpty)
              'writableRoots': reaches,
        },
      });
      if (_turn != turn.id) return;
      _identifyTurn((started['turn'] as Map)['id'] as String);
      if (_cancelRequested) await _interrupt(client, turn.id);
    } on Object catch (error) {
      if (_turn != turn.id) return;
      _fail(error);
      _endTurn(turn.id, interrupted: true);
    }
  }

  Future<void> _interrupt(CodexClient client, String turn) async {
    final serverTurn = _serverTurn;
    if (serverTurn == null || _interrupting) return;
    _interrupting = true;
    try {
      await client.request('turn/interrupt', {
        'threadId': _threadId,
        'turnId': serverTurn,
      });
    } on Object catch (error) {
      if (_turn != turn) return;
      _fail(error);
      _disconnect();
      _endTurn(turn, interrupted: true);
    }
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {
    final request = _pending.remove(requestId);
    if (request == null) return;
    emit(InteractionResolved(nextSeq, requestId));
    request.complete(answer);
  }

  @override
  void cancel() {
    final turn = _turn;
    if (turn == null || _cancelRequested) return;
    _cancelRequested = true;
    if (_client case final client? when _serverTurn != null) {
      unawaited(_interrupt(client, turn));
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _turn = null;
    for (final pending in _pending.values) {
      pending.complete(null);
    }
    _pending.clear();
    _disconnect();
    closeEvents();
  }

  // --- Stored turns -----------------------------------------------------------

  @override
  bool get loadingHistory =>
      _context.resume != null &&
      !_historyLoaded &&
      health.status != KernelHealthStatus.failed;

  @override
  bool get hasEarlierHistory => _historyCursor != null;

  @override
  bool get loadingEarlier => _earlier != null;

  Future<Map<String, Object?>> _historyPage(
    CodexClient client,
    String threadId,
    String? cursor,
  ) => client.request('thread/turns/list', {
    'threadId': threadId,
    'limit': 12,
    'sortDirection': 'desc',
    'itemsView': 'full',
    'cursor': ?cursor,
  });

  Future<void> _prependHistory(CodexClient client, String threadId) async {
    final cursor = _historyCursor;
    final page = await _historyPage(client, threadId, cursor);
    if (_disposed || !identical(_client, client)) return;
    final items = [
      for (final turn in (page['data'] as List<Object?>).reversed)
        if (turn is Map) ..._historyItems(turn),
    ];
    final next = page['nextCursor'] as String?;
    _historyCursor = next == cursor ? null : next;
    _historyIds.addAll(items.map((item) => item.$1));
    if (items.isNotEmpty) emit(HistoryPrepended(nextSeq, items));
  }

  @override
  Future<void> loadEarlier() async {
    if (_earlier case final pending?) return pending;
    if (_threadId == null || !hasEarlierHistory) return;
    final page = _earlier = _loadEarlier();
    emitInfoChanged();
    try {
      await page;
    } on Object catch (error) {
      _fail(error);
    } finally {
      _earlier = null;
      emitInfoChanged();
      _releaseIfIdle();
    }
  }

  Future<void> _loadEarlier() async =>
      _prependHistory(await _ready(), _threadId!);

  @override
  Future<void> loadUntil(String promptUuid) async {
    while (hasEarlierHistory && !_historyIds.contains(promptUuid)) {
      final cursor = _historyCursor;
      await loadEarlier();
      if (cursor == _historyCursor) return;
    }
  }

  @override
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async {
    final id = _threadId;
    var cursor = _historyCursor;
    if (id == null || cursor == null) return const [];
    final matches = <({String promptUuid, int occurrences})>[];
    final seen = <String>{};
    try {
      final client = await _ready();
      while (cursor != null && seen.add(cursor) && !_disposed) {
        final page = await _historyPage(client, id, cursor);
        for (final raw in page['data'] as List<Object?>) {
          if (raw is! Map) continue;
          String? prompt;
          var occurrences = 0;
          for (final (id, item) in _historyItems(raw)) {
            if (item is UserMessageItem) prompt ??= id;
            final text = switch (item) {
              UserMessageItem(:final text) ||
              AssistantTextItem(:final text) ||
              ThinkingItem(:final text) => text,
              TerminalItem(:final command, :final output) =>
                '$command\n$output',
              _ => '',
            };
            occurrences += pattern.allMatches(text).length;
          }
          if (prompt != null && occurrences > 0) {
            matches.add((promptUuid: prompt, occurrences: occurrences));
          }
        }
        cursor = page['nextCursor'] as String?;
      }
    } on Object catch (error) {
      _fail(error);
    }
    return matches.reversed.toList();
  }

  Iterable<(String, ChatItem)> _historyItems(Map turn) sync* {
    var firstPrompt = true;
    for (final raw in turn['items'] as List<Object?>? ?? const []) {
      if (raw case final Map<String, Object?> item) {
        final id = '${turn['id']}/${item['id']}';
        final at = _storedTime(item['startedAtMs'], turn['startedAt']);
        switch (item['type']) {
          case 'userMessage':
            final content = item['content'] as List<Object?>? ?? const [];
            final texts = [
              for (final input in content)
                if (input case {'type': 'text', 'text': final String text})
                  text,
            ];
            // The app sends its private notes after the user's own text.
            final text = [
              for (final (i, part) in texts.indexed)
                if (i == 0 || !part.startsWith('<system-reminder>')) part,
            ].join('\n');
            final images = [
              for (final input in content)
                if (input case {
                  'type': 'localImage',
                  'path': final String path,
                })
                  if (PasteStore.readImageNow(path) case final bytes?)
                    ImageAttachment(bytes: bytes, mediaType: 'image/png'),
            ];
            final duration = turn['durationMs'] as int?;
            final promptId = firstPrompt ? turn['id'] as String : id;
            firstPrompt = false;
            yield (
              promptId,
              UserMessageItem(
                text: text,
                images: images,
                sentAt: at,
                finishedAt: _storedTime(null, turn['completedAt']),
                worked: duration == null
                    ? null
                    : Duration(milliseconds: duration),
                stopped: turn['status'] == 'interrupted',
              ),
            );
          case 'agentMessage':
            yield (
              id,
              AssistantTextItem(item['text'] as String? ?? '', at: at),
            );
          case 'reasoning':
            final text = (item['summary'] as List<Object?>? ?? const [])
                .whereType<String>()
                .join('\n\n');
            if (text.isNotEmpty) {
              final end = _storedTime(item['completedAtMs'], null);
              yield (
                id,
                ThinkingItem(
                  text: text,
                  tokens: 0,
                  startedAt: at,
                  seconds: at != null && end != null
                      ? end.difference(at).inSeconds
                      : 0,
                ),
              );
            }
          case 'commandExecution':
            yield (id, _commandItem(item, startedAt: at));
          case 'fileChange':
            for (final (index, change) in _fileChanges(item).indexed) {
              final (path, diff, _) = change;
              yield ('$id:$index', _diffItem(path, diff).$1);
            }
        }
      }
    }
  }

  DateTime? _storedTime(Object? ms, Object? seconds) {
    final timestamp = ms is int
        ? ms
        : seconds is int
        ? seconds * 1000
        : null;
    return timestamp == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(timestamp);
  }

  // --- Translation ------------------------------------------------------------

  void _identifyTurn(String id) {
    if (_serverTurn == id || _turn == null) return;
    _serverTurn = id;
    emit(TurnIdentified(nextSeq, _turn!, id));
  }

  // Item ids can repeat in later turns. Scope live updates just like the
  // turn/item keys used when reading the saved transcript.
  String _liveId(Object? id) => '$_turn/$id';

  Map<String, Object?> _liveItem(Map item) => {
    ...item.cast<String, Object?>(),
    'id': _liveId(item['id']),
  };

  void _receive(String method, Map<String, Object?> params) {
    if (_disposed ||
        (params['threadId'] != null && params['threadId'] != _threadId)) {
      return;
    }
    if (!_startingTurn &&
        method != 'thread/tokenUsage/updated' &&
        method != 'thread/name/updated') {
      return;
    }
    switch (method) {
      case 'turn/started':
        _identifyTurn((params['turn'] as Map)['id'] as String);
      case 'turn/completed':
        final turn = params['turn'] as Map;
        if (_serverTurn != null && turn['id'] != _serverTurn) return;
        if (_turn case final ours?) {
          _identifyTurn(turn['id'] as String);
          if (turn['status'] == 'failed') {
            _fail(
              AcpError(
                -32603,
                (turn['error'] as Map?)?['message'] as String? ??
                    'Codex turn failed',
              ),
            );
          }
          _endTurn(ours, interrupted: turn['status'] != 'completed');
        }
      case 'item/started':
        _itemStarted(_liveItem(params['item'] as Map));
      case 'item/completed':
        _itemCompleted(_liveItem(params['item'] as Map));
      case 'item/reasoning/summaryTextDelta':
        final id = _liveId(params['itemId']);
        final buffer = _reasoning[id];
        if (buffer == null) return;
        // Each part of the summary (its own bold title and text) apart from
        // the one before.
        final part = params['summaryIndex'] as int?;
        final separate =
            part != null && buffer.isNotEmpty && part != _reasoningPart[id];
        if (part != null) _reasoningPart[id] = part;
        final delta = '${separate ? '\n\n' : ''}${params['delta'] as String}';
        final offset = buffer.length;
        buffer.write(delta);
        emit(TextDelta(nextSeq, id, offset, delta, tokens: buffer.length));
      case 'item/agentMessage/delta':
        final id = _liveId(params['itemId']);
        final offset = _textLength[id];
        if (offset == null) return;
        final delta = params['delta'] as String;
        _textLength[id] = offset + delta.length;
        emit(TextDelta(nextSeq, id, offset, delta));
      case 'thread/tokenUsage/updated':
        final usage = params['tokenUsage'] as Map;
        _contextWindow = usage['modelContextWindow'] as int? ?? _contextWindow;
        emit(
          UsageReported(
            nextSeq,
            ContextUsage(
              window: contextWindow,
              // The last request's, which is what the context holds; the
              // total adds up every request, and never drops on compacting.
              used: (usage['last'] as Map)['totalTokens'] as int,
            ),
          ),
        );
      case 'thread/name/updated':
        if (params['threadName'] case final String title
            when title.isNotEmpty) {
          emit(SessionRenamed(nextSeq, title));
        }
    }
  }

  Future<Object?> _serverRequest(
    String method,
    Map<String, Object?> params,
  ) async {
    final id = 'codex:${++_interactions}';
    if (method == 'item/tool/requestUserInput') {
      final questions = [
        for (final raw in params['questions'] as List<Object?>? ?? const [])
          if (raw case {
            'id': final String key,
            'question': final String prompt,
          })
            (
              key,
              Question(
                prompt: prompt,
                header: raw['header'] as String? ?? '',
                options: [
                  for (final option
                      in raw['options'] as List<Object?>? ?? const [])
                    if (option case {'label': final String label})
                      QuestionOption(
                        label,
                        description: option['description'] as String? ?? '',
                      ),
                ],
                allowOther: raw['isOther'] == true,
              ),
            ),
      ];
      final answer = await _ask(
        QuestionRequest(
          id: id,
          title: 'Codex has a question',
          questions: [for (final (_, question) in questions) question],
        ),
      );
      return {
        'answers': {
          if (answer case QuestionAnswer(:final picks, skipped: false))
            for (final (index, (key, _)) in questions.indexed)
              if (index < picks.length) key: {'answers': picks[index]},
        },
      };
    }
    final (title, preview) = switch (method) {
      'item/commandExecution/requestApproval' => (
        'Run command',
        switch (params['command']) {
          final String command => CommandPreview(command),
          _ => null,
        },
      ),
      'item/fileChange/requestApproval' => ('Apply changes', null),
      'item/permissions/requestApproval' => (
        'Grant additional permissions',
        TextPreview('${params['permissions']}'),
      ),
      _ => (null, null),
    };
    if (title == null) {
      throw AcpError(-32601, 'Unsupported Codex request: $method');
    }
    final answer = await _ask(
      ApprovalRequest(
        id: id,
        title: title,
        toolName: method.split('/')[1],
        reason: params['reason'] as String?,
        preview: preview,
        alwaysAllowLabel: 'Approve for this session',
      ),
    );
    final decision = answer is ApprovalAnswer
        ? answer.decision
        : ApprovalDecision.deny;
    if (method == 'item/permissions/requestApproval') {
      return {
        'permissions': decision == ApprovalDecision.deny
            ? <String, Object?>{}
            : params['permissions'],
        'scope': decision == ApprovalDecision.allowAlways ? 'session' : 'turn',
      };
    }
    return {
      'decision': switch (decision) {
        ApprovalDecision.allowOnce => 'accept',
        ApprovalDecision.allowAlways => 'acceptForSession',
        ApprovalDecision.deny => 'decline',
      },
    };
  }

  Future<InteractionAnswer?> _ask(InteractionRequest request) async {
    if (_disposed || _turn == null || _cancelRequested) return null;
    final answer = Completer<InteractionAnswer?>();
    _pending[request.id] = answer;
    emit(InteractionRequested(nextSeq, request));
    return answer.future;
  }

  void _itemStarted(Map<String, Object?> item) {
    final id = item['id'] as String;
    switch (item['type']) {
      case 'reasoning':
        _reasoning[id] = StringBuffer();
        _reasoningClock[id] = Stopwatch()..start();
        emit(
          ItemUpserted(
            nextSeq,
            id,
            ThinkingItem(text: '', tokens: 0, startedAt: DateTime.now()),
            streaming: true,
          ),
        );
      case 'agentMessage':
        _textLength[id] = 0;
        emit(
          ItemUpserted(
            nextSeq,
            id,
            const AssistantTextItem(''),
            streaming: true,
          ),
        );
      case 'commandExecution':
        _startedAt[id] = DateTime.now();
        _commands[id] = item;
        emit(ItemUpserted(nextSeq, id, _commandItem(item)));
    }
  }

  void _itemCompleted(Map<String, Object?> item) {
    final id = item['id'] as String;
    switch (item['type']) {
      case 'reasoning':
        final buffer = _reasoning.remove(id);
        final clock = _reasoningClock.remove(id)?..stop();
        _reasoningPart.remove(id);
        final text =
            buffer?.toString() ??
            (item['summary'] as List<Object?>? ?? const []).join('\n\n');
        emit(
          ItemCompleted(
            nextSeq,
            id,
            item: ThinkingItem(
              text: text,
              tokens: text.length,
              seconds: math.max(
                1,
                ((clock?.elapsedMilliseconds ?? 0) / 1000).round(),
              ),
            ),
          ),
        );
      case 'agentMessage':
        _textLength.remove(id);
        emit(
          ItemCompleted(
            nextSeq,
            id,
            item: AssistantTextItem(item['text'] as String, at: DateTime.now()),
          ),
        );
      case 'commandExecution':
        emit(ItemUpserted(nextSeq, id, _commandItem(item)));
        _startedAt.remove(id);
        _commands.remove(id);
      case 'fileChange':
        for (final (index, (path, diff, kind)) in _fileChanges(item).indexed) {
          _fileChange('$id:$index', path, diff, kind: kind);
        }
    }
  }

  /// A command as the history shows it: reads and searches as tool rows,
  /// anything else as a terminal.
  ChatItem _commandItem(Map<String, Object?> item, {DateTime? startedAt}) {
    final actions = [
      for (final action in item['commandActions'] as List<Object?>? ?? const [])
        (action as Map).cast<String, Object?>(),
    ];
    final output = item['aggregatedOutput'] as String?;
    final done = item['status'] != 'inProgress';
    if (actions.isNotEmpty &&
        actions.every((a) => a['type'] == 'read') &&
        actions.first['path'] is String) {
      final path = actions.first['path'] as String;
      return ToolCallItem(
        kind: ToolKind.read,
        target: path.split(RegExp(r'[/\\]')).last,
        path: path,
      );
    }
    if (actions.isNotEmpty && actions.every((a) => a['type'] == 'search')) {
      final matches = [
        for (final line in (output ?? '').split('\n'))
          if (line.isNotEmpty) line.split(':').take(2).join(':'),
      ];
      return ToolCallItem(
        kind: ToolKind.grep,
        target: actions.first['query'] as String? ?? item['command'] as String,
        detail: done ? '${matches.length} results' : null,
        results: matches,
      );
    }
    return TerminalItem(
      command: item['command'] as String,
      output: output ?? '',
      status: !done
          ? CommandStatus.running
          : item['exitCode'] == 0
          ? CommandStatus.succeeded
          : CommandStatus.failed,
      startedAt: startedAt ?? _startedAt[item['id']],
    );
  }

  Iterable<(String, String, String?)> _fileChanges(
    Map<String, Object?> item,
  ) sync* {
    for (final raw in item['changes'] as List<Object?>? ?? const []) {
      if (raw case {'path': final String path, 'diff': final String diff}) {
        yield (path, diff, (raw['kind'] as Map?)?['type'] as String?);
      }
    }
  }

  /// A unified diff as a diff card and a pending change. A file added or
  /// deleted ([kind]) has its whole text for a diff.
  void _fileChange(String id, String path, String diff, {String? kind}) {
    final (item, added, removed) = _diffItem(path, diff);
    emit(ItemUpserted(nextSeq, id, item));
    emit(
      FileEdited(
        nextSeq,
        FileChange(path: path, added: added, removed: removed),
        original: switch (kind) {
          'add' => const OriginalText(null),
          'delete' => OriginalText(diff),
          _ => OriginalByPatch(diff),
        },
      ),
    );
  }

  (CodeDiffItem, int, int) _diffItem(String path, String diff) {
    final lines = <DiffLine>[];
    var added = 0;
    var removed = 0;
    var oldLine = 1;
    var newLine = 1;
    final hunk = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
    for (final line in diff.split('\n')) {
      if (hunk.firstMatch(line) case final match?) {
        oldLine = int.parse(match.group(1)!);
        newLine = int.parse(match.group(2)!);
        continue;
      }
      if (line.isEmpty ||
          line.startsWith('--- ') ||
          line.startsWith('+++ ') ||
          line.startsWith(r'\') ||
          !' +-'.contains(line[0])) {
        continue;
      }
      final text = line.substring(1);
      switch (line[0]) {
        case '+':
          lines.add(DiffLine(DiffLineType.added, newLine++, text));
          added++;
        case '-':
          lines.add(DiffLine(DiffLineType.removed, oldLine++, text));
          removed++;
        default:
          lines.add(DiffLine(DiffLineType.context, newLine++, text));
          oldLine++;
      }
    }
    final slash = path.lastIndexOf(RegExp(r'[/\\]'));
    return (
      CodeDiffItem(
        fileName: path.substring(slash + 1),
        directory: slash < 0 ? '' : path.substring(0, slash),
        lines: lines,
      ),
      added,
      removed,
    );
  }

  void _endTurn(String turn, {required bool interrupted}) {
    _turn = null;
    _serverTurn = null;
    _startingTurn = false;
    _interrupting = false;
    for (final id in [..._reasoning.keys]) {
      _itemCompleted({'type': 'reasoning', 'id': id});
    }
    for (final id in [..._textLength.keys]) {
      _textLength.remove(id);
      emit(ItemCompleted(nextSeq, id));
    }
    // A command stopped with its turn: it will not report its end.
    for (final item in [..._commands.values]) {
      _itemCompleted({...item, 'status': 'failed'});
    }
    for (final entry in _pending.entries) {
      entry.value.complete(null);
      emit(InteractionResolved(nextSeq, entry.key));
    }
    _pending.clear();
    emit(
      TurnEnded(
        nextSeq,
        turn,
        interrupted: interrupted,
        worked: switch (_turnStarted) {
          final started? => DateTime.now().difference(started),
          null => null,
        },
        finishedAt: DateTime.now(),
      ),
    );
    scheduleMicrotask(_releaseIfIdle);
  }
}

class _CodexEffort implements ModelSetting {
  _CodexEffort(this._kernel);

  final CodexKernel _kernel;

  @override
  bool get toggle => false;

  @override
  List<KernelOption> optionsFor(String model) =>
      _kernel._modelEfforts[model]?.options ?? const [];

  @override
  String? get selected => switch (_kernel.model.selected) {
    final model? => selectedFor(model),
    null => null,
  };

  @override
  String? selectedFor(String model) {
    final options = optionsFor(model);
    for (final level in [
      _kernel._pickedEfforts[model],
      _kernel._reportedEfforts[model],
      _kernel._modelEfforts[model]?.defaultEffort,
    ]) {
      if (options.any((option) => option.id == level)) return level;
    }
    return null;
  }

  @override
  void select(String model, String id) {
    if (!optionsFor(model).any((option) => option.id == id)) return;
    _kernel._pickedEfforts[model] = id;
    // An effort is valid only for its model. Name the model even if the
    // picker already shows it as the default.
    if (_kernel.model.selected == model) {
      _kernel._selectedModel = model;
      _kernel.emitInfoChanged();
    } else {
      _kernel.model.select(model);
    }
  }
}
