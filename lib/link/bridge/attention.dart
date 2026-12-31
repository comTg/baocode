part of '../workspace_bridge.dart';

/// What a paired computer notifies its user of, about a conversation here:
/// as [AttentionService] does of it here, never opening one to find out.
extension _Attention on WorkspaceBridge {
  /// See [SessionSummary.excerpt]. Nothing while the agent works, or every
  /// word it says would send the state anew. Two cases are told by more than
  /// the line:
  ///
  /// - a plan waiting for the go-ahead, which asks nothing: empty;
  /// - a turn over with only a command still going (a dev server), listed as
  ///   running for as long as that does: given all the same, empty for no
  ///   reply, for the other side to tell the turn is done.
  String? _excerptOf(AgentThread thread) {
    if (!thread.isOpen) return null;
    final session = thread.session;
    switch (thread.status) {
      case ThreadStatus.needsInput:
        if (session.pendingInteraction == null && session.canStartPlan) {
          return '';
        }
        return requestExcerpt(session.pendingInteraction);
      case ThreadStatus.running:
        return null;
      case ThreadStatus.unread || ThreadStatus.idle:
        // Its subagents' reports are still to be taken up.
        if (thread.hasRunningSubagents) return null;
        final reply = replyExcerpt(session);
        return thread.runsInBackground ? reply ?? '' : reply;
    }
  }

  /// See [SessionSummary.quiet]: the cases in which this computer says
  /// nothing of a turn's end either.
  bool _isQuiet(AgentThread thread) {
    if (!thread.isOpen) return false;
    final session = thread.session;
    return session.lastTurnInterrupted ||
        workspace.isOrchestratorWorkerThread(thread) ||
        SessionTools.leftToAgent(workspace, thread) ||
        SessionTools.awaitsReports(thread) ||
        session.orchestratorOrNull?.coordinatorBlock != null;
  }
}
