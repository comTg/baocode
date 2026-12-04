import 'dart:async';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer_picker.dart';
import 'package:baocode/chat/composer/session_model_picker.dart';
import 'package:baocode/kernel/agent_kernel.dart' show KernelChoiceKind;
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/qoder/qoder_balance.dart';
import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/l10n/app_localizations.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/workspace/chat_quota_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _models = [ProviderModel(id: 'flash'), ProviderModel(id: 'unknown')];
const _gateway = ModelProvider(id: 'gw', name: 'Gateway', models: _models);
const _qoder = ModelProvider(
  id: 'q',
  name: 'Qoder',
  protocol: ProviderProtocol.qoder,
  models: _models,
);
const _qoderCn = ModelProvider(
  id: 'cn',
  name: 'Qoder CN',
  protocol: ProviderProtocol.qoderCn,
  models: _models,
);

class _Session extends ChatSession {
  _Session(this.option) : super(historyCount: 0);

  KernelOption option;
  int? rounds;
  @override
  int? qoderRoundCount(QoderEdition edition) => rounds;

  @override
  KernelChoice get models => KernelChoice(
    options: [
      _option('gw', 'flash', 'Gateway Flash'),
      _option('q', 'flash', 'Qoder Flash'),
      _option('cn', 'flash', 'CN Flash'),
      _option('q', 'unknown', 'Qoder Unknown'),
    ],
    selected: option,
    onSelected: (_) {},
  );

  @override
  String? selected(KernelChoiceKind kind) =>
      kind == KernelChoiceKind.model ? option.id : super.selected(kind);

  void updateRounds(int? count) {
    rounds = count;
    notifyListeners();
  }
}

KernelOption _option(String provider, String model, String label) =>
    KernelOption(modelRef(provider, model), label, Icons.auto_awesome, '');

Future<void> _show(WidgetTester tester, Widget body) => tester.pumpWidget(
  MaterialApp(
    theme: buildAppTheme(),
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: Align(alignment: Alignment.bottomLeft, child: body),
    ),
  ),
);

void main() {
  final providers = ModelProviders.memory(
    providers: [_gateway, _qoder, _qoderCn],
  );

  testWidgets('quota separates account buckets and follows chat rounds', (
    tester,
  ) async {
    final session = _Session(_option('q', 'flash', 'Qoder Flash'));
    final service = QoderBalanceService(
      (_) async => const QoderAccountSnapshot(
        balance: QoderBalance(plan: 7.5, addOn: 0, organization: 30),
        modelFactors: {'flash': 0.5},
      ),
    );
    addTearDown(session.dispose);
    addTearDown(service.dispose);
    await _show(
      tester,
      ChatQuotaBar(
        session: session,
        branch: const Text('main'),
        providers: providers,
        qoderBalance: service,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Chat rounds unavailable'), findsOneWidget);
    session.updateRounds(2);
    await tester.pumpAndSettle();
    final pill = find.text(
      'Qoder · Plan: 7.5 Credits left · This chat: 2 rounds',
    );
    await tester.tap(pill);
    await tester.pumpAndSettle();
    expect(find.text('Add-on: 0 Credits left'), findsOneWidget);
    expect(
      find.text('Shared organization quota: 30 Credits left'),
      findsOneWidget,
    );
    expect(find.text('This chat: 2 rounds'), findsOneWidget);
    expect(find.textContaining('0.5×'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets(
    'opening model picker queries both editions and shows only matching prices',
    (tester) async {
      final session = _Session(_option('gw', 'flash', 'Gateway Flash'));
      final asked = <QoderEdition, Completer<QoderAccountSnapshot?>>{};
      final service = QoderBalanceService(
        (edition) => (asked[edition] = Completer()).future,
      );
      final key = GlobalKey<ComposerPickerState>();
      addTearDown(session.dispose);
      addTearDown(service.dispose);
      await _show(
        tester,
        SessionModelPicker(
          pickerKey: key,
          session: session,
          qoderBalance: service,
          providers: providers,
        ),
      );
      expect(asked, isEmpty);
      key.currentState!.toggle();
      await tester.pumpAndSettle();
      expect(asked.keys, unorderedEquals(QoderEdition.values));
      expect(find.text('0.5×'), findsNothing);
      asked[QoderEdition.global]!.complete(
        const QoderAccountSnapshot(modelFactors: {'flash': 0.5}),
      );
      asked[QoderEdition.cn]!.complete(
        const QoderAccountSnapshot(modelFactors: {'flash': 0}),
      );
      await tester.pumpAndSettle();
      expect(find.text('0.5×'), findsOneWidget);
      expect(find.text('0×'), findsOneWidget);
      final qoderLabel = tester.getRect(find.text('Qoder Flash'));
      final qoderFactor = tester.getRect(find.text('0.5×'));
      final cnLabel = tester.getRect(find.text('CN Flash'));
      final cnFactor = tester.getRect(find.text('0×'));
      expect(qoderFactor.left, greaterThanOrEqualTo(qoderLabel.right));
      expect(qoderFactor.center.dy, closeTo(qoderLabel.center.dy, 1));
      expect(cnFactor.center.dy, closeTo(cnLabel.center.dy, 1));
      expect(
        find.byTooltip(
          'Credits reference: 0.5×. Actual charges depend on the model and usage.',
        ),
        findsOneWidget,
      );
      expect(find.text('1×'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );
}
