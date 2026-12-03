import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart';
import 'qoder_edition.dart';

const _unavailable = ClaudeUnavailable('Qoder requires a local desktop CLI.');

Future<ClaudeCodeTransport> startQoder(
  ClaudeLaunch launch,
  QoderEdition edition,
) async => throw _unavailable;

Future<List<RemoteModel>> listQoderModels(QoderEdition edition) async =>
    throw _unavailable;

Future<ClaudeTimedAnswer> timeQoderAnswer(
  QoderEdition edition,
  String system,
  String prompt, {
  required String model,
  Future<void>? cancel,
}) async => throw _unavailable;
