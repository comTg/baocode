import 'dart:async';
import 'dart:io';

/// The JSONL protocol version the bundled host and this client speak.
const modelPluginProtocol = 'baocode-model-plugin';
const modelPluginProtocolVersion = 1;

/// The only plugin package and entry point approved for the host.
const modelPluginPackageName = '@magpie-community/opencode-qoder-auth';
const modelPluginEntry = 'opencode.mjs';

/// Frame limit used unless the caller asks for a different one.
const modelPluginDefaultMaxFrameBytes = 1024 * 1024;

/// Upper bound the host accepts for a negotiated frame limit.
const modelPluginAbsoluteMaxFrameBytes = 4 * 1024 * 1024;

const modelPluginDefaultHandshakeTimeout = Duration(seconds: 5);
const modelPluginDefaultRequestTimeout = Duration(seconds: 120);
const modelPluginDefaultIdleTimeout = Duration(seconds: 60);
const modelPluginDefaultCloseGrace = Duration(seconds: 1);

enum ModelPluginSite {
  qoder('qoder'),
  qoderCn('qoder-cn');

  const ModelPluginSite(this.wireName);

  final String wireName;
}

enum ModelPluginFailure {
  isolationUnavailable,
  invalidConfiguration,
  busy,
  cancelled,
  closed,
  handshakeFailed,
  timeout,
  processExited,
  frameTooLarge,
  protocolFailed,
  requestFailed,
}

/// A sanitized host failure. [message] never contains plugin output, stack
/// traces, stderr or request content.
class ModelPluginException implements Exception {
  const ModelPluginException(this.failure, this.message, {this.code});

  final ModelPluginFailure failure;
  final String message;
  final String? code;

  @override
  String toString() => message;
}

/// Everything the isolation launcher needs to create the child process. The
/// argument list is fixed by the host and cannot be supplied from chat messages
/// or configuration.
class ModelPluginProcessSpec {
  ModelPluginProcessSpec({
    required this.nodeExecutable,
    required this.hostScriptPath,
    required this.packageDirectory,
    required this.packageVersion,
    required this.site,
    required this.workingDirectory,
    required Map<String, String> environment,
    required this.maxFrameBytes,
    required List<String> arguments,
  }) : environment = Map.unmodifiable(environment),
       arguments = List.unmodifiable(arguments);

  final String nodeExecutable;
  final String hostScriptPath;
  final String packageDirectory;
  final String packageVersion;
  final ModelPluginSite site;

  /// An empty, private directory created for this process.
  final String workingDirectory;

  /// A minimal environment with parent variables such as `NODE_OPTIONS`
  /// removed.
  final Map<String, String> environment;

  final int maxFrameBytes;

  /// Arguments for [nodeExecutable], already including the fixed host script
  /// and reviewed package arguments.
  final List<String> arguments;
}

/// Creates the plugin host process. Production callers must pass an
/// implementation that applies an OS sandbox; without one the host refuses to
/// start and never falls back to a bare process.
abstract interface class ModelPluginLauncher {
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec);
}

/// The child process surface the host uses. Implementations wrap an OS process
/// created by an isolation launcher.
abstract interface class ModelPluginProcess {
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  Future<void> write(List<int> bytes);
  Future<void> closeInput();
  Future<int> get exitCode;

  /// Terminates the child process immediately.
  void kill();

  /// Wraps a child process that an isolation launcher has already created.
  /// This never starts a process itself.
  static ModelPluginProcess fromProcess(Process process) =>
      _ProcessModelPluginProcess(process);
}

class _ProcessModelPluginProcess implements ModelPluginProcess {
  _ProcessModelPluginProcess(this._process);

  final Process _process;
  Future<void> _tail = Future<void>.value();

  // IOSink allows only one pending add/flush/close operation at a time.
  Future<void> _serialize(Future<void> Function() action) {
    final operation = _tail.then((_) => action());
    _tail = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  @override
  Stream<List<int>> get stdout => _process.stdout;

  @override
  Stream<List<int>> get stderr => _process.stderr;

  @override
  Future<void> write(List<int> bytes) => _serialize(() async {
    _process.stdin.add(bytes);
    await _process.stdin.flush();
  });

  @override
  Future<void> closeInput() => _serialize(() async {
    try {
      await _process.stdin.close();
    } on Object {
      // Already closed.
    }
  });

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  void kill() {
    try {
      _process.kill();
    } on Object {
      // Already gone.
    }
  }
}
