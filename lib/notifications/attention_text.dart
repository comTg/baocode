import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../kernel/kernel_types.dart';
import '../l10n/l10n.dart';
import 'attention_settings.dart';

/// What a notification says of a conversation, this computer's or a linked
/// one's (whose host reads the lines below; see [WorkspaceBridge]).

/// What the agent waits on, in a line.
String? requestExcerpt(InteractionRequest? request) => _line(switch (request) {
  QuestionRequest(:final questions) when questions.isNotEmpty =>
    questions.first.prompt,
  InteractionRequest(:final title) => title,
  null => null,
});

/// The start of what the agent last said, if it said anything this run.
String? replyExcerpt(ChatSession session) => _line(session.lastReply);

String? _line(String? text) {
  if (text == null) return null;
  final line = oneLineExcerpt(text);
  return line.isEmpty ? null : line;
}

/// A notification's body: what happened, and [detail] after it. A [plan] put
/// to the user waits on their go-ahead, not on a request to answer: said as
/// such, not as a question.
String attentionBody(
  AttentionEvent event,
  AppLocalizations l10n, {
  String? detail,
  bool plan = false,
}) {
  final what = switch (event) {
    AttentionEvent.needsInput when plan => l10n.attentionPlanReady,
    AttentionEvent.needsInput => l10n.attentionNeedsInput,
    AttentionEvent.finished => l10n.attentionFinished,
  };
  return plan || detail == null || detail.isEmpty ? what : '$what · $detail';
}
