import 'package:flutter/foundation.dart';

import '../kernel/kernel_types.dart' show KernelTask, KernelTaskKind;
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

/// A conversation whose plan, put to the user, is started from its card
/// (see [ChatSession.startPlan]).
abstract interface class StartsPlan implements Listenable {
  /// The plan waiting to be started, if any.
  PlanItem? get awaitingPlan;

  /// Whether [awaitingPlan] can be started now.
  bool get canStartPlan;

  /// Starts it, [text] said to the agent to say so.
  void startPlan(String text);
}

/// The last reply with suggestions since the user wrote, including when the
/// agent appended a note after it.
({AssistantTextItem item, List<String> suggestions})? latestReplySuggestions(
  int count,
  ChatItem Function(int index) itemAt,
) {
  for (var i = count - 1; i >= 0; i--) {
    switch (itemAt(i)) {
      case UserMessageItem():
        return null;
      case final AssistantTextItem text:
        final suggestions = text.suggestions;
        if (suggestions.isNotEmpty) {
          return (item: text, suggestions: suggestions);
        }
      default:
    }
  }
  return null;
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

  /// The subagent [task] runs, wherever it shows: in the conversation
  /// itself or in another subagent's (one a subagent started). With the ids
  /// of those leading to it, outermost first and its own last: the path a
  /// [SubagentFeed] takes.
  ///
  /// Found by the tool call that started it; where the kernel did not say
  /// which, by its description, among those still running.
  static ({AgentItem agent, List<String> path})? agentOf(
    ChatFeed feed,
    KernelTask task,
  ) {
    final id = task.toolUseId;
    bool matches(AgentItem agent) => id != null
        ? agent.id == id
        : agent.status == CommandStatus.running &&
              agent.description == task.description;
    ({AgentItem agent, List<String> path})? within(
      AgentItem agent,
      List<String> path,
    ) {
      final own = agent.id;
      if (own == null) return null;
      final here = [...path, own];
      if (matches(agent)) return (agent: agent, path: here);
      for (final child in agent.children.reversed) {
        if (child is AgentItem) {
          if (within(child, here) case final found?) return found;
        }
      }
      return null;
    }

    if (id == null && task.kind != KernelTaskKind.agent) return null;
    for (var index = feed.itemCount - 1; index >= 0; index--) {
      if (feed.itemAt(index) case final AgentItem agent) {
        if (within(agent, const []) case final found?) return found;
      }
    }
    return null;
  }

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
