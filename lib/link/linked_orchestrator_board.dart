import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/foundation.dart';

import '../orchestrator/orchestrator_runtime.dart';
import 'orchestrator_board_codec.dart';

/// The copy of a linked conversation's orchestrator board, kept as its host
/// tells it ([LinkMethods.watchBoard]); what it asks of it is done there.
class LinkedOrchestratorBoard extends ChangeNotifier
    implements OrchestratorBoardView {
  LinkedOrchestratorBoard(this.session);

  final String session;

  /// The connection it is watched over, and the one asked to and not yet
  /// answered.
  LinkPeer? _peer;
  LinkPeer? _asking;
  bool _disposed = false;

  /// What came while it was asked for: the rest of a long board may be told
  /// before its first part, the answer, is taken here.
  final List<Map<String, Object?>> _early = [];

  String? _epoch;
  int _revision = 0;

  /// The posts where the host has them, one that could not be read a null,
  /// and those that could.
  final List<OrchestratorBoardMessage?> _wire = [];
  List<OrchestratorBoardMessage> _posts = const [];
  int? _hostStructure;

  OrchestratorSnapshot _snapshot = OrchestratorSnapshot.empty;
  int _structureRevision = 0;
  bool _enabled = false;
  bool _working = false;
  ({String agentId, String modelId, String effort})? _coordinator;

  @override
  OrchestratorSnapshot get snapshot => _snapshot;

  @override
  String get boardKey => session;

  @override
  int get structureRevision => _structureRevision;

  @override
  bool get isEnabled => _enabled;

  @override
  bool get isCoordinatorWorking => _working;

  @override
  ({String agentId, String modelId, String effort})? get coordinatorDefaults =>
      _coordinator;

  /// Watched over [peer] while [wanted]: asked for again of a connection
  /// made anew.
  void sync(LinkPeer peer, {required bool wanted}) {
    if (_disposed) return;
    if (!wanted) {
      final watched = _peer;
      if (watched == null) return;
      _peer = null;
      unawaited(
        watched
            .call(LinkMethods.unwatchBoard, {'session': session})
            .then<void>((_) {}, onError: (Object _) {}),
      );
      _clear();
    } else if (!identical(peer, _peer)) {
      _peer = peer;
      unawaited(_watch(peer));
    }
  }

  /// An update of it ([LinkEvents.board]) that came over [peer].
  void receive(LinkPeer peer, Map<String, Object?> board) {
    if (_disposed || !identical(peer, _peer)) return;
    if (identical(peer, _asking)) {
      _early.add(board);
      return;
    }
    // One missed: all of it again.
    if (!_apply(board, whole: false)) unawaited(_watch(peer));
  }

  Future<void> _watch(LinkPeer peer) async {
    _asking = peer;
    _early.clear();
    var again = false;
    try {
      final reply = await peer.call(LinkMethods.watchBoard, {
        'session': session,
      });
      if (_disposed || !identical(peer, _peer)) return;
      if (reply case {'board': final Map<String, Object?> board}) {
        _apply(board, whole: true);
        for (final next in _early) {
          // Those of the watch before this one are in the answer.
          if (next['epoch'] != _epoch) continue;
          if (!_apply(next, whole: false)) {
            again = true;
            break;
          }
        }
      }
    } on Object {
      // Kept as it was; asked for again over the next connection.
    } finally {
      if (identical(peer, _asking)) {
        _asking = null;
        _early.clear();
      }
    }
    if (again && !_disposed && identical(peer, _peer)) unawaited(_watch(peer));
  }

  /// Takes [board] ([whole]: an answer to the asking); false when it does
  /// not follow what is here.
  bool _apply(Map<String, Object?> board, {required bool whole}) {
    final epoch = board['epoch'];
    final revision = board['revision'];
    final start = board['start'];
    if (epoch is! String || revision is! int || start is! int) return false;
    if (!whole && (epoch != _epoch || revision != _revision + 1)) return false;
    if (start < 0 || start > (whole ? 0 : _wire.length)) return false;
    _epoch = epoch;
    _revision = revision;
    final added = switch (board['messages']) {
      final List<Object?> list => [
        for (final entry in list) OrchestratorBoardCodec.decodeMessage(entry),
      ],
      _ => const <OrchestratorBoardMessage?>[],
    };
    if (start < _wire.length || added.isNotEmpty) {
      _wire.replaceRange(start, _wire.length, added);
      _posts = List.unmodifiable(_wire.nonNulls);
    }
    final structure = board['structure'];
    if (whole || structure != _hostStructure) {
      _hostStructure = structure is int ? structure : null;
      _structureRevision++;
    }
    _enabled = board['enabled'] == true;
    _working = board['working'] == true;
    _coordinator = switch (board['coordinator']) {
      {
        'agent': final String agent,
        'model': final String model,
        'effort': final String effort,
      } =>
        (agentId: agent, modelId: model, effort: effort),
      _ => null,
    };
    _snapshot = OrchestratorBoardCodec.decodeSnapshot(
      board['snapshot'],
      messages: _posts,
    );
    notifyListeners();
    return true;
  }

  void _clear() {
    _epoch = null;
    _wire.clear();
    _posts = const [];
    _snapshot = OrchestratorSnapshot.empty;
    _enabled = false;
    _working = false;
    _coordinator = null;
    _structureRevision++;
    notifyListeners();
  }

  @override
  Future<void> pauseMember(String name) => _control('pause', name);

  @override
  Future<void> resumeMember(String name) => _control('resume', name);

  @override
  Future<void> pauseWorkers() => _control('pause', null);

  @override
  Future<void> resumeWorkers() => _control('resume', null);

  Future<void> _control(String action, String? member) async {
    final peer = _peer;
    if (peer == null) throw const LinkClosedException('Not connected');
    try {
      await peer.call(LinkMethods.boardControl, {
        'session': session,
        'action': action,
        'member': ?member,
      });
    } on LinkRemoteException catch (error) {
      // Said as this computer's board says what it cannot do.
      throw OrchestratorGateException(code: error.code, message: error.message);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
