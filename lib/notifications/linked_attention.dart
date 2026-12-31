import 'package:bao_link/bao_link.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../link/desktop_link.dart';
import '../workspace/workspace.dart' show ThreadStatus;
import 'attention_settings.dart';

/// A conversation of a linked computer's.
typedef LinkedConversation = ({String host, String session});

/// Something to tell the user of one, [id] the notification's.
typedef LinkedNews = ({
  String id,
  LinkedConversation conversation,
  String title,
  AttentionEvent event,
  String? detail,
  bool plan,
});

/// What the linked computers' conversations add to the icon's count and the
/// tray, and what happened in them since the last look.
typedef LinkedLook = ({
  int badge,
  int running,
  List<({String id, String title})> waiting,
  List<LinkedNews> news,
});

/// The conversations of the computers linked to, told of as this computer's
/// are (see [AttentionService]), from what their hosts list of them: of
/// those [DesktopLink] keeps connected, none dialled for this.
class LinkedAttention {
  LinkedAttention(this.link);

  final DesktopLink link;

  /// What each conversation was at the last look, by connected computer. One
  /// not heard from is forgotten: what it says next is where things stand,
  /// not news.
  final Map<String, Map<String, ThreadStatus>> _statuses = {};

  /// The ids the notifications go by, and back.
  final Map<LinkedConversation, String> _ids = {};
  final Map<String, LinkedConversation> _conversations = {};

  List<LinkState?> _looked = const [];

  List<LinkState?> get _states => [
    for (final host in link.hosts) link.stateOf(host.id),
  ];

  /// Whether a computer's list changed since the last [look]: its link tells
  /// of far more (a conversation streaming).
  bool get changed => !listEquals(_states, _looked);

  /// The conversation a notification's [id] is of, if it is of one.
  LinkedConversation? conversationOf(String id) => _conversations[id];

  LinkedLook look() {
    var badge = 0;
    var running = 0;
    final waiting = <({String id, String title})>[];
    final news = <LinkedNews>[];
    final heard = <String>{};
    final states = _looked = _states;
    for (final (index, host) in link.hosts.indexed) {
      final state = states[index];
      if (state == null) continue;
      heard.add(host.id);
      final before = _statuses[host.id];
      final now = _statuses[host.id] = {};
      for (final summary in state.sessions) {
        final status = now[summary.id] = _statusOf(summary);
        final conversation = (host: host.id, session: summary.id);
        final title = summary.title.isEmpty
            ? host.name
            : '${summary.title} · ${host.name}';
        switch (status) {
          case ThreadStatus.needsInput:
            badge++;
            waiting.add((id: _idOf(conversation), title: title));
          case ThreadStatus.unread:
            badge++;
          case ThreadStatus.running:
            running++;
          case ThreadStatus.idle:
        }
        if (before == null) continue;
        final was = before[summary.id];
        final AttentionEvent event;
        if (status == ThreadStatus.needsInput && was != status) {
          event = AttentionEvent.needsInput;
        } else if (was == ThreadStatus.running &&
            (status == ThreadStatus.idle || status == ThreadStatus.unread) &&
            !summary.quiet) {
          event = AttentionEvent.finished;
        } else {
          continue;
        }
        // An empty line of a question is a plan's (see the host's bridge).
        final plan =
            event == AttentionEvent.needsInput && summary.excerpt == '';
        news.add((
          id: _idOf(conversation),
          conversation: conversation,
          title: title,
          event: event,
          detail: summary.excerpt,
          plan: plan,
        ));
      }
    }
    _statuses.removeWhere((id, _) => !heard.contains(id));
    return (badge: badge, running: running, waiting: waiting, news: news);
  }

  String _idOf(LinkedConversation conversation) =>
      _ids.putIfAbsent(conversation, () {
        // Apart from this computer's, which are numbers.
        final id = 'linked-${_ids.length}';
        _conversations[id] = conversation;
        return id;
      });

  static ThreadStatus _statusOf(SessionSummary summary) =>
      switch (summary.status) {
        LinkSessionStatus.needsInput => ThreadStatus.needsInput,
        // A line with it: its turn is over, only a command still going.
        LinkSessionStatus.running when summary.excerpt == null =>
          ThreadStatus.running,
        _ => summary.unread ? ThreadStatus.unread : ThreadStatus.idle,
      };
}
