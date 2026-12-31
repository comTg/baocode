import 'package:flutter/foundation.dart';

import '../l10n/app_localizations.dart';
import 'chat_models.dart';
import 'chat_session.dart';
import 'composer/composer_draft.dart';
import 'review/change_review.dart' show RewindFile;

/// A conversation as a history view shows it: its items, and what can be
/// done to them. A session's own, or a subagent's within it.
abstract interface class ChatFeed implements Listenable {
  int get itemCount;
  ChatItem itemAt(int index);

  /// Whether it is still being written.
  bool get isStreaming;

  /// Whether what is being written the agent took up on its own (a
  /// background task's report, a scheduled prompt), not sent by the user.
  bool get isUnprompted;

  bool get canEditMessages;

  /// The sent message being edited, if any, and what is typed in its place.
  ({int index, ComposerDraft draft})? get editing;
  set editing(({int index, ComposerDraft draft})? value);

  /// [from], where the user wrote it ([ChatSession.send]).
  void editMessage(int index, ComposerMessage message, {UserPlace? from});

  /// Moves what the item at [index] runs to the background; null when it
  /// cannot be.
  VoidCallback? moveToBackgroundAt(int index);

  /// Stops the subagent at [index]; null when it cannot be.
  VoidCallback? stopAt(int index);
}

/// A feed whose sent messages are edited, its files going back as a
/// session's do, though it is not one: a linked desktop's conversation.
abstract interface class RewindsFiles implements ChatFeed {
  /// What going back to the message at [index] would put back of the files
  /// (see [ChatSession.rewindPlanAt]).
  Future<List<RewindFile>> rewindPlanAt(int index);

  @override
  void editMessage(
    int index,
    ComposerMessage message, {
    UserPlace? from,
    bool revertFiles = false,
  });
}

/// A feed whose last turn is run again and whose conversation is taken back
/// to before a message: a session's, and a linked desktop's.
abstract interface class RevisesHistory implements ChatFeed {
  /// Whether it can be taken back to a message now.
  bool get canRewind;

  /// Whether its last turn can be run again now, where it was stopped or
  /// ended on an error.
  bool get canRetry;

  /// Whether its last turn was stopped or failed.
  bool get lastTurnInterrupted;

  /// What going back to the message at [index] would put back of the files
  /// (see [ChatSession.rewindPlanAt]).
  Future<List<RewindFile>> rewindPlanAt(int index);

  /// The message at [index], to be found again once asked about (a dialog,
  /// the conversation going on meanwhile): where it is then, or null once it
  /// is gone or changed.
  int? Function() messageAt(int index);

  /// Runs the turn begun by [message], at [index], again, as it was sent.
  void retryTurn(
    int index,
    UserMessageItem message, {
    required bool revertFiles,
  });

  /// Drops the message at [index] and all after it, sending nothing. The
  /// message, for [putBack]; null when it did not go back. Throws a
  /// [RewindFailure] where more is known of why.
  Future<ComposerMessage?> rewindToMessage(
    int index, {
    bool rewindFiles = false,
  });

  /// Puts [message], taken back, in the composer of the conversation.
  void putBack(ComposerMessage message);
}

/// Why a message was not taken back, or may have been all the same, in
/// [tell]'s words.
class RewindFailure implements Exception {
  const RewindFailure(this.tell);

  final String Function(AppLocalizations) tell;
}

/// A feed that reads its earlier turns a page at a time, put before the
/// others, and can only search what it has read: a linked desktop's.
abstract interface class ReadsEarlier implements ChatFeed {
  /// How many items were put before the others so far.
  int get prependedCount;

  /// Whether there are turns before its first item to read now.
  bool get hasEarlierToRead;

  /// Reads a page of them; false when nothing came.
  Future<bool> readEarlier();
}

/// A conversation that is no [ChatSession] whose plan, put to the user, is
/// started from its card: a linked desktop's (see [ChatSession.startPlan]).
abstract interface class StartsPlan implements Listenable {
  /// The plan waiting to be started, if any.
  PlanItem? get awaitingPlan;

  /// Whether [awaitingPlan] can be started now.
  bool get canStartPlan;

  /// Starts it, [text] said to the agent to say so.
  void startPlan(String text);
}

/// The conversation of a subagent in [session], found by [path]: the ids of
/// the subagents leading to it, outermost first. What it was asked comes
/// first, as a message to it; its report last, as its answer. While it
/// works, a status row ends it, as a session's own does.
///
/// Read only: messages go to the session's own agent, not to a subagent.
class SubagentFeed extends ChangeNotifier implements ChatFeed {
  SubagentFeed(this.session, this.path) : assert(path.isNotEmpty) {
    session.addListener(_changed);
    _resolve();
  }

  /// The conversation it is in: a session's, or a linked desktop's.
  final ChatFeed session;
  final List<String> path;

  /// The subagent, as last reported; null once it is gone (e.g. its turn
  /// was rewound).
  AgentItem? get agent => _agent;
  AgentItem? _agent;

  List<ChatItem> _items = const [];

  /// Where the outermost subagent was last found, to look there first.
  int _lastIndex = 0;

  void _changed() {
    final before = _agent;
    _resolve();
    if (!identical(before, _agent)) notifyListeners();
  }

  void _resolve() {
    var agent = _find(path.first);
    for (final id in path.skip(1)) {
      agent = agent?.children
          .whereType<AgentItem>()
          .where((child) => child.id == id)
          .firstOrNull;
    }
    if (identical(agent, _agent)) return;
    _agent = agent;
    _items = agent == null
        ? const []
        : [
            if (agent.prompt case final prompt? when prompt.isNotEmpty)
              UserMessageItem(
                text: prompt,
                sentAt: agent.startedAt,
                worked: agent.status == CommandStatus.succeeded
                    ? agent.duration
                    : null,
                finishedAt:
                    agent.status == CommandStatus.succeeded &&
                        agent.startedAt != null &&
                        agent.duration != null
                    ? agent.startedAt!.add(agent.duration!)
                    : null,
              ),
            ...agent.children,
            if (agent.result case final result? when result.isNotEmpty)
              AssistantTextItem(
                result,
                at: agent.startedAt != null && agent.duration != null
                    ? agent.startedAt!.add(agent.duration!)
                    : null,
              ),
            if (agent.status == CommandStatus.running)
              const LiveStatusItem('Planning next move', whimsical: true),
          ];
  }

  AgentItem? _find(String id) {
    final count = session.itemCount;
    bool matches(int index) => switch (session.itemAt(index)) {
      AgentItem(id: final found) => found == id,
      _ => false,
    };
    if (_lastIndex < count && matches(_lastIndex)) {
      return session.itemAt(_lastIndex) as AgentItem;
    }
    for (var index = count - 1; index >= 0; index--) {
      if (matches(index)) {
        _lastIndex = index;
        return session.itemAt(index) as AgentItem;
      }
    }
    return null;
  }

  @override
  int get itemCount => _items.length;

  @override
  ChatItem itemAt(int index) => _items[index];

  @override
  bool get isStreaming => _agent?.status == CommandStatus.running;

  @override
  bool get isUnprompted => false;

  @override
  bool get canEditMessages => false;

  @override
  ({int index, ComposerDraft draft})? get editing => null;

  @override
  set editing(({int index, ComposerDraft draft})? value) {}

  @override
  void editMessage(int index, ComposerMessage message, {UserPlace? from}) {}

  @override
  VoidCallback? moveToBackgroundAt(int index) =>
      switch ((session, _items[index])) {
        (final ChatSession local, AgentItem(:final id)) =>
          local.moveToBackgroundOf(id),
        _ => null,
      };

  @override
  VoidCallback? stopAt(int index) => switch ((session, _items[index])) {
    (final ChatSession local, AgentItem(:final id)) => local.stopOf(id),
    _ => null,
  };

  @override
  void dispose() {
    session.removeListener(_changed);
    super.dispose();
  }
}
