import '../orchestrator/orchestrator_board.dart';

/// An orchestrator board as JSON, between linked computers. Reading it takes
/// what it can: the other end may be another version.
abstract final class OrchestratorBoardCodec {
  /// The most of a post's text sent, in characters.
  static const maxText = 32 * 1024;

  /// The most of a member's brief sent: its panel does not show it.
  static const maxBrief = 2000;

  /// [snapshot] but for its posts (see [message]). [sessionOf] names a
  /// member's conversation as the other end knows it.
  static Map<String, Object?> snapshot(
    OrchestratorSnapshot snapshot, {
    String Function(String sessionId)? sessionOf,
  }) => {
    'title': snapshot.title,
    'head': snapshot.head,
    if (snapshot.closed) 'closed': true,
    if (snapshot.coordinatorPaused) 'coordinatorPaused': true,
    'members': [
      for (final m in snapshot.members) member(m, sessionOf: sessionOf),
    ],
    'edges': [
      for (final edge in snapshot.edges)
        {
          'from': edge.from,
          'to': edge.to,
          'direct': edge.directCount,
          'viaAll': edge.viaAllCount,
        },
    ],
    if (snapshot.stallAlert case final alert?)
      'stall': {
        'seq': alert.seq,
        'reason': _cut(alert.reason, maxBrief),
        'target': ?alert.targetName,
        'at': alert.createdAt.millisecondsSinceEpoch,
      },
    if (snapshot.coordinatorBlock case final block?)
      'block': {
        'kind': block.kind.name,
        'reason': _cut(block.reason, maxBrief),
        'resetsAt': ?block.resetsAt?.millisecondsSinceEpoch,
        'model': ?block.modelId,
        'at': block.detectedAt.millisecondsSinceEpoch,
      },
  };

  static Map<String, Object?> member(
    OrchestratorMemberView m, {
    String Function(String sessionId)? sessionOf,
  }) => {
    'name': m.name,
    'session': ?switch (m.sessionId) {
      final id? when id.isNotEmpty => sessionOf?.call(id) ?? id,
      final id => id,
    },
    'agent': m.agent,
    'agentLabel': m.agentLabel,
    'model': m.model,
    'effort': m.effort,
    'branch': ?m.worktreeBranch,
    'worktree': ?m.worktreePath,
    'project': ?m.projectPath,
    if (m.filesOwned.isNotEmpty) 'files': m.filesOwned,
    if (m.brief.isNotEmpty) 'brief': _cut(m.brief, maxBrief),
    'status': m.status.name,
    if (m.paused) 'paused': true,
    if (m.taskDone) 'done': true,
    if (m.merged) 'merged': true,
    if (m.adopted) 'adopted': true,
    if (m.waitingOnUser) 'waitingOnUser': true,
    'posts': m.postsCount,
    'lastPost': m.lastPostSeq,
    'lastPostAt': ?m.lastPostAt?.millisecondsSinceEpoch,
    'lastRead': m.lastReadSeq,
    'unread': m.unreadCount,
    'steps': m.stepsCount,
    'activity': _cut(m.currentActivity, maxBrief),
    if (m.failure case final failure?) 'failure': _cut(failure, maxBrief),
    if (m.failureIsQuota) 'quota': true,
    if (m.fallbackCount > 0) 'fallbacks': m.fallbackCount,
    'failedOverFrom': ?m.failedOverFrom,
  };

  static Map<String, Object?> message(OrchestratorBoardMessage m) => {
    'seq': m.seq,
    'ts': m.ts.millisecondsSinceEpoch,
    'from': m.from,
    'text': _cut(m.text, maxText),
    if (m.mentions.isNotEmpty) 'mentions': m.mentions,
    if (m.isAll) 'all': true,
    if (m.isDone) 'done': true,
    if (m.isBrief) 'brief': true,
    if (m.isClose) 'close': true,
    'targets': ?m.broadcastTargets,
  };

  static OrchestratorBoardMessage? decodeMessage(Object? json) {
    if (json is! Map) return null;
    final from = json['from'];
    final text = json['text'];
    if (from is! String || text is! String) return null;
    return OrchestratorBoardMessage(
      seq: _int(json['seq']),
      ts: _time(json['ts']),
      from: from,
      text: text,
      mentions: _strings(json['mentions']),
      isAll: json['all'] == true,
      isDone: json['done'] == true,
      isBrief: json['brief'] == true,
      isClose: json['close'] == true,
      broadcastTargets: json['targets'] is List
          ? _strings(json['targets'])
          : null,
    );
  }

  static List<OrchestratorBoardMessage> decodeMessages(Object? json) => [
    if (json is List)
      for (final entry in json) ?decodeMessage(entry),
  ];

  /// [snapshot]'s JSON, with [messages] as its posts.
  static OrchestratorSnapshot decodeSnapshot(
    Object? json, {
    List<OrchestratorBoardMessage> messages = const [],
  }) {
    if (json is! Map) return OrchestratorSnapshot(messages: messages);
    return OrchestratorSnapshot(
      title: _string(json['title']),
      head: _int(json['head']),
      closed: json['closed'] == true,
      coordinatorPaused: json['coordinatorPaused'] == true,
      members: [
        if (json['members'] case final List<Object?> members)
          for (final entry in members) ?_decodeMember(entry),
      ],
      messages: messages,
      edges: [
        if (json['edges'] case final List<Object?> edges)
          for (final entry in edges)
            if (entry case {'from': final String from, 'to': final String to})
              OrchestratorEdge(
                from: from,
                to: to,
                directCount: _int(entry['direct']),
                viaAllCount: _int(entry['viaAll']),
              ),
      ],
      stallAlert: switch (json['stall']) {
        final Map<Object?, Object?> stall => OrchestratorStallAlert(
          seq: _int(stall['seq']),
          reason: _string(stall['reason']),
          targetName: _optional(stall['target']),
          createdAt: _time(stall['at']),
        ),
        _ => null,
      },
      coordinatorBlock: _decodeBlock(json['block']),
    );
  }

  static OrchestratorMemberView? _decodeMember(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    if (name is! String || name.isEmpty) return null;
    final agent = _string(json['agent']);
    return OrchestratorMemberView(
      name: name,
      sessionId: _optional(json['session']),
      agent: agent,
      agentLabel: switch (json['agentLabel']) {
        final String label => label,
        _ => defaultOrchestratorAgentLabel(agent),
      },
      model: _string(json['model']),
      effort: _string(json['effort']),
      worktreeBranch: _optional(json['branch']),
      worktreePath: _optional(json['worktree']),
      projectPath: _optional(json['project']),
      filesOwned: _strings(json['files']),
      brief: _string(json['brief']),
      // A status of a later version: neither at work nor ended.
      status:
          OrchestratorLiveStatus.values.asNameMap()[json['status']] ??
          OrchestratorLiveStatus.stopped,
      paused: json['paused'] == true,
      taskDone: json['done'] == true,
      merged: json['merged'] == true,
      adopted: json['adopted'] == true,
      waitingOnUser: json['waitingOnUser'] == true,
      postsCount: _int(json['posts']),
      lastPostSeq: _int(json['lastPost']),
      lastPostAt: json['lastPostAt'] is num ? _time(json['lastPostAt']) : null,
      lastReadSeq: _int(json['lastRead']),
      unreadCount: _int(json['unread']),
      stepsCount: _int(json['steps']),
      currentActivity: _string(json['activity']),
      failure: _optional(json['failure']),
      failureIsQuota: json['quota'] == true,
      fallbackCount: _int(json['fallbacks']),
      failedOverFrom: _optional(json['failedOverFrom']),
    );
  }

  static OrchestratorCoordinatorBlock? _decodeBlock(Object? json) {
    if (json is! Map) return null;
    final kind = OrchestratorCoordinatorBlockKind.values
        .asNameMap()[json['kind']];
    if (kind == null) return null;
    return OrchestratorCoordinatorBlock(
      kind: kind,
      reason: _string(json['reason']),
      resetsAt: json['resetsAt'] is num ? _time(json['resetsAt']) : null,
      modelId: _optional(json['model']),
      detectedAt: _time(json['at']),
    );
  }

  static String _cut(String text, int most) {
    if (text.length <= most) return text;
    var end = most;
    // Not between the halves of a character.
    if (text.codeUnitAt(end - 1) & 0xfc00 == 0xd800) end--;
    return '${text.substring(0, end)}…';
  }

  static String _string(Object? value) => value is String ? value : '';
  static String? _optional(Object? value) => value is String ? value : null;
  static int _int(Object? value) => value is num ? value.toInt() : 0;
  static DateTime _time(Object? value) => DateTime.fromMillisecondsSinceEpoch(
    // Within what DateTime takes.
    _int(value).clamp(-8640000000000000, 8640000000000000),
    isUtc: true,
  );
  static List<String> _strings(Object? value) => [
    if (value is List) ...value.whereType<String>(),
  ];
}
