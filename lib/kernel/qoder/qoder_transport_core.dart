import 'dart:async';
import 'dart:convert';

import 'package:bao_agent/bao_agent.dart' show SessionStore, newUuid;
import 'package:bao_remote/acp.dart' show AcpConnection, AcpError, AcpTransport;

import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart' show ClaudeHaikuCancelled;
import 'qoder_edition.dart';
import 'qoder_models.dart';
import 'qoder_rounds.dart';

typedef _Json = Map<String, Object?>;

/// Bridges standard ACP to the stream-json contract. The transcript is the
/// BaoCode view; Qoder owns the history that is sent back to its model.
class QoderTransport implements ClaudeCodeTransport {
  QoderTransport._(
    AcpTransport wire,
    this.launch,
    this._store,
    this._edition,
    this.denyPermissions,
    this._redact,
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
          _redact(exit.stderr),
          executable: _edition.command,
        ),
      );
      unawaited(_messages.close());
    });
  }

  static const sessionNote = QoderRounds.sessionNote;

  /// The original CN-only notes did not have a kernel id. Never pass a
  /// session id from one edition into the other edition's CLI.
  static String? savedSessionId(SessionStore store, QoderEdition edition) {
    final note = store.extras
        .where((note) => note['type'] == sessionNote)
        .lastOrNull;
    if (note == null) return null;
    final kernelId = note['kernelId'] ?? QoderEdition.cn.kernelId;
    final id = note['acpSessionId'];
    return kernelId == edition.kernelId && id is String && id.isNotEmpty
        ? id
        : null;
  }

  static const _rpcTimeout = Duration(seconds: 30);
  static const _defaultPermissions = 'default';
  static const _fullAccess = 'bypass_permissions';

  static Future<QoderTransport> start(
    AcpTransport wire,
    ClaudeLaunch launch,
    SessionStore store, {
    required QoderEdition edition,
    String? resume,
    bool denyPermissions = false,
    Future<void>? cancel,
    String? personalAccessToken,
  }) async {
    final token = personalAccessToken;
    final self = QoderTransport._(
      wire,
      launch,
      store,
      edition,
      denyPermissions,
      (text) => token == null || token.isEmpty
          ? text
          : text.replaceAll(token, '[redacted]'),
    );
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
        ClaudeUnavailable(:final message, :final detail) => detail ?? message,
        _ => '$error',
      };
      throw ClaudeUnavailable(
        self._redact('Could not open ${edition.label} ACP: $detail'),
      );
    }
  }

  final ClaudeLaunch launch;
  final SessionStore _store;
  final QoderEdition _edition;
  final bool denyPermissions;
  final String Function(String) _redact;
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
  String? _pendingTitle;
  QoderModels? _models;
  String? _defaultModel;
  String? _model;
  double? _credits;
  List<_Json> _commands = const [];
  _Turn? _turn;
  Timer? _cancelTimer;
  Future<void>? _settingModel;
  final _openingModeUpdates = <(String, String), _Json>{};
  _PermissionMode? _permissionMode;
  String _confirmedMode = _defaultPermissions;
  bool _permissionsNegotiated = false;
  _ModeChange? _modeChange;

  /// Qoder's CLI flag and ACP selector need not use the same ID. Keep
  /// the native ID on the wire and a stable ID in BaoCode's preferences.
  String? get _nativeFullAccess {
    final available = _permissionMode?.available;
    if (denyPermissions ||
        available == null ||
        !available.contains(_defaultPermissions)) {
      return null;
    }
    return ['yolo', _fullAccess].where(available.contains).firstOrNull;
  }

  String get _reportedPermission =>
      _confirmedMode == _nativeFullAccess ? _fullAccess : _confirmedMode;

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<void> get exited => _exited;

  List<RemoteModel> get models {
    final models = _models?.available;
    return models == null || models.isEmpty
        ? const [QoderModels.automatic]
        : models;
  }

  void _emit(_Json message) {
    if (!_messages.isClosed) {
      _messages.add({
        ...message,
        if (_publishedId) 'session_id': _store.sessionId,
      });
    }
  }

  Future<_Json> _rpc(String method, [_Json params = const {}]) async {
    try {
      return await _acp.request(method, params).timeout(_rpcTimeout);
    } on TimeoutException {
      close();
      throw ClaudeUnavailable('Qoder did not respond to $method.');
    } on AcpError catch (error) {
      if (!error.closed) {
        throw ClaudeUnavailable('$method: ${error.message}');
      }
      final exit = await _acp.exited.timeout(_rpcTimeout);
      final stderr = exit.stderr.trim();
      throw ClaudeUnavailable(
        'Qoder exited during $method (${exit.code})'
        '${stderr.isEmpty ? '.' : ': $stderr'}',
      );
    }
  }

  Future<void> _open(String? resume) async {
    final hello = await _rpc('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': const {},
      'clientInfo': const {'name': 'baocode', 'version': '1.0.0'},
    });
    if (hello['protocolVersion'] != 1) {
      throw ClaudeUnavailable(
        'Unsupported Qoder ACP version: ${hello['protocolVersion']}.',
      );
    }
    final capabilities = _map(hello['agentCapabilities']);
    _images = _map(capabilities['promptCapabilities'])['image'] == true;
    final newParams = {'cwd': _store.cwd, 'mcpServers': const []};
    if (resume != null) {
      _session = resume;
      _sendInstructions = false;
    }
    final method = switch (resume) {
      null => 'session/new',
      _ when capabilities['loadSession'] == true => 'session/load',
      _ when _map(capabilities['sessionCapabilities'])['resume'] is Map =>
        'session/resume',
      _ => throw const ClaudeUnavailable(
        'This Qoder CLI does not advertise session/load or session/resume; '
        'the conversation was not replaced with a new session.',
      ),
    };
    final session = await _rpc(method, {...newParams, 'sessionId': ?resume});
    if (_closing) throw const ClaudeUnavailable(_unsafeModeMessage);
    if (resume == null) {
      if (session['sessionId'] case final String id when id.isNotEmpty) {
        _session = id;
      } else {
        throw const ClaudeUnavailable('Qoder returned no ACP session ID.');
      }
    }
    _credits = _totalCredits(session) ?? 0;
    await _openPermissions(session);
    _models = QoderModels.read(session) ?? _models;
    _model = _defaultModel = _models?.current;
    if (launch.model case final String id when id.isNotEmpty) {
      await _setModel(id);
    }
    if (_closing) throw const ClaudeUnavailable(_unsafeModeMessage);
    _publishedId = resume != null;
    _started = true;
    _emitInit();
  }

  Future<void> _openPermissions(_Json session) async {
    final openingUpdates = [
      for (final entry in _openingModeUpdates.entries)
        if (entry.key.$1 == _session) entry.value,
    ];
    _openingModeUpdates.clear();
    // Some agents publish mode state while replaying history, before the
    // session RPC replies. Prefer its snapshot, but do not ignore a reported
    // non-default mode merely because the snapshot omitted mode state.
    final selector = _permissionMode =
        _PermissionMode.read(session) ??
        openingUpdates.map(_PermissionMode.readUpdate).nonNulls.firstOrNull;
    final mode = launch.permissionMode == _fullAccess
        ? _nativeFullAccess ?? _defaultPermissions
        : _defaultPermissions;
    final current = selector?.current ?? _defaultPermissions;
    // Contradictory values in one snapshot may be independent controls, not
    // stale notifications. Setting a single selector cannot resolve that.
    if (_PermissionMode.snapshotValues(session).any((id) => id != current)) {
      throw const ClaudeUnavailable(_unsafeModeMessage);
    }
    final conflictingUpdate = openingUpdates.any(
      (update) => _PermissionMode.reported(
        update,
        configId: selector?.configId,
      ).any((id) => id != current),
    );
    // The CLI always starts in default. A reported mode, including a loaded
    // session's mode, must be reconciled before any prompt is sent.
    _confirmedMode = current;
    _permissionsNegotiated = true;
    if (mode != current || conflictingUpdate) {
      await _changePermissions(mode, opening: true);
    }
  }

  Future<void> _changePermissions(String mode, {bool opening = false}) async {
    final selector = _permissionMode;
    if (selector == null || !selector.canSelect(mode)) {
      if (mode == _defaultPermissions) _unsafeMode();
      throw ClaudeUnavailable(
        'Qoder did not advertise permission mode "$mode".',
      );
    }
    final previous = _confirmedMode;
    final change = _modeChange = _ModeChange(mode);
    try {
      final reported = await _selectPermissions(selector, mode);
      if (reported == mode && _selectionIsCurrent(change, previous)) {
        _confirmedMode = mode;
        return;
      }
      if (opening ||
          mode == _defaultPermissions ||
          reported != previous ||
          change.sawTarget ||
          _closing) {
        throw ClaudeUnavailable(
          'Qoder did not confirm permission mode "$mode".',
        );
      }
      // The config RPC explicitly confirmed the previous mode and there was
      // no transition notification. This is a rejection, not an unknown state.
    } on Object {
      if (!_closing) {
        if (opening || mode == _defaultPermissions) {
          // A rejected downgrade must never release queued prompts into
          // Full Access, even if the agent confirmed it stayed in that mode.
          _unsafeMode();
        } else {
          await _rollbackPermissions(selector, previous);
        }
      }
      rethrow;
    } finally {
      _modeChange = null;
    }
    throw ClaudeUnavailable('Qoder did not confirm permission mode "$mode".');
  }

  Future<String?> _selectPermissions(
    _PermissionMode selector,
    String mode,
  ) async {
    if (selector.configId case final configId?) {
      final selected = await _rpc('session/set_config_option', {
        'sessionId': _session,
        'configId': configId,
        'value': mode,
      });
      final reported = _PermissionMode.configValues(
        selected,
        configId: configId,
      );
      return reported.length == 1 &&
              _PermissionMode.snapshotValues(selected)
                  .every((id) => id == reported.single)
          ? reported.single
          : null;
    }
    final selected = await _rpc('session/set_mode', {
      'sessionId': _session,
      'modeId': mode,
    });
    return _PermissionMode.snapshotValues(selected).every((id) => id == mode)
        ? mode
        : null;
  }

  bool _selectionIsCurrent(_ModeChange change, String previous) =>
      !_closing &&
      (!change.sawTarget ||
          change.lastReported != previous ||
          change.target == previous);

  Future<void> _rollbackPermissions(
    _PermissionMode selector,
    String previous,
  ) async {
    if (!selector.canSelect(previous)) {
      _unsafeMode();
      return;
    }
    final aborted = _modeChange!;
    final rollback = _modeChange = _ModeChange(previous);
    try {
      final reported = await _selectPermissions(selector, previous);
      if (reported == previous &&
          _selectionIsCurrent(rollback, aborted.target)) {
        return;
      }
    } on Object {
      // No prompt may be sent when rollback could not be verified.
    }
    if (!_closing) _unsafeMode();
  }

  void _emitInit() {
    _emit({
      'type': 'system',
      'subtype': 'init',
      'model': _model ?? 'auto',
      'permissionMode': _reportedPermission,
      'qoderSupportsFullAccess': _nativeFullAccess != null,
      'mcp_servers': const [],
    });
  }

  Future<void> _setModel(String id) async {
    // "auto" is the synthetic picker row only when the CLI has no catalog.
    final models = _models;
    final automatic =
        id == 'default' ||
        (id == 'auto' &&
            !(models?.available.any((model) => model.id == 'auto') ?? false));
    final wanted = automatic ? _defaultModel : id;
    if (wanted == _model) return;
    if (wanted == null ||
        models == null ||
        !models.available.any((model) => model.id == wanted)) {
      throw ClaudeUnavailable('Qoder did not advertise model "$id".');
    }
    if (models.configId case final configId?) {
      final result = await _rpc('session/set_config_option', {
        'sessionId': _session,
        'configId': configId,
        'value': wanted,
      });
      if (!_observeModes(
        _PermissionMode.snapshotValues(
          result,
          configId: _permissionMode?.configId,
        ),
      )) {
        throw const ClaudeUnavailable(_unsafeModeMessage);
      }
      final selected = QoderModels.read(result);
      if (selected?.current != wanted) {
        throw ClaudeUnavailable('Qoder did not confirm model "$wanted".');
      }
      _models = selected;
    } else {
      await _rpc('session/set_model', {
        'sessionId': _session,
        'modelId': wanted,
      });
    }
    _model = wanted;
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
            'current_permission_mode': _reportedPermission,
            'qoderSupportsFullAccess': _nativeFullAccess != null,
          };
        case 'set_model':
          if (_turn != null || _settingModel != null || _modeChange != null) {
            throw const ClaudeUnavailable(
              'Wait until the Qoder turn finishes to switch models.',
            );
          }
          if (request['model'] case final String model) {
            final selecting = _settingModel = _setModel(model);
            try {
              await selecting;
            } finally {
              _settingModel = null;
            }
          } else {
            throw const ClaudeUnavailable('A Qoder model ID is required.');
          }
          response = {'model': _model ?? 'auto'};
        case 'get_settings':
          response = {
            'applied': {'model': _model ?? 'auto'},
          };
        case 'set_permission_mode':
          final mode = switch (request['mode']) {
            _defaultPermissions => _defaultPermissions,
            _fullAccess => _nativeFullAccess,
            _ => null,
          };
          if (mode == null) {
            throw const ClaudeUnavailable('Unsupported Qoder permission mode.');
          }
          if (_modeChange != null || _turn != null || _settingModel != null) {
            throw const ClaudeUnavailable(
              'Wait until Qoder is idle to switch permission modes.',
            );
          }
          if (mode != _confirmedMode) await _changePermissions(mode);
          response = {'mode': _reportedPermission};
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
            'Not supported by Qoder ACP: ${request['subtype']}.',
          );
      }
      _reply(id, {'subtype': 'success', 'response': response});
    } on Object catch (error) {
      _reply(id, {'subtype': 'error', 'error': _redact('$error')});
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
        _settingModel != null ||
        _modeChange != null ||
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
    _Json? turnUsage;
    double? turnCredits;
    String? turnModel;
    DateTime? promptAt;
    try {
      final message = _map(user['message']);
      final blocks = _promptBlocks(message['content']);
      if (!_publishedId && launch.persist) {
        _store.note({
          'type': sessionNote,
          'kernelId': _edition.kernelId,
          'acpSessionId': _session,
        });
        if (_pendingTitle case final title?) {
          _store.note({'type': 'custom-title', 'customTitle': title});
          _pendingTitle = null;
        }
      }
      final prompt = _store.append({
        'type': 'user',
        'uuid': user['uuid'],
        'kernelId': _edition.kernelId,
        'message': message,
      });
      promptAt = DateTime.now();
      if (!_publishedId && launch.persist) {
        _publishedId = true;
        _emitInit();
      }
      _emit({
        'type': 'system',
        'subtype': 'session_state_changed',
        'state': 'running',
      });
      // ACP has no system message. Supply workspace instructions as a separate
      // text block once, never as a subprocess argument or in our transcript.
      final instructions = launch.systemPrompt;
      final pending = _acp.request('session/prompt', {
        'sessionId': _session,
        'prompt': [
          if (_sendInstructions && instructions.isNotEmpty)
            {
              'type': 'text',
              'text': '<instructions>\n$instructions\n</instructions>',
            },
          ...blocks,
        ],
      });
      _emit({
        'type': 'system',
        'subtype': QoderRounds.sentEvent,
        'prompt_uuid': prompt['uuid'],
      });
      final response = await pending;
      _sendInstructions = false;
      if (response['stopReason'] case final String value) reason = value;
      turnUsage = _resultUsage(response);
      turnCredits = _creditsDelta(response);
      turnModel = _resultModel(response);
      switch (reason) {
        case 'end_turn' || 'cancelled' || 'max_tokens' || 'max_turn_requests':
          break;
        case 'refusal':
          error = 'Qoder refused the prompt.';
        default:
          error = 'Qoder returned an invalid stop reason: $reason.';
      }
    } on Object catch (failure) {
      error = _redact('Qoder session/prompt: $failure');
      // No response snapshot: the next valid one only calibrates.
      _credits = null;
    } finally {
      _cancelTimer?.cancel();
      _clearPermissions();
      try {
        if (!_closing) {
          final cancelled = turn.cancelled || reason == 'cancelled';
          _flush(turn);
          for (final tool in turn.tools.values) {
            if (!tool.finished) {
              _toolResult(
                tool,
                cancelled ? 'Cancelled.' : 'No tool result was reported.',
                failed: true,
              );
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
            'usage': ?turnUsage,
            'qoderCredits': ?turnCredits,
            'model': ?turnModel,
            'prompt_at': ?promptAt?.toUtc().toIso8601String(),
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

  double? _creditsDelta(_Json response) {
    final total = _totalCredits(response);
    if (total == null) {
      // A snapshot lost mid-session: the next valid one only calibrates.
      _credits = null;
      return null;
    }
    final before = _credits;
    _credits = total;
    if (before == null) return null;
    if (total < before) return total;
    return total - before;
  }

  String? _resultModel(_Json response) {
    if (response['model'] case final String model
        when model.trim().isNotEmpty) {
      return model;
    }
    final meta = _asMap(response['_meta']);
    if (meta != null) {
      for (final key in const ['model', 'modelId']) {
        if (meta[key] case final String model when model.trim().isNotEmpty) {
          return model;
        }
      }
    }
    return _model;
  }

  List<_Json> _promptBlocks(Object? content) {
    final raw = content is String
        ? [
            {'type': 'text', 'text': content},
          ]
        : content;
    if (raw is! List || raw.isEmpty) {
      throw const ClaudeUnavailable('Empty Qoder prompt.');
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
            'Qoder did not advertise support for this image prompt.',
          ),
          _ => throw const ClaudeUnavailable(
            'Unsupported Qoder prompt content.',
          ),
        },
    ];
  }

  void interrupt() {
    final turn = _turn;
    if (turn == null || turn.cancelled || _closing) return;
    turn.cancelled = true;
    _clearPermissions();
    _acp.notify('session/cancel', {'sessionId': _session});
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
      throw const AcpError(-32601, 'Unsupported Qoder client request.');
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
        'tool_name': 'QoderTool',
        'display_name':
            '${_edition.label}: ${tool['title'] ?? tool['kind'] ?? 'tool'}',
        'input': input,
        'decision_reason_type':
            'classifier', // Never auto-approve in Full Access.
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
    if (update['sessionUpdate'] case final String kind
        when kind == 'current_mode_update' || kind == 'config_option_update') {
      if (!_permissionsNegotiated) {
        if (params['sessionId'] case final String id) {
          _openingModeUpdates[(id, kind)] = update;
        }
      } else if (!_observeModes(
        _PermissionMode.reported(update, configId: _permissionMode?.configId),
      )) {
        return;
      }
      if (kind == 'config_option_update') {
        _models = QoderModels.read(update) ?? _models;
        if (_models?.current case final current? when current.isNotEmpty) {
          _model = current;
        }
      }
      return;
    }
    if (update['sessionUpdate'] == 'available_commands_update') {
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
    // A load replays history into ACP, but our local mirror already contains
    // that history with stable message IDs. Never inject it into a live turn.
    final turn = _turn;
    if (turn == null) return;
    try {
      switch (update['sessionUpdate']) {
        case 'agent_message_chunk' || 'agent_thought_chunk':
          if (update['content'] case {'type': 'text', 'text': final String text}
              when text.isNotEmpty) {
            _chunk(
              turn,
              text,
              thinking: update['sessionUpdate'] == 'agent_thought_chunk',
            );
          }
        case 'tool_call' || 'tool_call_update':
          _tool(turn, update);
      }
    } on Object catch (error) {
      _failTranscript(error);
    }
  }

  bool _observeModes(Iterable<String> modes) {
    for (final reported in modes) {
      final change = _modeChange;
      if (reported != _confirmedMode && reported != change?.target) {
        _unsafeMode();
        return false;
      }
      // Notifications describe observed state, never authorize a change
      // or substitute for a reply to the client's selection request.
      change?.observe(reported);
    }
    return true;
  }

  static const _unsafeModeMessage =
      'Qoder permission mode could not be verified; the connection was closed.';

  void _unsafeMode() {
    if (_started) {
      _emit({
        'type': 'result',
        'subtype': 'error_during_execution',
        'is_error': true,
        'result': _unsafeModeMessage,
      });
    }
    close();
  }

  void _failTranscript(Object error) {
    _emit({
      'type': 'result',
      'subtype': 'error_during_execution',
      'is_error': true,
      'result': 'Could not record Qoder conversation: $error',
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
      'kernelId': _edition.kernelId,
      'message': {
        'type': 'message',
        'role': 'assistant',
        'id': id,
        'model': _model ?? 'auto',
        'content': [block],
      },
    };
    if (persist) _store.append(entry);
    _emit({...entry, 'parent_tool_use_id': null});
  }

  void _tool(_Turn turn, _Json update) {
    final id = update['toolCallId'];
    if (id is! String || id.isEmpty) return;
    _flush(turn);
    final tool = turn.tools.putIfAbsent(id, () => _Tool());
    if (!tool.shown) {
      tool.shown = true;
      _assistant('msg_${newUuid()}', {
        'type': 'tool_use',
        'id': tool.id,
        'name': 'QoderTool',
        'input': {
          'title': ?update['title'],
          'kind': ?update['kind'],
          ..._map(update['rawInput']),
        },
      });
    }
    if (tool.finished) return;
    if (update.containsKey('content')) tool.content = update['content'];
    if (update.containsKey('rawOutput')) tool.output = update['rawOutput'];
    final status = update['status'];
    if (status == 'completed' || status == 'failed') {
      final content = tool.content;
      final texts = [
        if (content is List)
          for (final block in content)
            if (block case {
              'type': 'content',
              'content': {'type': 'text', 'text': final String text},
            })
              text,
      ];
      final output = tool.output;
      _toolResult(
        tool,
        texts.isNotEmpty
            ? texts.join('\n')
            : output == null
            ? content is List && content.isNotEmpty
                  ? jsonEncode(content)
                  : '(no output)'
            : output is String
            ? output
            : jsonEncode(output),
        failed: status == 'failed',
      );
    }
  }

  void _toolResult(_Tool tool, String text, {required bool failed}) {
    tool.finished = true;
    final entry = _store.append({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': tool.id,
            'content': text,
            'is_error': failed,
          },
        ],
      },
    });
    _emit({
      'type': 'user',
      'uuid': entry['uuid'],
      'message': entry['message'],
      'parent_tool_use_id': null,
    });
  }
}

_Json? _resultUsage(_Json response) {
  final tokens =
      _usableTokens(_asMap(response['usage']), const [
        'inputTokens',
        'outputTokens',
        'cachedReadTokens',
        'cachedWriteTokens',
      ]) ??
      _usableTokens(
        _asMap(_asMap(_asMap(response['_meta'])?['quota'])?['token_count']),
        const [
          'input_tokens',
          'output_tokens',
          'cache_read_input_tokens',
          'cache_creation_input_tokens',
        ],
      );
  if (tokens == null) return null;
  return {
    'input_tokens': tokens.input,
    'output_tokens': tokens.output,
    'cache_read_input_tokens': tokens.cacheRead,
    'cache_creation_input_tokens': tokens.cacheWrite,
  };
}

typedef _TokenCounts = ({int input, int output, int cacheRead, int cacheWrite});

_TokenCounts? _usableTokens(Map<Object?, Object?>? map, List<String> keys) {
  final tokens = _readTokens(map, keys);
  if (tokens == null) return null;
  final cleaned = _cleanTokens(tokens);
  return cleaned.input > 0 ||
          cleaned.output > 0 ||
          cleaned.cacheRead > 0 ||
          cleaned.cacheWrite > 0
      ? cleaned
      : null;
}

_TokenCounts _cleanTokens(_TokenCounts tokens) {
  var cacheRead = tokens.cacheRead;
  var cacheWrite = tokens.cacheWrite;
  if (cacheRead + cacheWrite > tokens.input) {
    // Anomalous cache counts must not grow the call's total past its input.
    cacheRead = 0;
    cacheWrite = 0;
  }
  final uncached = tokens.input - cacheRead - cacheWrite;
  return (
    input: uncached > 0 ? uncached : 0,
    output: tokens.output,
    cacheRead: cacheRead,
    cacheWrite: cacheWrite,
  );
}

_TokenCounts? _readTokens(Map<Object?, Object?>? map, List<String> keys) {
  if (map == null) return null;
  final input = _tokenCount(map[keys[0]]);
  final output = _tokenCount(map[keys[1]]);
  final cacheRead = _tokenCount(map[keys[2]]);
  final cacheWrite = _tokenCount(map[keys[3]]);
  if (input == null &&
      output == null &&
      cacheRead == null &&
      cacheWrite == null) {
    return null;
  }
  return (
    input: input ?? 0,
    output: output ?? 0,
    cacheRead: cacheRead ?? 0,
    cacheWrite: cacheWrite ?? 0,
  );
}

int? _tokenCount(Object? value) {
  final number = _finiteNumber(value);
  if (number == null || number < 0) return null;
  return number.round();
}

double? _totalCredits(_Json response) {
  final meta = _asMap(response['_meta']);
  final quota = _asMap(meta?['quota']);
  final value = _finiteNumber(quota?['total_credits']);
  if (value == null || value < 0) return null;
  return value.toDouble();
}

Map<Object?, Object?>? _asMap(Object? value) =>
    value is Map ? value.cast<Object?, Object?>() : null;

num? _finiteNumber(Object? value) => switch (value) {
  final num number when number.isFinite => number,
  final String text => switch (num.tryParse(text.trim())) {
    final number? when number.isFinite => number,
    _ => null,
  },
  _ => null,
};

_Json _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : const {};

/// A session's permission selector, with the same priority as ACP config
/// options over their legacy counterparts. Only explicit options can opt in.
class _PermissionMode {
  const _PermissionMode(this.current, this.available, {this.configId});

  final String current;
  final Set<String> available;
  final String? configId;

  bool canSelect(String mode) =>
      available.contains(mode) ||
      (configId != null && mode == QoderTransport._defaultPermissions);

  static _PermissionMode? read(_Json state) {
    for (final config in _modeConfigs(state)) {
      if (config case {'id': final String id, 'currentValue': final String mode}
          when id.isNotEmpty) {
        return _PermissionMode(
          mode,
          _ids(config['options'], 'value').toSet(),
          configId: id,
        );
      }
    }
    if (state['modes'] case {'currentModeId': final String current}) {
      return _PermissionMode(
        current,
        _ids(_map(state['modes'])['availableModes'], 'id').toSet(),
      );
    }
    return null;
  }

  static _PermissionMode? readUpdate(_Json update) {
    if (update case {'currentModeId': final String mode}) {
      // The legacy notification reports the current ID, not the catalog.
      return _PermissionMode(mode, const {});
    }
    return read(update);
  }

  static Iterable<String> reported(_Json update, {String? configId}) sync* {
    switch (update['sessionUpdate']) {
      case 'current_mode_update':
        if (update['currentModeId'] case final String mode) yield mode;
      case 'config_option_update':
        yield* configValues(update, configId: configId);
    }
  }

  static Iterable<String> snapshotValues(
    _Json state, {
    String? configId,
  }) sync* {
    yield* configValues(state, configId: configId);
    if (state['modes'] case {'currentModeId': final String mode}) yield mode;
  }

  static List<String> configValues(_Json state, {String? configId}) => [
    for (final config in _modeConfigs(state, configId: configId))
      if (config['currentValue'] case final String mode) mode,
  ];

  static Iterable<_Json> _modeConfigs(_Json state, {String? configId}) sync* {
    if (state['configOptions'] case final List<Object?> configs) {
      for (final row in configs) {
        final config = _map(row);
        if (config['category'] == 'mode' ||
            configId != null && config['id'] == configId) {
          yield config;
        }
      }
    }
  }

  static Iterable<String> _ids(Object? options, String key) sync* {
    if (options is! List) return;
    for (final row in options) {
      final option = _map(row);
      if (option[key] case final String id) {
        yield id;
      } else {
        yield* _ids(option['options'], key);
      }
    }
  }
}

class _ModeChange {
  _ModeChange(this.target);

  final String target;
  bool sawTarget = false;
  String? lastReported;

  void observe(String mode) {
    lastReported = mode;
    if (mode == target) sawTarget = true;
  }
}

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
  final String id = 'toolu_qoder_${newUuid()}';
  bool shown = false;
  bool finished = false;
  Object? content;
  Object? output;
}
