import '../l10n/l10n.dart';
import 'scheduled_task.dart';
import 'task_time.dart';

/// The scheduled tasks' words, in the app's language.
extension TaskRepeatText on TaskRepeat {
  String label(AppLocalizations l10n) => switch (this) {
    TaskRepeat.once => l10n.scheduleOnce,
    TaskRepeat.hourly => l10n.scheduleHourly,
    TaskRepeat.daily => l10n.scheduleDaily,
    TaskRepeat.weekdays => l10n.scheduleWeekdays,
    TaskRepeat.weekly => l10n.scheduleWeekly,
    TaskRepeat.cron => l10n.scheduleCron,
  };
}

extension TaskRunText on TaskRun {
  String label(AppLocalizations l10n) => switch (state) {
    TaskRunState.starting => l10n.scheduleStarting,
    TaskRunState.running => l10n.scheduleRunning,
    TaskRunState.waiting => l10n.scheduleWaiting,
    TaskRunState.done => l10n.scheduleDone,
    TaskRunState.failed => l10n.scheduleFailed,
    TaskRunState.skipped => l10n.scheduleSkipped,
    TaskRunState.stopped => l10n.scheduleStopped,
  };

  /// Why it did not go through, in a line; null for nothing to say.
  String? why(AppLocalizations l10n) => switch (reason) {
    null => null,
    TaskReason.busy => l10n.scheduleReasonBusy,
    TaskReason.waiting => l10n.scheduleReasonWaiting,
    TaskReason.missed => l10n.scheduleReasonMissed,
    TaskReason.quit => l10n.scheduleReasonQuit,
    TaskReason.projectGone => l10n.scheduleReasonProjectGone,
    TaskReason.sessionGone => l10n.scheduleReasonSessionGone,
    TaskReason.agentGone => l10n.scheduleReasonAgentGone,
    TaskReason.modelGone => switch (detail) {
      final model? => '${l10n.scheduleReasonModelGone} · $model',
      null => l10n.scheduleReasonModelGone,
    },
    TaskReason.unreachable => l10n.scheduleReasonUnreachable,
    TaskReason.error => detail ?? l10n.scheduleReasonError,
  };
}
