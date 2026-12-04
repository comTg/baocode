import 'dart:async';

import 'package:bao_remote/acp.dart' show AcpTransport;

typedef QoderAccountData = ({Object? usage, Object? models});

/// The official Qoder SDK's stdio daemon transport, separate from ACP.
/// This use of its versioned wire is best-effort: an unsupported CLI leaves
/// the account balance unavailable. No agent session or prompt is opened.
Future<QoderAccountData?> readQoderAccountUsage(
  AcpTransport wire, {
  String? token,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final messages = StreamIterator(wire.messages);
  final elapsed = Stopwatch()..start();
  Future<Map<String, Object?>?> request(
    String operation, [
    Map<String, Object?> arguments = const {},
  ]) async {
    wire.write({
      'type': 'control_request',
      'request_id': operation,
      'request': {'type': 'daemon.$operation', ...arguments},
    });
    while (true) {
      final left = timeout - elapsed.elapsed;
      if (left <= Duration.zero) throw TimeoutException('Qoder quota query');
      if (!await messages.moveNext().timeout(left)) return null;
      final message = messages.current;
      if (message
          case {
            'type': 'control_response',
            'response': {'request_id': final String id} && final Map response,
          }
          when id == operation) {
        return switch (response) {
          {'subtype': 'success', 'response': final Map<String, Object?> body} =>
            body,
          _ => null,
        };
      }
    }
  }

  try {
    final init = await request('initialize', {
      'daemon_protocol_version': 2,
      'sdk_version': '1.0.61',
      'capabilities': ['multi_session_v2'],
      'auth': token == null || token.isEmpty
          ? {'type': 'qodercli'}
          : {'type': 'accessToken', 'accessToken': token},
    });
    if (init
        case {
          'daemon_protocol_version': 2,
          'capabilities': final List<Object?> capabilities,
        }
        when capabilities.contains('multi_session_v2') &&
            capabilities.contains('daemon_queries_v1')) {
      final usage = await request('get_usage_info');
      Map<String, Object?>? catalog;
      try {
        catalog = await request('get_models', {'fetchStrategy': 'cache'});
      } on TimeoutException {
        // The catalog is optional; don't lose a balance already received.
      }
      return (usage: usage?['usage'], models: catalog?['models']);
    }
    return null;
  } finally {
    wire.close();
    await messages.cancel();
    // Give the OS time to release handles before deleting the scratch folder.
    try {
      await wire.exited.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      // The account snapshot is independent of process shutdown.
    }
  }
}
