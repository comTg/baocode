import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';

/// Qoder's reference Credit multiplier beside a model in the picker.
class QoderFactorLabel extends StatelessWidget {
  const QoderFactorLabel(this.factor, {super.key});

  final num factor;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final value = NumberFormat.decimalPattern(l10n.localeName).format(factor);
    return Tooltip(
      message: l10n.qoderUsageFactor(value),
      child: Text(
        '$value×',
        style: TextStyle(color: AppColors.textMuted, fontSize: 11),
      ),
    );
  }
}
