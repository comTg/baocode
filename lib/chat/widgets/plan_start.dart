import 'package:flutter/widgets.dart';

import '../../l10n/l10n.dart';
import '../chat_feed.dart';
import '../chat_session.dart';
import '../composer/session_model_picker.dart';
import '../panels/interaction_panel.dart' show PanelButton;

/// The conversation whose plan its cards start (see [PlanStartBar]): the
/// chat's, over its history; a linked desktop's, started there.
class PlanStartScope extends InheritedWidget {
  const PlanStartScope({
    super.key,
    required this.session,
    required super.child,
  });

  final StartsPlan session;

  static StartsPlan? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PlanStartScope>()?.session;

  @override
  bool updateShouldNotify(PlanStartScope oldWidget) =>
      session != oldWidget.session;
}

/// Starts [session]'s plan awaiting (see [StartsPlan.startPlan]), with
/// the model picked beside the button where it is this machine's. Nothing
/// while none awaits, nor, [path] given, while the one awaiting is in
/// another file.
class PlanStartBar extends StatelessWidget {
  const PlanStartBar({
    super.key,
    required this.session,
    this.path,
    this.padding = EdgeInsets.zero,
    this.maxPickerWidth,
  });

  final StartsPlan session;
  final String? path;

  /// Around it, where it shows.
  final EdgeInsets padding;

  /// The model picker cut short past this, the bar as wide as it needs,
  /// for a row of others (the plan's file bar); else it takes the width
  /// it is given.
  final double? maxPickerWidth;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final plan = session.awaitingPlan;
      if (plan == null || (path != null && plan.path != path)) {
        return const SizedBox.shrink();
      }
      final l10n = context.l10n;
      // A linked desktop's conversation picks its model in its composer.
      final picker = switch (session) {
        final ChatSession session => SessionModelPicker(session: session),
        _ => null,
      };
      final bar = Row(
        mainAxisAlignment: MainAxisAlignment.end,
        mainAxisSize: maxPickerWidth == null
            ? MainAxisSize.max
            : MainAxisSize.min,
        children: [
          if (picker != null) ...[
            if (maxPickerWidth case final width?)
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: width),
                child: picker,
              )
            else
              Flexible(child: picker),
            const SizedBox(width: 6),
          ],
          PanelButton(
            label: l10n.planStart,
            tooltip: l10n.planStartHint,
            primary: true,
            // Not while the turn that put it is still under way.
            onTap: session.canStartPlan
                ? () => session.startPlan(l10n.planStartMessage)
                : null,
          ),
        ],
      );
      return Padding(padding: padding, child: bar);
    },
  );
}
