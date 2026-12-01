import 'package:bao_remote/acp.dart';

import '../../update/version.dart';

typedef StartCodex = Future<AcpTransport?> Function(String? cwd);

/// The Codex App Server uses the same stdio framing as ACP, with a different
/// handshake and no JSON-RPC version field on the wire.
class CodexClient {
  static const name = 'baocode';

  CodexClient(
    AcpTransport transport, {
    AcpRequestHandler? onRequest,
    void Function(String, Map<String, Object?>)? onNotification,
  }) : _connection = AcpConnection(
         transport,
         includeVersion: false,
         onRequest: onRequest ?? _unsupportedRequest,
         onNotification: onNotification ?? (_, _) {},
       );

  final AcpConnection _connection;
  Future<void>? _closing;

  Future<AcpExit> get exited => _connection.exited;

  Future<void> initialize() async {
    await request('initialize', {
      'clientInfo': {
        'name': name,
        'title': 'BaoCode',
        'version': appVersionString,
      },
    });
    _connection.notify('initialized');
  }

  Future<Map<String, Object?>> request(
    String method, [
    Map<String, Object?> params = const {},
  ]) =>
      _connection.request(method, params).timeout(const Duration(seconds: 20));

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _connection.close();
    await _connection.dispose();
    await exited;
  }

  static Future<Object?> _unsupportedRequest(
    String method,
    Map<String, Object?> params,
  ) async => throw AcpError(-32601, 'Unsupported Codex request: $method');
}
