import 'package:flutter/foundation.dart';

import 'orchestrator_board.dart';

/// What the Orchestrator panel and the running bar show and do: the board of
/// a conversation here ([OrchestratorRuntime]), or the copy of one on a
/// linked computer.
abstract interface class OrchestratorBoardView implements Listenable {
  OrchestratorSnapshot get snapshot;

  /// Tells one board from another.
  String get boardKey;

  /// See `OrchestratorRuntime.structureRevision`.
  int get structureRevision;

  /// Whether the conversation is in Orchestrator Mode.
  bool get isEnabled;

  bool get isCoordinatorWorking;

  /// The coordinator's agent, model and effort, where they are known.
  ({String agentId, String modelId, String effort})? get coordinatorDefaults;

  Future<Object?> pauseMember(String name);
  Future<Object?> resumeMember(String name);
  Future<Object?> pauseWorkers();
  Future<Object?> resumeWorkers();
}
