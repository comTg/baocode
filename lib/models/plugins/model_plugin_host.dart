import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'model_plugin_transport.dart';
import 'plugin_network_gate.dart';

export 'model_plugin_transport.dart';

/// One serialized child process for one plugin package, version, site and
/// account identifier. The process starts lazily on the first listened request
/// and is shut down after [idleTimeout] without activity, on [close], or when a
/// protocol, timeout or process failure happens.
class ModelPluginHost {
  ModelPluginHost({
    required this.nodeExecutable,
    required this.hostScriptPath,
    required this.packageDirectory,
    required this.packageVersion,
    required this.site,
    this.launcher,
    this.accountId = '',
    this.handshakeTimeout = modelPluginDefaultHandshakeTimeout,
    this.requestTimeout = modelPluginDefaultRequestTimeout,
    this.idleTimeout = modelPluginDefaultIdleTimeout,
    this.closeGrace = modelPluginDefaultCloseGrace,
    this.maxFrameBytes = modelPluginDefaultMaxFrameBytes,
    this.maxBacklog = 1,
    this.network,
  }) {
    _validate();
  }

  final String nodeExecutable;
  final String hostScriptPath;
  final String packageDirectory;
  final String packageVersion;
  final ModelPluginSite site;

  /// Null means no isolated launcher is available; requests fail closed with
  /// [ModelPluginFailure.isolationUnavailable].
  final ModelPluginLauncher? launcher;
  final String accountId;
  final Duration handshakeTimeout;
  final Duration requestTimeout;
  final Duration idleTimeout;
  final Duration closeGrace;
  final int maxFrameBytes;
  final int maxBacklog;
  final PluginNetworkGate? network;

  _HostProcess? _slot;
  Future<_HostProcess>? _startingFuture;
  Future<void>? _closingFuture;
  bool _closed = false;
  bool _pumpScheduled = false;
  Timer? _idleTimer;
  Timer? _requestTimer;
  int _nextId = 0;
  _HostRequest? _active;
  final List<_HostRequest> _queue = <_HostRequest>[];

  bool get isRunning => _slot != null;

  static final _controlChars = RegExp(r'[\x00-\x1f]');
  static final _versionPattern = RegExp(
    r'^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$',
  );
  static const _handshakeCodes = {
    'version_mismatch',
    'site_mismatch',
    'invalid_package',
    'invalid_plugin',
    'invalid_handshake',
    'frame_too_large',
  };
  static const _wireCodes = {
    'not_logged_in',
    'invalid_request',
    'rate_limited',
    'upstream_error',
    'unsupported',
    'busy',
    'cancelled',
    'too_large',
  };

  static const _isolationUnavailable = ModelPluginException(
    ModelPluginFailure.isolationUnavailable,
    'No isolation launcher is available for the plugin host.',
  );
  static const _closedException = ModelPluginException(
    ModelPluginFailure.closed,
    'The plugin host is closed.',
  );
  static const _busyException = ModelPluginException(
    ModelPluginFailure.busy,
    'The plugin host has too many pending requests.',
  );
  static const _processExitedException = ModelPluginException(
    ModelPluginFailure.processExited,
    'The plugin host stopped unexpectedly.',
  );
  static const _protocolException = ModelPluginException(
    ModelPluginFailure.protocolFailed,
    'The plugin host sent an invalid message.',
  );
  static const _frameTooLargeException = ModelPluginException(
    ModelPluginFailure.frameTooLarge,
    'The plugin host message is too large.',
  );
  static const _timeoutException = ModelPluginException(
    ModelPluginFailure.timeout,
    'The plugin request timed out.',
  );
  static const _handshakeFailedException = ModelPluginException(
    ModelPluginFailure.handshakeFailed,
    'The plugin host handshake failed.',
  );
  static const _startFailedException = ModelPluginException(
    ModelPluginFailure.handshakeFailed,
    'The plugin host could not be started.',
  );

  Never _invalidConfiguration(String message) => throw ModelPluginException(
    ModelPluginFailure.invalidConfiguration,
    message,
  );

  void _validate() {
    _validateAbsolute(nodeExecutable, 'Node executable', mustExist: false);
    _validateAbsolute(hostScriptPath, 'Host script', mustExist: true);
    _validateAbsolute(
      packageDirectory,
      'Plugin package directory',
      mustExist: true,
      directory: true,
    );
    if (!_versionPattern.hasMatch(packageVersion)) {
      _invalidConfiguration('The plugin package version is invalid.');
    }
    if (_controlChars.hasMatch(accountId) || accountId.length > 256) {
      _invalidConfiguration('The plugin account identifier is invalid.');
    }
    if (handshakeTimeout <= Duration.zero ||
        requestTimeout <= Duration.zero ||
        idleTimeout <= Duration.zero ||
        closeGrace <= Duration.zero) {
      _invalidConfiguration('The plugin host timeouts must be positive.');
    }
    if (maxFrameBytes < 1024 ||
        maxFrameBytes > modelPluginAbsoluteMaxFrameBytes) {
      _invalidConfiguration('The plugin host frame limit is out of range.');
    }
    if (maxBacklog < 0 || maxBacklog > 64) {
      _invalidConfiguration('The plugin host backlog limit is out of range.');
    }
  }

  void _validateAbsolute(
    String value,
    String label, {
    required bool mustExist,
    bool directory = false,
  }) {
    if (value.isEmpty ||
        _controlChars.hasMatch(value) ||
        !p.isAbsolute(value)) {
      _invalidConfiguration('The $label path must be an absolute path.');
    }
    if (!mustExist) return;
    final type = FileSystemEntity.typeSync(value);
    final expected = directory
        ? FileSystemEntityType.directory
        : FileSystemEntityType.file;
    if (type != expected) {
      _invalidConfiguration(
        'The $label is missing or has the wrong file type.',
      );
    }
  }

  List<String> _arguments() => [
    '--permission',
    '--allow-fs-read=$hostScriptPath',
    '--allow-fs-read=$packageDirectory',
    hostScriptPath,
    packageDirectory,
    packageVersion,
    site.wireName,
  ];

  Map<String, String> _environment(String workingDirectory) =>
      Platform.isWindows
      ? {
          'SystemRoot':
              Platform.environment['SystemRoot'] ??
              Platform.environment['WINDIR'] ??
              r'C:\Windows',
          'TEMP': workingDirectory,
          'TMP': workingDirectory,
        }
      : {'HOME': workingDirectory, 'TMPDIR': workingDirectory, 'LANG': 'C'};

  static void _ignoreFuture<T>(Future<T>? future) {
    if (future == null) return;
    future.then<void>((_) {}, onError: (Object _) {});
  }

  /// Runs a streaming chat completion through the plugin. The request starts
  /// only when the returned stream is listened to. Chunks are raw bytes from
  /// the upstream response body (SSE or JSON as returned) and are not
  /// interpreted or executed here. Cancelling the subscription aborts the
  /// upstream request; timeouts and crashes fail all pending requests and
  /// never retry.
  Stream<List<int>> chat(
    Map<String, Object?> body, {
    PluginNetworkGrant? grant,
  }) {
    late final _HostRequest request;
    final controller = StreamController<List<int>>(
      onListen: () => _submit(request),
      onPause: () => request.paused = true,
      onResume: () {
        request.paused = false;
        _flushAck(request);
      },
      onCancel: () => _cancelRequest(request),
    );
    request = _HostRequest.chat(
      id: 'r${++_nextId}',
      body: body,
      controller: controller,
      grant: grant,
    );
    return controller.stream;
  }

  /// Lists models through the plugin's public `provider.models` hook.
  Future<Object?> listModels({PluginNetworkGrant? grant}) {
    if (_closed) return Future.error(_closedException);
    final completer = Completer<Object?>();
    _submit(
      _HostRequest.models(id: 'r${++_nextId}', result: completer, grant: grant),
    );
    return completer.future;
  }

  /// Shuts the child process down, fails anything still pending and rejects
  /// later requests. Safe to call more than once.
  Future<void> close() {
    if (_closed) return _closingFuture ?? Future<void>.value();
    _closed = true;
    _cancelIdleTimer();
    _requestTimer?.cancel();
    _requestTimer = null;
    final slot = _slot;
    if (slot != null) {
      _detachSlot(slot);
      if (!slot.handshake.isCompleted) {
        slot.handshake.completeError(_closedException);
      }
    }
    _failRequests(_closedException);
    final closing = slot == null
        ? Future<void>.value()
        : _stopSlot(slot, graceful: true);
    _closingFuture = closing;
    return closing;
  }

  void _submit(_HostRequest request) {
    if (_closed) {
      _finishRequest(request, error: _closedException);
      return;
    }
    final grantError = _grantError(request);
    if (grantError != null) {
      _finishRequest(request, error: grantError);
      return;
    }
    if (_active == null && _queue.isEmpty) {
      _active = request;
      _cancelIdleTimer();
      unawaited(_run(request));
      return;
    }
    if (_queue.length >= maxBacklog) {
      _finishRequest(request, error: _busyException);
      return;
    }
    _queue.add(request);
  }

  ModelPluginException? _grantError(_HostRequest request) {
    final gate = network;
    final grant = request.grant;
    if (gate == null) {
      return grant == null
          ? null
          : const ModelPluginException(
              ModelPluginFailure.invalidConfiguration,
              'A plugin network grant is not expected.',
            );
    }
    if (grant == null) {
      return const ModelPluginException(
        ModelPluginFailure.invalidConfiguration,
        'A plugin network grant is required.',
      );
    }
    final expected = request.kind == _RequestKind.chat
        ? PluginNetworkOperation.chat
        : PluginNetworkOperation.catalog;
    if (grant.site != site || grant.operation != expected) {
      return const ModelPluginException(
        ModelPluginFailure.invalidConfiguration,
        'The plugin network grant does not match this request.',
      );
    }
    if (request.kind == _RequestKind.chat &&
        (grant.model == null || request.body?['model'] != grant.model)) {
      return const ModelPluginException(
        ModelPluginFailure.invalidConfiguration,
        'The plugin network grant does not match this request.',
      );
    }
    return null;
  }

  void _schedulePump() {
    if (_pumpScheduled) return;
    _pumpScheduled = true;
    scheduleMicrotask(() {
      _pumpScheduled = false;
      _pump();
    });
  }

  void _pump() {
    if (_closed || _active != null || _queue.isEmpty) return;
    final request = _queue.removeAt(0);
    _active = request;
    _cancelIdleTimer();
    unawaited(_run(request));
  }

  Future<void> _run(_HostRequest request) async {
    final _HostProcess slot;
    try {
      slot = await _ensureStarted();
    } on ModelPluginException catch (error) {
      _failRequests(error);
      return;
    } on Object {
      _failRequests(
        const ModelPluginException(
          ModelPluginFailure.handshakeFailed,
          'The plugin host could not be started.',
        ),
      );
      return;
    }
    if (request.terminal) {
      _scheduleIdle();
      return;
    }
    if (!identical(_slot, slot) || !slot.ready) {
      _finishRequest(request, error: _processExitedException);
      return;
    }
    request.sent = true;
    _requestTimer?.cancel();
    _requestTimer = Timer(
      requestTimeout,
      () => _onRequestTimeout(slot, request),
    );
    try {
      if (request.kind == _RequestKind.chat) {
        await _sendTo(slot, {
          'type': 'chat',
          'id': request.id,
          'body': request.body,
        });
      } else {
        await _sendTo(slot, {'type': 'models', 'id': request.id});
      }
    } on ModelPluginException catch (error) {
      if (request.terminal || !identical(_slot, slot)) return;
      if (error.failure == ModelPluginFailure.frameTooLarge) {
        _finishRequest(request, error: error);
        return;
      }
      _failSlot(slot, error);
    } on Object {
      if (!request.terminal && identical(_slot, slot)) {
        _failSlot(slot, _processExitedException);
      }
    }
  }

  Future<_HostProcess> _ensureStarted() {
    final current = _slot;
    if (current != null && current.ready) return Future.value(current);
    final starting = _startingFuture;
    if (starting != null) return starting;
    late final Future<_HostProcess> wrapped;
    wrapped = _startProcess().whenComplete(() {
      if (identical(_startingFuture, wrapped)) _startingFuture = null;
    });
    _startingFuture = wrapped;
    return wrapped;
  }

  Future<_HostProcess> _startProcess() async {
    if (_closed) throw _closedException;
    final launcher = this.launcher;
    if (launcher == null) throw _isolationUnavailable;

    final Directory workDirectory;
    try {
      workDirectory = await Directory.systemTemp.createTemp(
        'baocode-model-plugin-host-',
      );
    } on Object {
      throw _startFailedException;
    }
    if (_closed) {
      await _deleteWorkDirectory(workDirectory);
      throw _closedException;
    }

    final spec = ModelPluginProcessSpec(
      nodeExecutable: nodeExecutable,
      hostScriptPath: hostScriptPath,
      packageDirectory: packageDirectory,
      packageVersion: packageVersion,
      site: site,
      workingDirectory: workDirectory.path,
      environment: _environment(workDirectory.path),
      maxFrameBytes: maxFrameBytes,
      arguments: _arguments(),
    );
    final ModelPluginProcess process;
    try {
      process = await launcher.launch(spec);
    } on Object {
      await _deleteWorkDirectory(workDirectory);
      throw _startFailedException;
    }

    final slot = _HostProcess(
      process: process,
      workDirectory: workDirectory,
      helloId: 'h${++_nextId}',
    );
    _ignoreFuture(process.exitCode);
    if (_closed) {
      await _stopSlot(slot, graceful: false);
      throw _closedException;
    }

    _slot = slot;
    _ignoreFuture(slot.handshake.future);
    slot.stdoutSub = process.stdout.listen(
      (List<int> chunk) => _onStdout(slot, chunk),
      onError: (Object _) => _failSlot(slot, _protocolException),
      onDone: () {},
      cancelOnError: false,
    );
    slot.stderrSub = process.stderr.listen(
      (List<int> _) {},
      onError: (Object _) {},
      onDone: () {},
      cancelOnError: false,
    );
    _ignoreFuture(
      process.exitCode.then<void>(
        (_) => _onExit(slot),
        onError: (Object _) => _onExit(slot),
      ),
    );

    ModelPluginException error;
    try {
      await _exchangeHello(slot).timeout(handshakeTimeout);
      return slot;
    } on TimeoutException {
      error = const ModelPluginException(
        ModelPluginFailure.timeout,
        'The plugin host did not finish the handshake in time.',
      );
    } on ModelPluginException catch (caught) {
      error = caught;
    } on Object {
      error = _handshakeFailedException;
    }
    await _abortStart(slot, error);
    throw error;
  }

  Future<void> _exchangeHello(_HostProcess slot) async {
    await _writeTo(slot.process, {
      'type': 'hello',
      'id': slot.helloId,
      'protocol': modelPluginProtocol,
      'protocolVersion': modelPluginProtocolVersion,
      'site': site.wireName,
      'account': accountId,
      'maxFrameBytes': maxFrameBytes,
    });
    await slot.handshake.future;
  }

  Future<void> _abortStart(
    _HostProcess slot,
    ModelPluginException error,
  ) async {
    _detachSlot(slot);
    if (!slot.handshake.isCompleted) {
      slot.handshake.completeError(error);
    }
    await _stopSlot(slot, graceful: false);
  }

  Future<void> _sendTo(
    _HostProcess slot,
    Map<String, Object?> frame, {
    bool ignoreErrors = false,
  }) async {
    if (!identical(_slot, slot)) {
      if (ignoreErrors) return;
      throw _processExitedException;
    }
    try {
      await _writeTo(slot.process, frame);
    } on ModelPluginException {
      if (!ignoreErrors) rethrow;
    } on Object {
      if (!ignoreErrors) throw _processExitedException;
    }
  }

  Future<void> _writeTo(
    ModelPluginProcess process,
    Map<String, Object?> frame,
  ) async {
    final bytes = utf8.encode(jsonEncode(frame));
    if (bytes.length > maxFrameBytes) throw _frameTooLargeException;
    final line = Uint8List(bytes.length + 1);
    line.setRange(0, bytes.length, bytes);
    line[bytes.length] = 0x0a;
    await process.write(line);
  }

  void _detachSlot(_HostProcess slot) {
    if (!identical(_slot, slot)) return;
    _slot = null;
    _cancelIdleTimer();
    _requestTimer?.cancel();
    _requestTimer = null;
  }

  Future<void> _stopSlot(_HostProcess slot, {required bool graceful}) {
    final existing = slot.stopFuture;
    if (existing != null) return existing;
    final future = _stopSlotOnce(slot, graceful: graceful);
    slot.stopFuture = future;
    _ignoreFuture(future);
    return future;
  }

  Future<void> _stopSlotOnce(
    _HostProcess slot, {
    required bool graceful,
  }) async {
    final process = slot.process;
    if (!graceful) _kill(process);
    final stdout = slot.stdoutSub;
    slot.stdoutSub = null;
    final stderr = slot.stderrSub;
    slot.stderrSub = null;
    await _cancelSubscription(stdout);
    await _cancelSubscription(stderr);
    if (graceful && slot.ready) {
      await _bounded(() => _writeTo(process, const {'type': 'shutdown'}));
    }
    await _bounded(process.closeInput);
    if (!await _bounded(() => process.exitCode)) {
      _kill(process);
      await _bounded(() => process.exitCode);
    }
    await _deleteWorkDirectory(slot.workDirectory);
  }

  Future<bool> _bounded<T>(Future<T> Function() action) async {
    try {
      await action().timeout(closeGrace);
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _cancelSubscription(
    StreamSubscription<List<int>>? subscription,
  ) async {
    if (subscription == null) return;
    try {
      await subscription.cancel();
    } on Object {
      // The stream is already gone.
    }
  }

  static void _kill(ModelPluginProcess process) {
    try {
      process.kill();
    } on Object {
      // Already gone.
    }
  }

  static Future<void> _deleteWorkDirectory(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on Object {
      // Best-effort cleanup of a throwaway directory.
    }
  }

  void _onExit(_HostProcess slot) {
    if (!identical(_slot, slot)) {
      _ignoreFuture(_stopSlot(slot, graceful: false));
      return;
    }
    _detachSlot(slot);
    if (!slot.handshake.isCompleted) {
      slot.handshake.completeError(_processExitedException);
    }
    _failRequests(_processExitedException);
    _ignoreFuture(_stopSlot(slot, graceful: false));
  }

  void _onStdout(_HostProcess slot, List<int> chunk) {
    if (!identical(_slot, slot)) return;
    final line = slot.line;
    var start = 0;
    for (var i = 0; i < chunk.length; i++) {
      if (chunk[i] == 0x0a) {
        final segment = i - start;
        if (line.length + segment > maxFrameBytes) {
          _failSlot(slot, _frameTooLargeException);
          return;
        }
        if (segment > 0) line.addAll(chunk.getRange(start, i));
        start = i + 1;
        if (line.isNotEmpty) {
          var end = line.length;
          if (line[end - 1] == 0x0d) end--;
          final bytes = Uint8List.fromList(
            end == line.length ? line : line.sublist(0, end),
          );
          line.clear();
          _handleLine(slot, bytes);
          if (!identical(_slot, slot)) return;
        } else {
          line.clear();
        }
      } else if (line.length + (i - start) + 1 > maxFrameBytes) {
        _failSlot(slot, _frameTooLargeException);
        return;
      }
    }
    if (start < chunk.length) line.addAll(chunk.getRange(start, chunk.length));
  }

  void _handleLine(_HostProcess slot, List<int> bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on Object {
      _failSlot(slot, _protocolException);
      return;
    }
    if (decoded is! Map) {
      _failSlot(slot, _protocolException);
      return;
    }
    _handleMessage(slot, decoded.cast<String, Object?>());
  }

  void _handleMessage(_HostProcess slot, Map<String, Object?> frame) {
    final type = frame['type'];
    if (type is! String) {
      _failSlot(slot, _protocolException);
      return;
    }
    if (!slot.ready) {
      _handleHandshake(slot, frame, type);
      return;
    }
    if (_isNetFrame(type)) {
      _handleNetFrame(slot, frame, type);
      return;
    }
    final id = frame['id'];
    if (id is! String) {
      _failSlot(slot, _protocolException);
      return;
    }
    final request = _active;
    if (request == null || request.id != id) {
      // Late frames from a cancelled request are ignored.
      return;
    }
    if (request.kind == _RequestKind.chat) {
      if (type == 'chunk' || type == 'end') {
        if (request.pendingAck != null) {
          _failSlot(slot, _protocolException);
          return;
        }
        if (type == 'chunk') {
          _onChunk(slot, request, frame);
        } else {
          _finishRequest(request);
        }
        return;
      }
      switch (type) {
        case 'error':
          _finishRequest(request, error: _requestError(frame));
        default:
          _failSlot(slot, _protocolException);
      }
    } else {
      switch (type) {
        case 'result':
          _finishRequest(request, result: frame['value']);
        case 'error':
          _finishRequest(request, error: _requestError(frame));
        default:
          _failSlot(slot, _protocolException);
      }
    }
  }

  void _handleHandshake(
    _HostProcess slot,
    Map<String, Object?> frame,
    String type,
  ) {
    if (slot.handshake.isCompleted) return;
    final id = frame['id'];
    if (type == 'ready') {
      final ok =
          id == slot.helloId &&
          frame['protocol'] == modelPluginProtocol &&
          frame['protocolVersion'] == modelPluginProtocolVersion &&
          frame['site'] == site.wireName &&
          frame['package'] == modelPluginPackageName &&
          frame['packageVersion'] == packageVersion;
      if (ok) {
        slot.ready = true;
        slot.handshake.complete();
        return;
      }
      _rejectHandshake(slot, null);
      return;
    }
    if (type == 'error') {
      final code = frame['code'];
      _rejectHandshake(slot, code is String ? code : null);
      return;
    }
    slot.handshake.completeError(_protocolException);
  }

  void _rejectHandshake(_HostProcess slot, String? code) {
    if (slot.handshake.isCompleted) return;
    final safeCode = _handshakeCodes.contains(code) ? code : null;
    slot.handshake.completeError(
      ModelPluginException(
        ModelPluginFailure.handshakeFailed,
        'The plugin host handshake was rejected.',
        code: safeCode,
      ),
    );
  }

  static bool _isNetFrame(String type) =>
      type == 'net' || type.startsWith('net-');

  void _handleNetFrame(
    _HostProcess slot,
    Map<String, Object?> frame,
    String type,
  ) {
    final gate = network;
    final request = _active;
    if (gate == null ||
        request == null ||
        request.terminal ||
        request.grant == null ||
        frame['id'] != request.id) {
      _failSlot(slot, _protocolException);
      return;
    }
    final seq = frame['seq'];
    if (seq is! int || seq <= 0) {
      _failSlot(slot, _protocolException);
      return;
    }
    switch (type) {
      case 'net':
        _onNet(slot, request, frame, gate, seq);
      case 'net-ack':
        final n = frame['n'];
        if (n is! int || n <= 0) {
          _failSlot(slot, _protocolException);
          return;
        }
        final relay = request.netRelays[seq];
        if (relay == null) return;
        final ack = relay.acks.remove(n);
        if (ack == null || ack.isCompleted) {
          _failSlot(slot, _protocolException);
          return;
        }
        ack.complete();
      case 'net-cancel':
        final relay = request.netRelays[seq];
        if (relay != null) _cancelRelay(slot, request, relay);
      default:
        _failSlot(slot, _protocolException);
    }
  }

  void _onNet(
    _HostProcess slot,
    _HostRequest request,
    Map<String, Object?> frame,
    PluginNetworkGate gate,
    int seq,
  ) {
    final grant = request.grant!;
    final method = frame['method'];
    final url = frame['url'];
    final rawHeaders = frame['headers'];
    if (request.netRelays.containsKey(seq) ||
        method is! String ||
        url is! String ||
        rawHeaders is! List) {
      _failSlot(slot, _protocolException);
      return;
    }
    final headers = <(String, String)>[];
    for (final entry in rawHeaders) {
      if (entry is! List ||
          entry.length != 2 ||
          entry[0] is! String ||
          entry[1] is! String) {
        _failSlot(slot, _protocolException);
        return;
      }
      headers.add((entry[0] as String, entry[1] as String));
    }
    List<int>? body;
    final rawBody = frame['body'];
    if (rawBody != null) {
      if (rawBody is! String) {
        _failSlot(slot, _protocolException);
        return;
      }
      try {
        body = base64.decode(rawBody);
      } on FormatException {
        _failSlot(slot, _protocolException);
        return;
      }
    }
    final relay = _NetRelay(seq);
    request.netRelays[seq] = relay;
    unawaited(
      _performNet(
        slot,
        request,
        relay,
        PluginNetworkRequest(
          method: method,
          url: url,
          headers: headers,
          body: body,
        ),
        gate,
        grant,
      ),
    );
  }

  Future<void> _performNet(
    _HostProcess slot,
    _HostRequest request,
    _NetRelay relay,
    PluginNetworkRequest netRequest,
    PluginNetworkGate gate,
    PluginNetworkGrant grant,
  ) async {
    const cancelled = ModelPluginException(
      ModelPluginFailure.cancelled,
      'Plugin network request was cancelled.',
    );
    try {
      await gate.perform(
        grant,
        netRequest,
        cancelled: relay.abort.future,
        onHead: (head) async {
          if (relay.aborted || request.terminal) throw cancelled;
          await _sendTo(slot, {
            'type': 'net-head',
            'id': request.id,
            'seq': relay.seq,
            'status': head.statusCode,
            if (head.contentType != null) 'contentType': head.contentType,
          });
        },
        onChunk: (index, chunk) async {
          if (relay.aborted || request.terminal) throw cancelled;
          final ack = Completer<void>();
          relay.acks[index] = ack;
          try {
            await _sendTo(slot, {
              'type': 'net-chunk',
              'id': request.id,
              'seq': relay.seq,
              'n': index,
              'data': base64Encode(chunk),
            });
            if (relay.aborted) throw cancelled;
            await Future.any<void>([ack.future, relay.abort.future]);
            if (relay.aborted) throw cancelled;
          } finally {
            if (identical(relay.acks[index], ack)) {
              relay.acks.remove(index);
            }
          }
        },
      );
      if (!relay.aborted && !request.terminal) {
        await _sendTo(slot, {
          'type': 'net-end',
          'id': request.id,
          'seq': relay.seq,
        });
      }
    } on ModelPluginException catch (error) {
      final code = switch (error.failure) {
        ModelPluginFailure.invalidConfiguration => 'not_allowed',
        ModelPluginFailure.cancelled => 'cancelled',
        ModelPluginFailure.timeout => 'timeout',
        _ => 'failed',
      };
      await _sendNetError(slot, request, relay, code);
    } on Object {
      await _sendNetError(slot, request, relay, 'failed');
    } finally {
      if (!relay.abort.isCompleted) relay.abort.complete();
      for (final ack in relay.acks.values) {
        if (!ack.isCompleted) ack.complete();
      }
      relay.acks.clear();
      if (identical(request.netRelays[relay.seq], relay)) {
        request.netRelays.remove(relay.seq);
      }
    }
  }

  Future<void> _sendNetError(
    _HostProcess slot,
    _HostRequest request,
    _NetRelay relay,
    String code,
  ) async {
    if (relay.failureSent) return;
    relay.failureSent = true;
    await _sendTo(slot, {
      'type': 'net-error',
      'id': request.id,
      'seq': relay.seq,
      'code': code,
    }, ignoreErrors: true);
  }

  void _cancelRelay(
    _HostProcess slot,
    _HostRequest request,
    _NetRelay relay, {
    String code = 'cancelled',
  }) {
    if (!relay.abort.isCompleted) relay.abort.complete();
    _ignoreFuture(_sendNetError(slot, request, relay, code));
  }

  void _cancelNets(_HostRequest request, {String code = 'cancelled'}) {
    if (request.netRelays.isEmpty) return;
    final relays = request.netRelays.values.toList();
    request.netRelays.clear();
    final slot = _slot;
    for (final relay in relays) {
      if (!relay.abort.isCompleted) relay.abort.complete();
      if (slot != null) {
        _ignoreFuture(_sendNetError(slot, request, relay, code));
      } else {
        relay.failureSent = true;
      }
    }
  }

  void _onChunk(
    _HostProcess slot,
    _HostRequest request,
    Map<String, Object?> frame,
  ) {
    if (request.terminal) return;
    final seq = frame['seq'];
    if (seq is! int || seq != request.nextSeq) {
      _failSlot(slot, _protocolException);
      return;
    }
    final encoded = frame['b64'];
    if (encoded is! String) {
      _failSlot(slot, _protocolException);
      return;
    }
    final Uint8List bytes;
    try {
      bytes = base64.decode(encoded);
    } on FormatException {
      _failSlot(slot, _protocolException);
      return;
    }
    request.nextSeq++;
    request.controller!.add(bytes);
    request.pendingAck = seq;
    scheduleMicrotask(() => _flushAck(request));
  }

  void _flushAck(_HostRequest request) {
    final seq = request.pendingAck;
    if (seq == null || request.terminal || request.paused) return;
    request.pendingAck = null;
    final slot = _slot;
    if (slot != null) {
      _ignoreFuture(
        _sendTo(slot, {
          'type': 'ack',
          'id': request.id,
          'seq': seq,
        }, ignoreErrors: true),
      );
    }
  }

  ModelPluginException _requestError(Map<String, Object?> frame) {
    final raw = frame['code'];
    final code = raw is String && _wireCodes.contains(raw) ? raw : 'error';
    final message = switch (code) {
      'not_logged_in' => 'The plugin account is not signed in.',
      'invalid_request' => 'The plugin rejected the request.',
      'rate_limited' => 'The plugin service is rate limiting requests.',
      'unsupported' => 'The plugin does not support this operation.',
      'busy' => 'The plugin host is busy.',
      'cancelled' => 'The plugin request was cancelled.',
      'too_large' => 'The plugin response is too large.',
      _ => 'The plugin request failed.',
    };
    return ModelPluginException(
      ModelPluginFailure.requestFailed,
      message,
      code: code,
    );
  }

  void _finishRequest(
    _HostRequest request, {
    Object? result,
    ModelPluginException? error,
    bool scheduleNext = true,
  }) {
    if (request.terminal) return;
    request.terminal = true;
    request.pendingAck = null;
    final wasActive = identical(_active, request);
    if (wasActive) {
      _active = null;
      _requestTimer?.cancel();
      _requestTimer = null;
    } else {
      _queue.remove(request);
    }
    _cancelNets(request);
    if (request.kind == _RequestKind.chat) {
      final controller = request.controller!;
      if (!controller.isClosed) {
        if (error != null) controller.addError(error);
        _ignoreFuture(controller.close());
      }
    } else {
      final completer = request.result!;
      if (!completer.isCompleted) {
        if (error != null) {
          completer.completeError(error);
        } else {
          completer.complete(result);
        }
      }
    }
    if (wasActive && scheduleNext && !_closed) {
      if (_queue.isNotEmpty) {
        _schedulePump();
      } else {
        _scheduleIdle();
      }
    }
  }

  void _failRequests(ModelPluginException error) {
    _requestTimer?.cancel();
    _requestTimer = null;
    final requests = <_HostRequest>[?_active, ..._queue];
    _queue.clear();
    for (final request in requests) {
      _finishRequest(request, error: error, scheduleNext: false);
    }
  }

  void _sendCancel(_HostProcess slot, _HostRequest request) {
    _ignoreFuture(
      _sendTo(slot, {'type': 'cancel', 'id': request.id}, ignoreErrors: true),
    );
  }

  void _cancelRequest(_HostRequest request) {
    if (request.terminal) return;
    final wasActive = identical(_active, request);
    final slot = _slot;
    final sendCancel = wasActive && request.sent && slot != null && slot.ready;
    _finishRequest(request);
    if (sendCancel) _sendCancel(slot, request);
  }

  void _onRequestTimeout(_HostProcess slot, _HostRequest request) {
    if (request.terminal || !identical(_slot, slot)) return;
    if (request.sent && slot.ready) _sendCancel(slot, request);
    _failSlot(slot, _timeoutException);
  }

  void _failSlot(_HostProcess slot, ModelPluginException error) {
    final current = identical(_slot, slot);
    if (current) {
      _detachSlot(slot);
      if (!slot.handshake.isCompleted) {
        slot.handshake.completeError(error);
      }
      _failRequests(error);
    }
    _ignoreFuture(_stopSlot(slot, graceful: false));
  }

  void _scheduleIdle() {
    _cancelIdleTimer();
    final slot = _slot;
    if (_closed || slot == null || !slot.ready) return;
    if (_active != null || _queue.isNotEmpty) return;
    _idleTimer = Timer(idleTimeout, _onIdle);
  }

  void _cancelIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  void _onIdle() {
    _idleTimer = null;
    if (_closed || _active != null || _queue.isNotEmpty) return;
    final slot = _slot;
    if (slot == null || !slot.ready) return;
    _detachSlot(slot);
    _ignoreFuture(_stopSlot(slot, graceful: true));
  }
}

enum _RequestKind { chat, models }

class _HostProcess {
  _HostProcess({
    required this.process,
    required this.workDirectory,
    required this.helloId,
  });

  final ModelPluginProcess process;
  final Directory workDirectory;
  final String helloId;
  final List<int> line = <int>[];
  final Completer<void> handshake = Completer<void>();
  StreamSubscription<List<int>>? stdoutSub;
  StreamSubscription<List<int>>? stderrSub;
  Future<void>? stopFuture;
  bool ready = false;
}

class _HostRequest {
  _HostRequest.chat({
    required this.id,
    required this.body,
    required this.controller,
    required this.grant,
  }) : kind = _RequestKind.chat,
       result = null;

  _HostRequest.models({
    required this.id,
    required Completer<Object?> this.result,
    required this.grant,
  }) : kind = _RequestKind.models,
       body = null,
       controller = null;

  final String id;
  final _RequestKind kind;
  final Map<String, Object?>? body;
  final StreamController<List<int>>? controller;
  final Completer<Object?>? result;
  final PluginNetworkGrant? grant;
  final Map<int, _NetRelay> netRelays = <int, _NetRelay>{};
  bool terminal = false;
  bool sent = false;
  bool paused = false;
  int nextSeq = 1;
  int? pendingAck;
}

class _NetRelay {
  _NetRelay(this.seq);

  final int seq;
  final Completer<void> abort = Completer<void>();
  final Map<int, Completer<void>> acks = <int, Completer<void>>{};
  bool failureSent = false;

  bool get aborted => abort.isCompleted;
}
