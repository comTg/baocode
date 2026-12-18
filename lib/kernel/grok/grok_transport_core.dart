import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show SessionStore, newUuid;
import 'package:bao_remote/acp.dart'
    show
        AcpConnection,
        AcpError,
        AcpToolCall,
        AcpTransport,
        claudeToolResult,
        claudeToolUse,
        handoffReminder,
        handoffTranscript;
import 'package:path/path.dart' as p;

import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart' show ClaudeHaikuCancelled;
import 'grok_edition.dart';
import 'grok_models.dart';

typedef _Json = Map<String, Object?>;

final _signInHint = RegExp(r'log ?in|sign ?in|logged', caseSensitive: false);

/// Bridges Grok Build's standard ACP v1 to Claude Code's stream-json
/// contract, keeping the conversation in BaoCode's SessionStore so it can be
/// handed to and taken up from other kernels.
class GrokTransport implements ClaudeCodeTransport {
  GrokTransport._(
    AcpTransport wire,
    this.launch,
    this._store,
    this.denyPermissions,
  ) {
    _acp = AcpConnection(wire, onRequest: _request, onNotification: _update);
    _exited = _acp.exited.then((exit) async {
      _cancelTimer?.cancel();
      _started = false;
      _clearPermissions();
      await _acp.dispose();
      _emit(
        ClaudeExit.message(
          exit.code,
          exit.stderr,
          executable: GrokEdition.command,
        ),
      );
      unawaited(_messages.close());
    });
  }

  static const sessionNote = GrokEdition.sessionNote;

  /// Reads the model catalog advertised by Grok Build's `initialize`, without
  /// opening a session. The caller owns [wire] and closes it.
  static Future<List<RemoteModel>> discoverModels(
    AcpTransport wire, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final acp = AcpConnection(
      wire,
      onRequest: (method, params) async =>
          throw AcpError(-32601, 'Unsupported Grok Build client request.'),
      onNotification: (method, params) {},
    );
    try {
      final hello = await acp
          .request('initialize', {
            'protocolVersion': 1,
            'clientCapabilities': const {},
            'clientInfo': const {'name': 'baocode', 'version': '1.0.0'},
          })
          .timeout(timeout);
      if (hello['protocolVersion'] != 1) {
        throw ClaudeUnavailable(
          'Unsupported Grok Build ACP version: ${hello['protocolVersion']}.',
        );
      }
      final catalog = GrokCatalog.readInitialize(hello);
      if (catalog == null || catalog.models.isEmpty) {
        throw const ClaudeUnavailable('Grok Build advertised no models.');
      }
      return catalog.models;
    } on TimeoutException {
      throw const ClaudeUnavailable('Grok Build did not answer initialize.');
    } on AcpError catch (error) {
      throw _unavailable('initialize', error.message, error.data);
    } finally {
      acp.detach();
    }
  }

  /// The Grok Build session id saved beside [store]'s conversation, when it
  /// belongs to this kernel.
  static String? savedSessionId(SessionStore store) {
    for (final note in store.extras.reversed) {
      if (note['type'] != sessionNote) continue;
      if (note['kernelId'] != GrokEdition.kernelId) return null;
      final id = note['grokSessionId'];
      return id is String && id.isNotEmpty ? id : null;
    }
    return null;
  }

  static ({String? synced, int handedOff})? _savedSync(
    SessionStore store,
    String session,
  ) {
    for (final note in store.extras.reversed) {
      if (note['type'] != sessionNote) continue;
      if (note['kernelId'] != GrokEdition.kernelId) return null;
      if (note['grokSessionId'] != session) return null;
      final synced = note['syncedUuid'];
      return (
        synced: synced is String && synced.isNotEmpty ? synced : null,
        handedOff: (note['handedOff'] as num?)?.toInt() ?? 0,
      );
    }
    return null;
  }

  static const _rpcTimeout = Duration(seconds: 30);

  static Future<GrokTransport> start(
    AcpTransport wire,
    ClaudeLaunch launch,
    SessionStore store, {
    String? resume,
    bool denyPermissions = false,
    Future<void>? cancel,
  }) async {
    final self = GrokTransport._(wire, launch, store, denyPermissions);
    try {
      final opening = self._open(resume);
      if (cancel == null) {
        await opening;
      } else {
        await Future.any<void>([
          opening,
          cancel.then<void>((_) => throw const ClaudeHaikuCancelled()),
        ]);
      }
      return self;
    } on ClaudeHaikuCancelled {
      self.close();
      rethrow;
    } on Object catch (error) {
      self.close();
      final detail = switch (error) {
        ClaudeUnavailable(:final message, :final detail) =>
          detail == null || detail.isEmpty ? message : '$message: $detail',
        _ => '$error',
      };
      if (_signInHint.hasMatch(detail)) {
        throw ClaudeUnavailable(
          'Sign in to Grok Build: run ${GrokEdition.loginHint}.',
          detail: detail,
        );
      }
      throw ClaudeUnavailable('Could not open Grok Build ACP: $detail');
    }
  }

  final ClaudeLaunch launch;
  final SessionStore _store;
  final bool denyPermissions;
  late final AcpConnection _acp;
  late final Future<void> _exited;
  final _messages = StreamController<_Json>();
  final _queue = <_Json>[];
  final _permissions = <String, Completer<bool>>{};
  String? _session;
  bool _started = false;
  bool _closing = false;
  bool _images = false;
  bool _sendInstructions = true;
  bool _publishedId = false;
  bool _noteDirty = false;
  String? _pendingTitle;
  GrokCatalog? _catalog;
  String? _model;
  String? _effort;
  List<_Json> _commands = const [];
  _Turn? _turn;
  Timer? _cancelTimer;
  Future<void>? _setting;

  /// The last local message Grok Build's session saw, and how much history
  /// was handed to it across switches.
  String? _synced;
  int _handedOff = 0;

  List<RemoteModel> get models => _catalog?.models ?? const [];

  bool _onActiveBranch(String uuid) =>
      _store.chain.any((entry) => entry['uuid'] == uuid);

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<void> get exited => _exited;

  void _emit(_Json message) {
    if (!_messages.isClosed) {
      _messages.add({
        ...message,
        if (_publishedId) 'session_id': _store.sessionId,
      });
    }
  }

  static ClaudeUnavailable _unavailable(
    String method,
    String message, [
    Object? data,
  ]) {
    final said = _said(message, data);
    if (_signInHint.hasMatch(said)) {
      return ClaudeUnavailable(
        'Sign in to Grok Build: run ${GrokEdition.loginHint}.',
        detail: said,
      );
    }
    return ClaudeUnavailable('$method: $said');
  }

  static String _said(String message, Object? data) => switch (data) {
    final String detail when detail.isNotEmpty => '$message: $detail',
    {'details': final String detail} when detail.isNotEmpty =>
      '$message: $detail',
    _ => message,
  };

  Future<_Json> _rpc(String method, [_Json params = const {}]) async {
    try {
      return await _acp.request(method, params).timeout(_rpcTimeout);
    } on TimeoutException {
      close();
      throw ClaudeUnavailable('Grok Build did not respond to $method.');
    } on AcpError catch (error) {
      if (!error.closed) {
        throw _unavailable(method, error.message, error.data);
      }
      final exit = await _acp.exited.timeout(_rpcTimeout);
      final stderr = exit.stderr.trim();
      throw ClaudeUnavailable(
        'Grok Build exited during $method (${exit.code})'
        '${stderr.isEmpty ? '.' : ': $stderr'}',
      );
    }
  }

  Future<_Json> _newSession() =>
      _rpc('session/new', {'cwd': _store.cwd, 'mcpServers': const []});

  Future<void> _open(String? resume) async {
    final hello = await _rpc('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': const {},
      'clientInfo': const {'name': 'baocode', 'version': '1.0.0'},
    });
    if (_closing) {
      throw const ClaudeUnavailable('Grok Build connection was closed.');
    }
    if (hello['protocolVersion'] != 1) {
      throw ClaudeUnavailable(
        'Unsupported Grok Build ACP version: ${hello['protocolVersion']}.',
      );
    }
    final capabilities = _map(hello['agentCapabilities']);
    _images = _map(capabilities['promptCapabilities'])['image'] == true;
    GrokCatalog? catalog = GrokCatalog.readInitialize(hello);

    ({String? synced, int handedOff})? saved;
    var remote = resume;
    if (remote != null) {
      saved = _savedSync(_store, remote);
      final synced = saved?.synced;
      if (synced != null && !_onActiveBranch(synced)) {
        // The saved sync point was rewound or branched away: resuming the
        // native session would replay an abandoned branch. Start clean and
        // hand over only the active branch below.
        remote = null;
      }
    }

    _Json session;
    var resumed = false;
    if (remote != null) {
      final sessionCapabilities = _map(capabilities['sessionCapabilities']);
      final canResume =
          sessionCapabilities['resume'] is Map ||
          sessionCapabilities['resume'] == true;
      final canLoad = capabilities['loadSession'] == true;
      final String method;
      if (canResume) {
        method = 'session/resume';
      } else if (canLoad) {
        method = 'session/load';
      } else {
        throw const ClaudeUnavailable(
          'This Grok CLI does not advertise session/resume or session/load; '
          'the conversation was not replaced with a new session.',
        );
      }
      try {
        session = await _rpc(method, {
          'sessionId': remote,
          'cwd': _store.cwd,
          'mcpServers': const [],
        });
        resumed = true;
      } on ClaudeUnavailable {
        if (_closing) rethrow;
        // The advertised session is no longer resumable: start a new one and
        // hand it the full active-branch history instead of dropping it.
        session = await _newSession();
      }
    } else {
      session = await _newSession();
    }
    if (_closing) {
      throw const ClaudeUnavailable('Grok Build connection was closed.');
    }

    if (resumed) {
      _session = remote;
      _sendInstructions = false;
      _publishedId = true;
      _noteDirty = false;
      _synced = saved?.synced;
      _handedOff = saved?.handedOff ?? 0;
    } else {
      final id = session['sessionId'];
      if (id is! String || id.isEmpty) {
        throw const ClaudeUnavailable('Grok Build returned no ACP session ID.');
      }
      _session = id;
      _sendInstructions = true;
      _publishedId = false;
      _noteDirty = true;
      _synced = null;
      _handedOff = 0;
    }

    catalog = GrokCatalog.readSession(session, base: catalog) ?? catalog;
    _catalog = catalog;
    _model = catalog?.current;
    _effort = catalog?.currentEffort;
    if (launch.model case final String id when id.isNotEmpty) {
      await _setModel(id);
    }
    if (_closing) {
      throw const ClaudeUnavailable('Grok Build connection was closed.');
    }
    if (launch.effort case final String effort when effort.isNotEmpty) {
      await _setEffort(effort);
    }
    if (_closing) {
      throw const ClaudeUnavailable('Grok Build connection was closed.');
    }
    _started = true;
    _emitInit();
  }

  void _emitInit() {
    _emit({
      'type': 'system',
      'subtype': 'init',
      'model': _model ?? 'auto',
      'permissionMode': 'default',
      'mcp_servers': const [],
      if (_effort != null) 'effort': _effort,
    });
  }

  Future<void> _setModel(String id) async {
    if (id == _model) return;
    final catalog = _catalog;
    if (catalog == null || !catalog.models.any((model) => model.id == id)) {
      throw ClaudeUnavailable('Grok Build did not advertise model "$id".');
    }
    final result = await _rpc('session/set_model', {
      'sessionId': _session,
      'modelId': id,
    });
    final outcome = _map(_map(result['_meta'])['model']);
    if (outcome.containsKey('Err')) {
      final refusal = outcome['Err'];
      final detail = switch (refusal) {
        final String text when text.isNotEmpty => text,
        {'message': final String text} when text.isNotEmpty => text,
        {'details': final String text} when text.isNotEmpty => text,
        _ => '$refusal',
      };
      throw ClaudeUnavailable('Grok Build refused model "$id": $detail');
    }
    final ok = outcome['Ok'];
    if (ok is String && ok.isNotEmpty && ok != id) {
      throw ClaudeUnavailable('Grok Build did not confirm model "$id".');
    }
    // The matching config_option_update notification arrives before the RPC
    // response, so read the latest catalog rather than the pre-request one.
    final latest = _catalog ?? catalog;
    final selected = GrokCatalog.readSession(result, base: latest) ?? latest;
    final reported = selected.current;
    if (reported != null && reported != id) {
      throw ClaudeUnavailable('Grok Build did not confirm model "$id".');
    }
    _catalog = selected;
    _model = id;
    final currentEffort = selected.currentEffort;
    if (currentEffort != null) {
      _effort = currentEffort;
    } else if (selected.effortsFor(id).isEmpty) {
      _effort = null;
    }
  }

  Future<void> _setEffort(String effort) async {
    if (effort == _effort) return;
    final catalog = _catalog;
    final wire = catalog?.wireEffort(_model, effort);
    if (wire == null) {
      if (effort == 'none' &&
          (catalog == null || catalog.effortsFor(_model ?? '').isEmpty)) {
        _effort = null;
        return;
      }
      throw ClaudeUnavailable(
        'Grok Build did not advertise reasoning effort "$effort".',
      );
    }
    final result = await _rpc('session/set_config_option', {
      'sessionId': _session,
      'configId': catalog!.reasoningConfigId,
      'value': wire,
    });
    final latest = _catalog ?? catalog;
    final selected = GrokCatalog.readSession(result, base: latest) ?? latest;
    _catalog = selected;
    _effort = effort;
  }

  Future<void> _applySetting(
    Future<void> Function() action,
    String busy,
  ) async {
    if (_turn != null || _setting != null) {
      throw ClaudeUnavailable(busy);
    }
    final pending = action();
    _setting = pending;
    try {
      await pending;
    } finally {
      if (identical(_setting, pending)) _setting = null;
    }
  }

  @override
  void write(Map<String, Object?> message) {
    if (!_started || _closing) return;
    switch (message) {
      case {'type': 'user'}:
        _queue.add(message);
        _next();
      case {
        'type': 'control_request',
        'request_id': final String id,
        'request': final Map request,
      }:
        unawaited(_control(id, request.cast<String, Object?>()));
      case {'type': 'control_response', 'response': final Map response}:
        final approved = switch (response) {
          {'subtype': 'success', 'response': {'behavior': 'allow'}} => true,
          _ => false,
        };
        _permissions.remove(response['request_id'])?.complete(approved);
    }
  }

  Future<void> _control(String id, _Json request) async {
    try {
      final _Json response;
      switch (request['subtype']) {
        case 'initialize':
          response = {
            'commands': _commands,
            'models': const [],
            'current_permission_mode': 'default',
          };
        case 'set_model':
          if (request['model'] case final String model when model.isNotEmpty) {
            await _applySetting(
              () => _setModel(model),
              'Wait until the Grok Build turn finishes to switch models.',
            );
          } else {
            throw const ClaudeUnavailable('A Grok Build model ID is required.');
          }
          response = {'model': _model ?? 'auto'};
        case 'get_settings':
          response = {
            'applied': {
              'model': _model ?? 'auto',
              if (_effort != null) 'effort': _effort,
            },
          };
        case 'apply_flag_settings':
          final settings = _map(request['settings']);
          final String? effort = switch (settings['effortLevel']) {
            final String level when level.isNotEmpty => level,
            _ when settings['alwaysThinkingEnabled'] == false => 'none',
            _ => null,
          };
          if (effort != null) {
            await _applySetting(
              () => _setEffort(effort),
              'Wait until the Grok Build turn finishes to change reasoning '
              'effort.',
            );
          }
          response = const {};
        case 'set_permission_mode':
          if (request['mode'] != 'default') {
            throw const ClaudeUnavailable(
              'Grok Build supports only the default permission mode.',
            );
          }
          response = {'mode': 'default'};
        case 'interrupt':
          interrupt();
          response = const {};
        case 'cancel_async_message':
          final index = _queue.indexWhere(
            (item) => item['uuid'] == request['message_uuid'],
          );
          if (index >= 0) {
            _lifecycle('cancelled', _queue.removeAt(index)['uuid']);
          }
          response = {'cancelled': index >= 0};
        case 'rename_session' when request['title'] is String:
          final title = request['title'] as String;
          if (_publishedId) {
            _store.note({'type': 'custom-title', 'customTitle': title});
          } else {
            _pendingTitle = title;
          }
          response = const {};
        case 'mcp_status':
          response = {'mcpServers': const []};
        default:
          throw ClaudeUnavailable(
            'Not supported by Grok Build ACP: ${request['subtype']}.',
          );
      }
      _reply(id, {'subtype': 'success', 'response': response});
    } on Object catch (error) {
      _reply(id, {'subtype': 'error', 'error': '$error'});
    } finally {
      _next();
    }
  }

  void _reply(String id, _Json response) => _emit({
    'type': 'control_response',
    'response': {'request_id': id, ...response},
  });

  void _lifecycle(String state, Object? uuid) {
    if (uuid is! String) return;
    _emit({'type': 'command_lifecycle', 'state': state, 'command_uuid': uuid});
  }

  void _next() {
    if (!_started ||
        _closing ||
        _turn != null ||
        _setting != null ||
        _queue.isEmpty) {
      return;
    }
    final turn = _turn = _Turn();
    unawaited(_prompt(turn, _queue.removeAt(0)));
  }

  Future<void> _prompt(_Turn turn, _Json user) async {
    _lifecycle('started', user['uuid']);
    String? error;
    String? reason;
    try {
      final message = _map(user['message']);
      final blocks = _promptBlocks(message['content']);
      // Snapshot the active branch before this turn's user message is added:
      // [before] is what Grok Build has not seen yet.
      final before = List<Map<String, Object?>>.from(_store.chain);
      if (launch.persist && _noteDirty) {
        _store.note({
          'type': sessionNote,
          'kernelId': GrokEdition.kernelId,
          'grokSessionId': _session,
          'syncedUuid': ?_synced,
          'handedOff': _handedOff,
        });
        _noteDirty = false;
        if (_pendingTitle case final title?) {
          _store.note({'type': 'custom-title', 'customTitle': title});
          _pendingTitle = null;
        }
      }
      _store.append({
        'type': 'user',
        'uuid': user['uuid'],
        'kernelId': GrokEdition.kernelId,
        'message': message,
      });
      if (!_publishedId && launch.persist) {
        _publishedId = true;
        _emitInit();
      }
      _emit({
        'type': 'system',
        'subtype': 'session_state_changed',
        'state': 'running',
      });
      final transcriptFile = _writeHandoffTranscript(before);
      final sessionFile = switch (_store.file) {
        final path? when File(path).existsSync() => path,
        _ => null,
      };
      final handoff = handoffReminder(
        before,
        syncedUuid: _synced,
        transcriptFile: transcriptFile,
        sessionFile: sessionFile,
      );
      if (handoff != null) _handedOff += utf8.encode(handoff).length;
      final instructions = launch.systemPrompt;
      final pending = _acp.request('session/prompt', {
        'sessionId': _session,
        'prompt': [
          if (_sendInstructions && instructions.isNotEmpty)
            {
              'type': 'text',
              'text': '<instructions>\n$instructions\n</instructions>',
            },
          if (handoff != null) {'type': 'text', 'text': handoff},
          ...blocks,
        ],
      });
      final response = await pending;
      _sendInstructions = false;
      if (response['stopReason'] case final String value) reason = value;
      switch (reason) {
        case 'end_turn' || 'cancelled' || 'max_tokens' || 'max_turn_requests':
          break;
        case 'refusal':
          error = 'Grok Build refused the prompt.';
        default:
          error = 'Grok Build returned an invalid stop reason: $reason.';
      }
    } on Object catch (failure) {
      error = 'Grok Build session/prompt: $failure';
    } finally {
      _cancelTimer?.cancel();
      _clearPermissions();
      try {
        if (!_closing) {
          final cancelled = turn.cancelled || reason == 'cancelled';
          _flush(turn);
          for (final tool in turn.tools.values) {
            if (tool.finished) continue;
            if (!tool.shown) _showTool(tool, force: true);
            _toolResult(
              tool,
              cancelled ? 'Cancelled.' : 'No tool result was reported.',
              isError: true,
              structured: null,
            );
          }
          // A confirmed terminal response, including cancelled, means Grok
          // Build consumed this prompt and any replayed handoff. Sync only
          // after balancing open tools so the next prompt is incremental.
          final settled = error == null && reason != null;
          if (settled && _session != null) {
            _synced = _store.leaf;
            if (launch.persist) {
              _store.note({
                'type': sessionNote,
                'kernelId': GrokEdition.kernelId,
                'grokSessionId': _session,
                'syncedUuid': ?_synced,
                'handedOff': _handedOff,
              });
            }
          }
          _emit({
            'type': 'result',
            'subtype': cancelled
                ? 'cancelled'
                : error == null
                ? 'success'
                : 'error_during_execution',
            'is_error': !cancelled && error != null,
            'result': cancelled ? '' : error ?? '${turn.answer}',
            'duration_ms': turn.watch.elapsedMilliseconds,
            'stop_reason': ?reason,
          });
          _emit({
            'type': 'system',
            'subtype': 'session_state_changed',
            'state': 'idle',
          });
        }
      } on Object catch (failure) {
        _failTranscript(failure);
      } finally {
        _turn = null;
        _next();
      }
    }
  }

  /// Writes a lossless Markdown transcript of the unseen active-branch history
  /// beside the conversation file, so Grok Build can read full tool calls and
  /// results on demand. Returns the path, or null when there is nothing to
  /// hand off or no session file is kept.
  String? _writeHandoffTranscript(List<Map<String, Object?>> before) {
    final path = _store.file;
    if (path == null || path.isEmpty) return null;
    final markdown = handoffTranscript(before, syncedUuid: _synced);
    if (markdown == null) return null;
    final folder = _store.sessionId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    if (folder.isEmpty) return null;
    try {
      final scratch = Directory(
        p.join(p.dirname(path), 'grok-handoff', folder),
      );
      scratch.createSync(recursive: true);
      var index = 1;
      while (File(p.join(scratch.path, 'handoff-$index.md')).existsSync()) {
        index++;
      }
      final file = File(p.join(scratch.path, 'handoff-$index.md'));
      file.writeAsStringSync(markdown);
      return file.path;
    } on FileSystemException {
      return null;
    }
  }

  List<_Json> _promptBlocks(Object? content) {
    final raw = content is String
        ? [
            {'type': 'text', 'text': content},
          ]
        : content;
    if (raw is! List || raw.isEmpty) {
      throw const ClaudeUnavailable('Empty Grok Build prompt.');
    }
    return [
      for (final block in raw)
        switch (block) {
          {'type': 'text', 'text': final String text} => {
            'type': 'text',
            'text': text,
          },
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': final String mime,
              'data': final String data,
            },
          }
              when _images =>
            {'type': 'image', 'mimeType': mime, 'data': data},
          {'type': 'image'} => throw const ClaudeUnavailable(
            'Grok Build did not advertise support for this image prompt.',
          ),
          _ => throw const ClaudeUnavailable(
            'Unsupported Grok Build prompt content.',
          ),
        },
    ];
  }

  void interrupt() {
    final turn = _turn;
    if (turn == null || turn.cancelled || _closing) return;
    turn.cancelled = true;
    _clearPermissions();
    if (_session != null) {
      _acp.notify('session/cancel', {'sessionId': _session});
    }
    _cancelTimer = Timer(const Duration(seconds: 5), close);
  }

  @override
  void close() {
    if (_closing) return;
    _closing = true;
    _cancelTimer?.cancel();
    _queue.clear();
    _clearPermissions();
    _acp.close();
  }

  static const _cancelled = {'outcome': 'cancelled'};

  Future<Object?> _request(String method, _Json params) async {
    if (method != 'session/request_permission') {
      throw const AcpError(-32601, 'Unsupported Grok Build client request.');
    }
    final tool = _map(params['toolCall']);
    final input = _map(tool['rawInput']);
    final options = params['options'];
    String? option(String kind) {
      if (options is! List) return null;
      for (final item in options) {
        if (item case {'kind': final String k, 'optionId': final String id}
            when k == kind && id.isNotEmpty) {
          return id;
        }
      }
      return null;
    }

    final allow = option('allow_once');
    final reject = option('reject_once');
    _Json outcome(String? id) => {
      'outcome': id == null
          ? _cancelled
          : {'outcome': 'selected', 'optionId': id},
    };
    final turn = _turn;
    if (_closing || turn == null || turn.cancelled) return outcome(null);
    if (params['sessionId'] != _session ||
        denyPermissions ||
        allow == null ||
        tool['toolCallId'] is! String ||
        input.isEmpty) {
      return outcome(reject);
    }
    final id = newUuid();
    final decision = _permissions[id] = Completer<bool>();
    _emit({
      'type': 'control_request',
      'request_id': id,
      'request': {
        'subtype': 'can_use_tool',
        // Generic name gives the BaoCode approval UI a full input preview,
        // not a guessed Claude-specific preview or built-in auto approval.
        'tool_name': 'GrokTool',
        'display_name':
            '${GrokEdition.label}: ${tool['title'] ?? tool['kind'] ?? 'tool'}',
        'input': input,
        'decision_reason_type':
            'classifier', // Never auto-approve in other kernels' modes.
      },
    });
    final approved = await decision.future;
    if (_closing || turn.cancelled || !identical(turn, _turn)) {
      return outcome(null);
    }
    return outcome(approved ? allow : reject);
  }

  void _clearPermissions() {
    for (final entry in _permissions.entries) {
      entry.value.complete(false);
      _emit({'type': 'control_cancel_request', 'request_id': entry.key});
    }
    _permissions.clear();
  }

  void _update(String method, _Json params) {
    if (method != 'session/update' ||
        _closing ||
        (_session != null && params['sessionId'] != _session)) {
      return;
    }
    final update = _map(params['update']);
    final kind = update['sessionUpdate'];
    if (kind == 'available_commands_update') {
      if (update['availableCommands'] case final List<Object?> commands) {
        _commands = [
          for (final command in commands)
            if (command case {'name': final String name})
              {
                'name': name,
                'description': _map(command)['description'] ?? '',
                'builtin': true,
                'argumentHint': _map(_map(command)['input'])['hint'] ?? '',
              },
        ];
        if (_started) {
          _emit({
            'type': 'system',
            'subtype': 'commands_changed',
            'commands': _commands,
          });
        }
      }
      return;
    }
    if (kind == 'config_option_update') {
      final catalog = GrokCatalog.readSession(update, base: _catalog);
      if (catalog != null) {
        _catalog = catalog;
        if (catalog.current != null) _model = catalog.current;
        if (catalog.currentEffort != null) _effort = catalog.currentEffort;
      }
      return;
    }
    // A resumed session replays history into ACP, while the local transcript
    // already holds it with stable ids: never inject replay into a live turn.
    final turn = _turn;
    if (turn == null) return;
    try {
      switch (kind) {
        case 'agent_message_chunk' || 'agent_thought_chunk':
          if (update['content'] case {'type': 'text', 'text': final String text}
              when text.isNotEmpty) {
            _chunk(turn, text, thinking: kind == 'agent_thought_chunk');
          }
        case 'tool_call' || 'tool_call_update':
          _tool(turn, update);
      }
    } on Object catch (error) {
      _failTranscript(error);
    }
  }

  void _failTranscript(Object error) {
    _emit({
      'type': 'result',
      'subtype': 'error_during_execution',
      'is_error': true,
      'result': 'Could not record Grok Build conversation: $error',
    });
    close();
  }

  void _event(_Json event) => _emit({
    'type': 'stream_event',
    'event': event,
    'parent_tool_use_id': null,
  });

  void _chunk(_Turn turn, String text, {required bool thinking}) {
    if (turn.block?.thinking != thinking) {
      _flush(turn);
      final block = turn.block = _Block(thinking);
      _event({
        'type': 'message_start',
        'message': {
          'id': block.id,
          'role': 'assistant',
          'model': _model ?? 'auto',
        },
      });
      _event({
        'type': 'content_block_start',
        'index': 0,
        'content_block': thinking
            ? {'type': 'thinking', 'thinking': ''}
            : {'type': 'text', 'text': ''},
      });
    }
    turn.block!.text.write(text);
    if (!thinking) turn.answer.write(text);
    _event({
      'type': 'content_block_delta',
      'index': 0,
      'delta': thinking
          ? {'type': 'thinking_delta', 'thinking': text, 'timed': true}
          : {'type': 'text_delta', 'text': text},
    });
  }

  void _flush(_Turn turn) {
    final block = turn.block;
    if (block == null) return;
    turn.block = null;
    _event({'type': 'content_block_stop', 'index': 0});
    _event({'type': 'message_stop'});
    _assistant(
      block.id,
      block.thinking
          ? {'type': 'thinking', 'thinking': '${block.text}', 'signature': ''}
          : {'type': 'text', 'text': '${block.text}'},
      persist: !block.thinking,
    );
  }

  void _assistant(String id, _Json block, {bool persist = true}) {
    final entry = {
      'type': 'assistant',
      'uuid': newUuid(),
      'kernelId': GrokEdition.kernelId,
      'message': {
        'type': 'message',
        'role': 'assistant',
        'id': id,
        'model': _model ?? 'auto',
        'content': [block],
        'usage': const {'input_tokens': 0, 'output_tokens': 0},
      },
    };
    if (persist) _store.append(entry);
    _emit({...entry, 'parent_tool_use_id': null});
  }

  void _tool(_Turn turn, _Json update) {
    final acpId = update['toolCallId'];
    if (acpId is! String || acpId.isEmpty) return;
    _flush(turn);
    final tool = turn.tools.putIfAbsent(acpId, () => _Tool(acpId));
    if (tool.finished) return;
    tool.call.merge(_normalizeRawInput(update));
    _showTool(tool);
    if (!tool.call.running) {
      if (!tool.shown) _showTool(tool, force: true);
      final result = claudeToolResult(tool.call, tool.name);
      _toolResult(
        tool,
        result.content,
        isError:
            result.isError ||
            tool.call.failed ||
            tool.call.status == 'cancelled',
        structured: result.structured,
      );
    }
  }

  void _showTool(_Tool tool, {bool force = false}) {
    if (tool.shown) return;
    final call = tool.call;
    if (!force &&
        call.name == null &&
        call.title == null &&
        call.kind == null &&
        call.input.isEmpty) {
      return;
    }
    final use = claudeToolUse(call);
    tool
      ..shown = true
      ..name = use.name
      ..input = use.input;
    _assistant('msg_${newUuid()}', {
      'type': 'tool_use',
      'id': tool.id,
      'name': use.name,
      'input': use.input,
    });
  }

  void _toolResult(
    _Tool tool,
    Object content, {
    required bool isError,
    required Map<String, Object?>? structured,
  }) {
    tool.finished = true;
    final message = {
      'role': 'user',
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': tool.id,
          'content': content,
          if (isError) 'is_error': true,
        },
      ],
    };
    final entry = _store.append({
      'type': 'user',
      'kernelId': GrokEdition.kernelId,
      'message': message,
      'toolUseResult': ?structured,
    });
    _emit({
      'type': 'user',
      'uuid': entry['uuid'],
      'message': entry['message'],
      'parent_tool_use_id': null,
      'tool_use_result': ?structured,
    });
  }
}

/// Adds the key spellings the shared ACP->Claude tool converter reads when
/// Grok Build's raw input uses lowercase names, keeping the original fields.
_Json _normalizeRawInput(_Json update) {
  final raw = update['rawInput'];
  if (raw is! Map) return update;
  final input = Map<String, Object?>.from(raw.cast<String, Object?>());
  for (final (from, to) in const [
    ('path', 'Path'),
    ('file_path', 'Path'),
    ('command', 'CommandLine'),
    ('query', 'Query'),
    ('pattern', 'Pattern'),
  ]) {
    if (input[to] == null && input[from] is String) {
      input[to] = input[from];
    }
  }
  return {...update, 'rawInput': input};
}

_Json _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : const {};

class _Turn {
  final watch = Stopwatch()..start();
  final answer = StringBuffer();
  final tools = <String, _Tool>{};
  _Block? block;
  bool cancelled = false;
}

class _Block {
  _Block(this.thinking);
  final String id = 'msg_${newUuid()}';
  final bool thinking;
  final text = StringBuffer();
}

class _Tool {
  _Tool(String acpId)
    : id = 'toolu_grok_${newUuid()}',
      call = AcpToolCall(acpId);
  final String id;
  final AcpToolCall call;
  bool shown = false;
  bool finished = false;
  String name = 'Tool';
  Map<String, Object?> input = const {};
}
