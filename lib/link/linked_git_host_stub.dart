import 'package:bao_link/bao_link.dart';

import '../workspace/workspace.dart';

const _unsupported = LinkRemoteException(LinkErrors.unsupported, 'Git changes');

Future<Map<String, Object?>> linkedGitStatus(
  Workspace workspace,
  AgentThread thread, {
  bool countOnly = false,
}) async => throw _unsupported;

Future<Map<String, Object?>> linkedGitDiff(
  Workspace workspace,
  AgentThread thread, {
  required String repository,
  required String path,
  required String group,
  bool Function(String path)? sensitive,
}) async => throw _unsupported;
