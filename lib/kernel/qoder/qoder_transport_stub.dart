import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart';
import 'qoder_edition.dart';
import 'qoder_usage_daemon.dart' show QoderAccountData;

const _unavailable = ClaudeUnavailable('Qoder requires a local desktop CLI.');

Future<ClaudeCodeTransport> startQoder(
  ClaudeLaunch launch,
  QoderEdition edition,
) async => throw _unavailable;

Future<List<RemoteModel>> listQoderModels(QoderEdition edition) async =>
    throw _unavailable;

Future<QoderAccountData?> queryQoderAccount(QoderEdition edition) async => null;

Future<ClaudeTimedAnswer> timeQoderAnswer(
  QoderEdition edition,
  String system,
  String prompt, {
  required String model,
  Future<void>? cancel,
}) async => throw _unavailable;
