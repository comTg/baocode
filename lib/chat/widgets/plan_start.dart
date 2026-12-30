import 'package:flutter/widgets.dart';

import '../../l10n/l10n.dart';
import '../chat_feed.dart' show StartsPlan;
import '../chat_session.dart';
import '../composer/session_model_picker.dart';
import '../panels/interaction_panel.dart' show PanelButton;

/// The conversation whose plan its cards start (see [PlanStartBar]): the
/// chat's, over its history; a linked desktop's, started there.
class PlanStartScope extends InheritedWidget {
  const PlanStartScope({
    super.key,
    required ChatSession this.session,
    required super.child,
  }) : linked = null;

  const PlanStartScope.linked({
    super.key,
    required StartsPlan this.linked,
    required super.child,
  }) : session = null;

  final ChatSession? session;
  final StartsPlan? linked;

  static PlanStartScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PlanStartScope>();

  /// The bar that starts the plan in [path] there.
  Widget bar({required String path, required EdgeInsets padding}) =>
      switch (session) {
        final session? => PlanStartBar(
          session: session,
          path: path,
          padding: padding,
        ),
        null => PlanStartBar.linked(
          linked: linked!,
          path: path,
          padding: padding,
        ),
      };

  @override
  bool updateShouldNotify(PlanStartScope oldWidget) =>
      session != oldWidget.session || linked != oldWidget.linked;
}

/// Starts [session]'s plan awaiting (see [ChatSession.startPlan]), with
/// the model picked beside the button. Nothing while none awaits, nor,
/// [path] given, while the one awaiting is in another file.
class PlanStartBar extends StatelessWidget {
  const PlanStartBar({
    super.key,
    required ChatSession this.session,
    this.path,
    this.padding = EdgeInsets.zero,
    this.maxPickerWidth,
  }) : linked = null;

  /// A linked desktop's, its model picked in its composer.
  const PlanStartBar.linked({
    super.key,
    required StartsPlan this.linked,
    this.path,
    this.padding = EdgeInsets.zero,
  }) : session = null,
       maxPickerWidth = null;

  final ChatSession? session;
  final StartsPlan? linked;
  final String? path;

  /// Around it, where it shows.
  final EdgeInsets padding;

  /// The model picker cut short past this, the bar as wide as it needs,
  /// for a row of others (the plan's file bar); else it takes the width
  /// it is given.
  final double? maxPickerWidth;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session ?? linked!,
    builder: (context, _) {
      final plan = session != null
          ? session!.awaitingPlan
          : linked!.awaitingPlan;
      if (plan == null || (path != null && plan.path != path)) {
        return const SizedBox.shrink();
      }
      final l10n = context.l10n;
      final picker = switch (session) {
        final session? => SessionModelPicker(session: session),
        null => null,
      };
      final canStart = session?.canStartPlan ?? linked!.canStartPlan;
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
            onTap: canStart
                ? () => session != null
                      ? session!.startPlan(l10n.planStartMessage)
                      : linked!.startPlan(l10n.planStartMessage)
                : null,
          ),
        ],
      );
      return Padding(padding: padding, child: bar);
    },
  );
}
