import '../../models/upstream.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_haiku.dart';

const _unavailable = ClaudeUnavailable(
  'Grok Build requires a local desktop CLI.',
);

Future<ClaudeCodeTransport> startGrok(ClaudeLaunch launch) async {
  throw _unavailable;
}

Future<List<RemoteModel>> listGrokModels() async {
  throw _unavailable;
}

Future<ClaudeTimedAnswer> timeGrokAnswer(
  String system,
  String prompt, {
  required String model,
  Future<void>? cancel,
}) async {
  throw _unavailable;
}
